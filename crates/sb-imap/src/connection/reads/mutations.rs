//! The account's mutations (spec/04 "Intents and the mutation matrix"):
//! a read-write selection, one explicit UID's flag delta, the
//! confirming flag read and the live target check. The transport stays
//! dialect-free: it sends what the engine's policy decided and reports
//! what the server answered. Nothing here decides whether a UID is
//! still the message's; that is the engine's live target check.

use std::num::NonZeroU32;

use io_imap::types::command::CommandBody;
use io_imap::types::fetch::{MessageDataItem, MessageDataItemName};
use io_imap::types::flag::{Flag, StoreResponse, StoreType};
use io_imap::types::response::{Data, Response};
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
}

impl SystemFlag {
    /// The flag's IMAP spelling, as `intents.args_json` stores it.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Seen => "\\Seen",
            Self::Flagged => "\\Flagged",
        }
    }

    /// The typed flag the codec encodes.
    fn typed(self) -> Flag<'static> {
        match self {
            Self::Seen => Flag::Seen,
            Self::Flagged => Flag::Flagged,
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

impl Connection {
    /// `UID STORE <uid> +FLAGS.SILENT (\Seen)` or `-FLAGS.SILENT (…)`:
    /// one flag delta for one explicit UID. The server answers with a
    /// tagged completion and no flag data, so the caller confirms with
    /// [`Connection::fetch_uid_flags`]. A tagged NO or BAD is
    /// [`ImapError::Command`], as for any refused command.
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
