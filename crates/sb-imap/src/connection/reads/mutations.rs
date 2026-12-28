//! The account's mutations (spec/04 "Intents and the mutation matrix"):
//! a read-write selection, one explicit UID's flag delta, the
//! confirming flag read and the live target check. The transport stays
//! dialect-free: it sends what the engine's policy decided and reports
//! what the server answered. Nothing here decides whether a UID is
//! still the message's; that is the engine's live target check.

use std::num::NonZeroU32;

use io_imap::types::command::CommandBody;
use io_imap::types::extensions::uidplus::UidElement;
use io_imap::types::fetch::{MessageDataItem, MessageDataItemName};
use io_imap::types::flag::{Flag, StoreResponse, StoreType};
use io_imap::types::response::{Code, Data, Response, Status, StatusKind};
use io_imap::types::sequence::{SeqOrUid, Sequence};

use super::{Connection, ReadKind, ReadObservation};
use crate::ImapError;

/// The system flags an intent writes (spec/04: only `\Seen` and
/// `\Flagged` are written; every other flag is read-only).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SystemFlag {
    /// `\Seen`: read.
    Seen,
    /// `\Flagged`: starred.
    Flagged,
    /// `\Deleted`: the copy-and-delete path's mark before `UID
    /// EXPUNGE <uid>` (spec/04 "Generic IMAP policy"); never a user's
    /// flag.
    Deleted,
}

impl SystemFlag {
    /// The flag's IMAP spelling, as `intents.args_json` stores it.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Seen => "\\Seen",
            Self::Flagged => "\\Flagged",
            Self::Deleted => "\\Deleted",
        }
    }

    /// The typed flag the codec encodes.
    fn typed(self) -> Flag<'static> {
        match self {
            Self::Seen => Flag::Seen,
            Self::Flagged => Flag::Flagged,
            Self::Deleted => Flag::Deleted,
        }
    }

    /// The flag a stored name spells, compared as IMAP compares system
    /// flags (case-insensitively).
    pub fn parse(name: &str) -> Option<Self> {
        if name.eq_ignore_ascii_case("\\Seen") {
            Some(Self::Seen)
        } else if name.eq_ignore_ascii_case("\\Flagged") {
            Some(Self::Flagged)
        } else {
            None
        }
    }
}

/// One UID's flags as the server reported them, or `None` when it
/// listed no such UID.
type UidFlagsRow = Option<Vec<String>>;

/// What a COPY or MOVE answered with (spec/04 "Interpret the
/// response"): the destination mailbox's UIDVALIDITY and the UID the
/// copy was assigned, when the server reported `COPYUID`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CopyReceipt {
    pub uid_validity: NonZeroU32,
    pub destination_uid: u32,
}

impl Connection {
    /// `UID STORE <uid> +FLAGS.SILENT (\Seen)` or `-FLAGS.SILENT (…)`:
    /// one flag delta for one explicit UID. The server answers with a
    /// tagged completion and no flag data, so the caller confirms with
    /// [`Connection::fetch_uid_flags`]. A tagged NO is
    /// [`ImapError::Refused`] and keeps the session, as for every
    /// mutation here; a BAD is [`ImapError::Command`].
    pub async fn store_flag(
        &mut self,
        uid: NonZeroU32,
        flag: SystemFlag,
        add: bool,
    ) -> Result<ReadObservation<()>, ImapError> {
        self.uid_context()?;
        let kind = if add {
            StoreType::Add
        } else {
            StoreType::Remove
        };
        let body = CommandBody::store(
            vec![Sequence::Single(SeqOrUid::Value(uid))],
            kind,
            StoreResponse::Silent,
            vec![flag.typed()],
            true,
        )
        .map_err(|_| ImapError::command("UID STORE", "invalid flag delta"))?;
        let notices = self
            .read_metadata(body, ReadKind::FlagStore, |_| Ok(()))
            .await?;
        Ok(ReadObservation {
            observation: (),
            notices,
        })
    }

    /// `UID FETCH <uid> (UID FLAGS)`: one UID's flags, the read that
    /// confirms a `UID STORE`. `None` when the server lists no such
    /// UID; an explicit empty list is known "no flags".
    pub async fn fetch_uid_flags(
        &mut self,
        uid: NonZeroU32,
    ) -> Result<ReadObservation<UidFlagsRow>, ImapError> {
        self.uid_context()?;
        let body = CommandBody::fetch(
            vec![Sequence::Single(SeqOrUid::Value(uid))],
            vec![MessageDataItemName::Uid, MessageDataItemName::Flags],
            true,
        )
        .expect("one explicit UID and two items");
        let mut row: UidFlagsRow = None;
        let notices = self
            .read_metadata(body, ReadKind::UidFlags, |response| {
                let Response::Data(Data::Fetch { items, .. }) = response else {
                    return Ok(());
                };
                let mut seen_uid = None;
                let mut flags = None;
                for item in items.as_ref() {
                    match item {
                        MessageDataItem::Uid(value) => seen_uid = Some(*value),
                        MessageDataItem::Flags(values) => {
                            flags = Some(
                                values
                                    .iter()
                                    .map(|flag| match flag {
                                        io_imap::types::flag::FlagFetch::Flag(flag) => {
                                            flag.to_string()
                                        }
                                        io_imap::types::flag::FlagFetch::Recent => {
                                            "\\Recent".to_string()
                                        }
                                    })
                                    .collect::<Vec<String>>(),
                            );
                        }
                        _ => {}
                    }
                }
                if seen_uid == Some(uid)
                    && let Some(flags) = flags
                {
                    row = Some(flags);
                }
                Ok(())
            })
            .await?;
        Ok(ReadObservation {
            observation: row,
            notices,
        })
    }

    /// `UID COPY <uid> <destination>`: add a membership without
    /// touching the source (spec/04's "add label"). The receipt is
    /// `None` when the server reported no `COPYUID`; the caller then
    /// cannot prove the destination, and must not go on to a delete.
    pub async fn copy_uid(
        &mut self,
        uid: NonZeroU32,
        destination: &str,
    ) -> Result<ReadObservation<Option<CopyReceipt>>, ImapError> {
        self.uid_context()?;
        let body = CommandBody::copy(
            vec![Sequence::Single(SeqOrUid::Value(uid))],
            destination.to_owned(),
            true,
        )
        .map_err(|_| ImapError::command("UID COPY", "invalid destination mailbox"))?;
        self.copy_receipt(body, ReadKind::UidCopy, uid, |_| {})
            .await
    }

    /// `UID MOVE <uid> <destination>`: the server removes the source
    /// itself (spec/04's generic move path when `MOVE` is advertised).
    /// The receipt is the same as a copy's.
    pub async fn move_uid(
        &mut self,
        uid: NonZeroU32,
        destination: &str,
    ) -> Result<ReadObservation<Option<CopyReceipt>>, ImapError> {
        self.move_uid_with_receipt(uid, destination, |_| {}).await
    }

    /// Report MOVE's untagged COPYUID as soon as it arrives, even if
    /// waiting for the tagged completion is cancelled. A receipt is
    /// evidence for reconciliation, not proof of completion. A malformed
    /// or conflicting mapping invalidates the evidence with `None`.
    pub async fn move_uid_with_receipt(
        &mut self,
        uid: NonZeroU32,
        destination: &str,
        on_receipt: impl FnMut(Option<CopyReceipt>),
    ) -> Result<ReadObservation<Option<CopyReceipt>>, ImapError> {
        self.uid_context()?;
        let mailbox = destination
            .to_owned()
            .try_into()
            .map_err(|_| ImapError::command("UID MOVE", "invalid destination mailbox"))?;
        let body = CommandBody::Move {
            sequence_set: vec![Sequence::Single(SeqOrUid::Value(uid))]
                .try_into()
                .map_err(|_| ImapError::command("UID MOVE", "invalid sequence set"))?,
            mailbox,
            uid: true,
        };
        self.copy_receipt(body, ReadKind::UidMove, uid, on_receipt)
            .await
    }

    /// `UID EXPUNGE <uid>`: remove exactly the one message the intent
    /// flagged `\Deleted` (UIDPLUS). A bare `EXPUNGE` is never sent.
    pub async fn expunge_uid(&mut self, uid: NonZeroU32) -> Result<ReadObservation<()>, ImapError> {
        self.uid_context()?;
        let body = CommandBody::ExpungeUid {
            sequence_set: vec![Sequence::Single(SeqOrUid::Value(uid))]
                .try_into()
                .map_err(|_| ImapError::command("UID EXPUNGE", "invalid sequence set"))?,
        };
        let notices = self
            .read_metadata(body, ReadKind::UidExpunge, |_| Ok(()))
            .await?;
        Ok(ReadObservation {
            observation: (),
            notices,
        })
    }

    /// Run a COPY or MOVE and read its `COPYUID` receipt, if any.
    async fn copy_receipt(
        &mut self,
        body: CommandBody<'static>,
        kind: ReadKind,
        source_uid: NonZeroU32,
        mut on_receipt: impl FnMut(Option<CopyReceipt>),
    ) -> Result<ReadObservation<Option<CopyReceipt>>, ImapError> {
        let mut receipt = None;
        let mut malformed = false;
        let notices = self
            .read_metadata(body, kind, |response| {
                // A COPY's receipt is in its tagged OK (RFC 4315), a
                // MOVE's in an untagged OK before the EXPUNGE (RFC 6851).
                let body = match response {
                    Response::Status(Status::Tagged(reply)) => &reply.body,
                    Response::Status(Status::Untagged(body)) if body.kind == StatusKind::Ok => body,
                    _ => return Ok(()),
                };
                if let Some(Code::CopyUid {
                    uid_validity,
                    source,
                    destination,
                }) = &body.code
                {
                    if malformed {
                        return Ok(());
                    }
                    let source_uids = source.clone().0.into_inner();
                    let destination_uids = destination.clone().0.into_inner();
                    match (source_uids.as_slice(), destination_uids.as_slice()) {
                        ([UidElement::Single(uid)], [UidElement::Single(destination_uid)])
                            if *uid == source_uid =>
                        {
                            let reported = CopyReceipt {
                                uid_validity: *uid_validity,
                                destination_uid: destination_uid.get(),
                            };
                            if let Some(previous) = receipt {
                                malformed = previous != reported;
                            } else {
                                receipt = Some(reported);
                                on_receipt(receipt);
                            }
                        }
                        _ => malformed = true,
                    }
                    if malformed {
                        on_receipt(None);
                    }
                }
                Ok(())
            })
            .await;
        if malformed {
            return Err(ImapError::command(
                "UID COPY/MOVE",
                "COPYUID did not name the one source and destination UID",
            ));
        }
        Ok(ReadObservation {
            observation: receipt,
            notices: notices?,
        })
    }

    /// `UID FETCH <uid> (UID)`: whether the UID still exists in the
    /// selected mailbox, the `generic_imap` live target check
    /// (spec/04 "Intents and the mutation matrix").
    pub async fn uid_exists(
        &mut self,
        uid: NonZeroU32,
    ) -> Result<ReadObservation<bool>, ImapError> {
        self.uid_context()?;
        let body = CommandBody::fetch(
            vec![Sequence::Single(SeqOrUid::Value(uid))],
            vec![MessageDataItemName::Uid],
            true,
        )
        .expect("one explicit UID and one item");
        let mut found = false;
        let notices = self
            .read_metadata(body, ReadKind::UidExists, |response| {
                let Response::Data(Data::Fetch { items, .. }) = response else {
                    return Ok(());
                };
                for item in items.as_ref() {
                    if let MessageDataItem::Uid(value) = item
                        && *value == uid
                    {
                        found = true;
                    }
                }
                Ok(())
            })
            .await?;
        Ok(ReadObservation {
            observation: found,
            notices,
        })
    }
}
