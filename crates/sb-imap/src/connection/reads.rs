//! Complete metadata observations. The setup coroutines are deliberately
//! not used: LIST must not apply their lossy name conversion, and a new
//! selection cannot inherit buffered values from an older mailbox.

mod body;
mod headers;
mod idle;
pub use idle::IdleEvent;
mod mutations;
pub use mutations::{CopyReceipt, SystemFlag};
mod uids;

use std::collections::BTreeSet;
use std::num::NonZeroU32;

use io_imap::codec::{ResponseCodec, decode::Decoder};
use io_imap::types::ToStatic;
use io_imap::types::command::{Command, CommandBody};
use io_imap::types::core::TagGenerator;
use io_imap::types::response::{Capability, Code, Data, Response, Status, StatusKind};
use io_imap::types::status::StatusDataItemName;
use tokio::io::{AsyncRead, AsyncWrite};

use super::{Connection, write_command};
use crate::error::ImapError;
use crate::gate::{FrameKind, Gate};
use crate::mailbox::{
    ExamineBuilder, MailboxSelection, MailboxStatus, MailboxSummary, list_row, names, status_row,
};

// Metadata remains bounded independently of b3's larger body-literal budget.
const MAX_METADATA_BYTES: usize = 50 * 1024 * 1024;

/// The exact selection to which an unsolicited update belongs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MailboxContext {
    /// Strictly decoded mailbox name; INBOX uses its canonical spelling.
    pub name: String,
    /// UIDVALIDITY established by a complete EXAMINE.
    pub uid_validity: NonZeroU32,
}

/// Coalesced reconciliation triggers. These are never a row journal or
/// evidence that an occurrence disappeared (spec/04).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MailboxNotice {
    /// Refresh this selection. None means the update could not safely be
    /// attributed, for example while switching mailboxes.
    Changed {
        /// The previous selection, or None for an unattributed update.
        mailbox: Option<MailboxContext>,
    },
    /// A mailbox other than the selected one changed, as a server says
    /// after [`Connection::notify_others`].
    OtherChanged,
    /// Refresh mailbox discovery, including roles and delimiters.
    MailboxListChanged,
    /// Refresh capabilities before evaluating a provider policy.
    CapabilitiesChanged,
    /// The server reported an alert. Raw server text is not propagated.
    Alert,
    /// The server reported a nonfatal untagged NO or BAD status.
    Warning,
}

/// A complete command observation and the unsolicited reconciliation
/// triggers encountered before its first matched tagged completion.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReadObservation<T> {
    /// Data belonging to this command, never a buffered predecessor.
    pub observation: T,
    /// Coalesced notices, with the previous selection context where known.
    pub notices: Vec<MailboxNotice>,
}

#[derive(Clone, Copy)]
enum ReadKind {
    List,
    Status,
    Examine,
    Select,
    Unselect,
    /// `EXAMINE` sent only to deselect, on a server without `UNSELECT`.
    Leave,
    UidSearch,
    FlagSweep,
    HeaderFetch,
    BodyFetch,
    UidFlags,
    UidExists,
    FlagStore,
    UidCopy,
    UidMove,
    UidExpunge,
    SelectedCapability,
    Notify,
    Idle,
}

/// Asks for the selected mailbox's changes as they happen, which is what a
/// client gets without NOTIFY, and for a STATUS of any other mailbox whose
/// messages or flags change (RFC 5465). The codec knows no NOTIFY.
const NOTIFY_SET: &str = "NOTIFY SET STATUS (selected (MessageNew MessageExpunge FlagChange)) \
                          (personal (MessageNew MessageExpunge FlagChange))";

impl ReadKind {
    fn operation(self) -> &'static str {
        match self {
            Self::List => "LIST",
            Self::Status => "STATUS",
            Self::Examine => "EXAMINE",
            Self::Select => "SELECT",
            Self::Unselect => "UNSELECT",
            Self::Leave => "EXAMINE",
            Self::UidSearch => "UID SEARCH",
            Self::FlagSweep => "UID FETCH",
            Self::HeaderFetch => "UID FETCH",
            Self::BodyFetch => "UID FETCH",
            Self::UidFlags => "UID FETCH",
            Self::UidExists => "UID FETCH",
            Self::FlagStore => "UID STORE",
            Self::UidCopy => "UID COPY",
            Self::UidMove => "UID MOVE",
            Self::UidExpunge => "UID EXPUNGE",
            Self::SelectedCapability => "CAPABILITY",
            Self::Notify => "NOTIFY",
            Self::Idle => "IDLE",
        }
    }

    /// Whether a tagged NO leaves the session as it was. The caller
    /// retries or parks the one intent it was running, or leaves out the
    /// one mailbox it asked about.
    fn survives_refusal(self) -> bool {
        matches!(
            self,
            Self::Status
                | Self::FlagStore
                | Self::UidCopy
                | Self::UidMove
                | Self::UidExpunge
                | Self::Notify
        )
    }

    fn needs_selection(self) -> bool {
        matches!(
            self,
            Self::UidSearch
                | Self::FlagSweep
                | Self::HeaderFetch
                | Self::BodyFetch
                | Self::UidFlags
                | Self::UidExists
                | Self::FlagStore
                | Self::UidCopy
                | Self::UidMove
                | Self::UidExpunge
                | Self::SelectedCapability
                | Self::Notify
                | Self::Idle
        )
    }
}

impl Connection {
    pub(super) async fn selected_capability(
        &mut self,
    ) -> Result<Vec<Capability<'static>>, ImapError> {
        let mut capabilities = None;
        let notices = self
            .read_metadata(
                CommandBody::Capability,
                ReadKind::SelectedCapability,
                |response| {
                    if let Response::Data(Data::Capability(values)) = response {
                        if capabilities.is_some() {
                            return Err(ImapError::command(
                                "CAPABILITY",
                                "duplicate capability response",
                            ));
                        }
                        capabilities =
                            Some(values.as_ref().iter().map(ToStatic::to_static).collect());
                    }
                    Ok(())
                },
            )
            .await?;
        let Some(capabilities) = capabilities else {
            self.wire = None;
            return Err(ImapError::command(
                "CAPABILITY",
                "missing capability response",
            ));
        };
        self.pending_notices = notices;
        Ok(capabilities)
    }

    /// Ask the server to report changes in the mailboxes other than the
    /// selected one too, while [`Connection::watch_idle`] runs. Answers
    /// whether it will: not when it doesn't advertise `NOTIFY` or refuses.
    pub async fn notify_others(&mut self) -> Result<bool, ImapError> {
        let advertised = self
            .capabilities
            .iter()
            .any(|capability| capability.to_string().eq_ignore_ascii_case("NOTIFY"));
        if !advertised {
            return Ok(false);
        }
        // `NOOP` stands in for the command the codec can't spell.
        match self
            .read_metadata(CommandBody::Noop, ReadKind::Notify, |_| Ok(()))
            .await
        {
            Ok(notices) => {
                self.pending_notices = notices;
                Ok(true)
            }
            Err(ImapError::Refused { .. }) => Ok(false),
            Err(error) => Err(error),
        }
    }

    /// LIST all mailbox names. No provider roles are interpreted here.
    pub async fn list_mailboxes(
        &mut self,
    ) -> Result<ReadObservation<Vec<MailboxSummary>>, ImapError> {
        let body = CommandBody::list(String::new(), "*".to_string()).expect("static LIST");
        let mut rows = Vec::new();
        let mut names = BTreeSet::new();
        let notices = self
            .read_metadata(body, ReadKind::List, |response| {
                let Response::Data(data) = response else {
                    return Ok(());
                };
                let Some(row) = list_row(data)? else {
                    return Ok(());
                };
                if !names.insert(row.name.clone()) {
                    return Err(ImapError::command("LIST", "duplicate mailbox name"));
                }
                rows.push(row);
                Ok(())
            })
            .await?;
        Ok(ReadObservation {
            observation: rows,
            notices,
        })
    }

    /// STATUS of a mailbox other than the selected one, which RFC 3501
    /// section 6.3.10 leaves to the selection's own updates. A tagged NO is
    /// [`ImapError::Refused`] and keeps the session.
    pub async fn status(
        &mut self,
        name: &str,
    ) -> Result<ReadObservation<MailboxStatus>, ImapError> {
        const ITEMS: [StatusDataItemName; 4] = [
            StatusDataItemName::Messages,
            StatusDataItemName::UidNext,
            StatusDataItemName::UidValidity,
            StatusDataItemName::Unseen,
        ];
        let encoded = encoded_name(name, "STATUS")?;
        let body = CommandBody::status(encoded.clone(), ITEMS.to_vec())
            .map_err(|_| ImapError::command("STATUS", "invalid mailbox name"))?;
        let mut status = None;
        let notices = self
            .read_metadata(body, ReadKind::Status, |response| {
                if let Response::Data(data) = response {
                    status = status_row(data, &encoded)?.or(status);
                }
                Ok(())
            })
            .await?;
        let observation =
            status.ok_or_else(|| ImapError::command("STATUS", "missing status response"))?;
        Ok(ReadObservation {
            observation,
            notices,
        })
    }

    /// Establish a read-only selection with its own checked epoch. Counts
    /// describe this observation; only a later complete UID inventory can
    /// supply disappearance evidence. Missing newer codes remain unknown.
    /// Selecting again uses UNSELECT first. A server without it gets the
    /// command twice instead, and only the second answer counts.
    pub async fn examine(
        &mut self,
        name: &str,
    ) -> Result<ReadObservation<MailboxSelection>, ImapError> {
        self.select_mailbox(name, true).await
    }

    /// Establish a read-write selection (`SELECT`), for a mailbox a
    /// mutation is planned in (spec/04 "Mailbox state": EXAMINE unless a
    /// write is planned). Every other rule of [`Connection::examine`]
    /// applies.
    pub async fn select(
        &mut self,
        name: &str,
    ) -> Result<ReadObservation<MailboxSelection>, ImapError> {
        self.select_mailbox(name, false).await
    }

    async fn select_mailbox(
        &mut self,
        name: &str,
        read_only: bool,
    ) -> Result<ReadObservation<MailboxSelection>, ImapError> {
        let encoded = encoded_name(name, "EXAMINE")?;
        let (body, kind) = if read_only {
            (
                CommandBody::examine(encoded)
                    .map_err(|_| ImapError::command("EXAMINE", "invalid mailbox name"))?,
                ReadKind::Examine,
            )
        } else {
            (
                CommandBody::select(encoded)
                    .map_err(|_| ImapError::command("SELECT", "invalid mailbox name"))?,
                ReadKind::Select,
            )
        };
        let mut notices = Vec::new();
        if self.selection.is_some() {
            // A drain cannot identify old bytes still in flight. Returning
            // the server to authenticated state gives the stream an explicit
            // boundary before the next selection's epoch fields. CLOSE would
            // risk expunging messages and is never a fallback. EXAMINE of
            // the next mailbox leaves the old one too, without expunging
            // (RFC 3501, 6.3.1), and its completion is the same boundary.
            // Its own fields may still be the old selection's, so nothing
            // is read from them.
            let (leave, leaving) = if self
                .capabilities
                .iter()
                .any(|cap| matches!(cap, Capability::Unselect))
            {
                (CommandBody::Unselect, ReadKind::Unselect)
            } else {
                (
                    CommandBody::examine(encoded_name(name, "EXAMINE")?)
                        .map_err(|_| ImapError::command("EXAMINE", "invalid mailbox name"))?,
                    ReadKind::Leave,
                )
            };
            notices = self.read_metadata(leave, leaving, |_| Ok(())).await?;
            self.selection = None;
        }
        let mut builder = ExamineBuilder::default();
        let selection_notices = self
            .read_metadata(body, kind, |response| builder.push(response))
            .await?;
        for notice in selection_notices {
            if !notices.contains(&notice) {
                notices.push(notice);
            }
        }
        let selection = match builder.finish_with(
            if name.eq_ignore_ascii_case("INBOX") {
                "INBOX".to_string()
            } else {
                name.to_string()
            },
            read_only,
        ) {
            Ok(selection) => selection,
            Err(error) => {
                self.wire = None;
                self.selection = None;
                return Err(error);
            }
        };
        self.selection = Some(MailboxContext {
            name: selection.mailbox.clone(),
            uid_validity: selection.uid_validity,
        });
        self.known_empty = selection.exists == 0;
        Ok(ReadObservation {
            observation: selection,
            notices,
        })
    }

    async fn read_metadata(
        &mut self,
        body: CommandBody<'static>,
        kind: ReadKind,
        collect: impl FnMut(&Response<'_>) -> Result<(), ImapError>,
    ) -> Result<Vec<MailboxNotice>, ImapError> {
        // The future owns the socket, including while completing an old
        // partial frame and before the first write. Cancel closes it.
        let mut wire = self.wire.take().ok_or(ImapError::Closed)?;
        let mut notices = std::mem::take(&mut self.pending_notices);
        let observed = crate::timeout::command(
            kind.operation(),
            metadata_exchange(
                &mut self.gate,
                &mut self.selection,
                &mut wire,
                body,
                kind,
                collect,
            ),
        )
        .await;
        let observed = match observed {
            Ok(observed) => observed,
            Err(error) => {
                if matches!(error, ImapError::Refused { .. }) {
                    self.wire = Some(wire);
                }
                return Err(error);
            }
        };
        self.known_empty &= !observed
            .iter()
            .any(|notice| matches!(notice, MailboxNotice::Changed { .. }));
        for notice in observed {
            if !notices.contains(&notice) {
                notices.push(notice);
            }
        }
        self.wire = Some(wire);
        Ok(notices)
    }
}

/// A mailbox name as it goes on the wire, within the metadata budget.
fn encoded_name(name: &str, operation: &'static str) -> Result<String, ImapError> {
    if name.is_empty() || name.len() > MAX_METADATA_BYTES {
        return Err(ImapError::command(operation, "invalid mailbox name length"));
    }
    let encoded = crate::mailbox_codec::encode(name);
    if encoded.len() > MAX_METADATA_BYTES {
        return Err(ImapError::command(
            operation,
            "mailbox name exceeds metadata budget",
        ));
    }
    Ok(encoded)
}

/// Whether a NO's response code (RFC 3501, RFC 5530) says that the same
/// command will be refused again. A code that names a passing state
/// (`INUSE`, `UNAVAILABLE`, `LIMIT`), an unknown one and none at all
/// leave a later attempt worth making.
fn lasting_refusal(code: &Code<'_>) -> bool {
    match code {
        Code::ReadOnly | Code::TryCreate | Code::OverQuota | Code::TooBig => true,
        Code::Other(code) => ["NOPERM", "CANNOT", "NONEXISTENT", "OVERQUOTA"]
            .iter()
            .any(|name| code.inner().eq_ignore_ascii_case(name.as_bytes())),
        _ => false,
    }
}

async fn metadata_exchange<W>(
    gate: &mut Gate,
    selection: &mut Option<MailboxContext>,
    wire: &mut W,
    body: CommandBody<'static>,
    kind: ReadKind,
    mut collect: impl FnMut(&Response<'_>) -> Result<(), ImapError>,
) -> Result<Vec<MailboxNotice>, ImapError>
where
    W: AsyncRead + AsyncWrite + Unpin,
{
    let mut notices = Vec::new();
    let mut remaining = MAX_METADATA_BYTES;
    let codec = ResponseCodec::new();
    if gate.poisoned() {
        return Err(ImapError::Malformed);
    }

    // Complete all bytes already received before issuing the command.
    // This includes partial frames, so an old UIDVALIDITY or LIST row
    // cannot become authority merely because its last byte arrived late.
    while gate.has_buffered() {
        let frame = gate.read_frame(wire).await?.ok_or(ImapError::Closed)?;
        if gate.poisoned() {
            return Err(ImapError::Malformed);
        }
        charge(&mut remaining, frame.bytes.len(), kind)?;
        if !matches!(frame.kind, FrameKind::Untagged) {
            return Err(ImapError::UnexpectedCompletion);
        }
        let (_, response) = codec
            .decode(&frame.bytes)
            .map_err(|_| ImapError::Malformed)?;
        check_selected_epoch(&response, selection.as_ref(), kind)?;
        notice(&response, selection.as_ref(), &mut notices)?;
    }
    if matches!(kind, ReadKind::Examine | ReadKind::Leave) {
        *selection = None;
    }
    let command = Command {
        tag: TagGenerator::new().generate(),
        body,
    };
    // The exact encoder preserves a numeric `u32::MAX` UID that the
    // codec's sequence normalization would rewrite as '*'. Non-FETCH
    // commands delegate to the codec unchanged.
    let bytes = match kind {
        ReadKind::Notify => format!("{} {NOTIFY_SET}\r\n", command.tag.inner()).into_bytes(),
        _ => crate::metadata_encoding::encode(&command)?,
    };
    if bytes.len() > MAX_METADATA_BYTES {
        return Err(ImapError::command(
            kind.operation(),
            "command exceeds metadata budget",
        ));
    }
    write_command(wire, &bytes)
        .await
        .map_err(ImapError::from_io)?;
    loop {
        let frame = gate.read_frame(wire).await?.ok_or_else(|| {
            ImapError::command(kind.operation(), "connection ended before completion")
        })?;
        if gate.poisoned() {
            return Err(ImapError::Malformed);
        }
        charge(&mut remaining, frame.bytes.len(), kind)?;
        let (_, response) = codec
            .decode(&frame.bytes)
            .map_err(|_| ImapError::Malformed)?;
        check_selected_epoch(&response, selection.as_ref(), kind)?;
        match &response {
            Response::Status(Status::Tagged(reply)) => {
                if reply.tag.inner() != command.tag.inner() {
                    return Err(ImapError::UnexpectedCompletion);
                }
                if reply.body.kind == StatusKind::No && kind.survives_refusal() && gate.reusable() {
                    return Err(ImapError::Refused {
                        operation: kind.operation(),
                        lasting: reply.body.code.as_ref().is_some_and(lasting_refusal),
                    });
                }
                if reply.body.kind != StatusKind::Ok {
                    return Err(ImapError::command(
                        kind.operation(),
                        "server refused the command",
                    ));
                }
                collect(&response)?;
                if !gate.reusable() {
                    return Err(ImapError::UnexpectedCompletion);
                }
                return Ok(notices);
            }
            Response::Status(Status::Bye(_)) | Response::CommandContinuationRequest(_) => {
                return Err(ImapError::UnexpectedCompletion);
            }
            _ => {
                collect(&response)?;
                let owned = match (&kind, &response) {
                    (ReadKind::List, Response::Data(Data::List { .. })) => true,
                    (ReadKind::Status, Response::Data(Data::Status { .. })) => true,
                    (ReadKind::UidSearch, Response::Data(Data::Search(..))) => true,
                    (ReadKind::FlagSweep, Response::Data(Data::Fetch { .. })) => true,
                    (ReadKind::HeaderFetch, Response::Data(Data::Fetch { .. })) => true,
                    (ReadKind::SelectedCapability, Response::Data(Data::Capability(_))) => true,
                    (
                        ReadKind::Examine | ReadKind::Leave,
                        Response::Data(Data::Flags(_) | Data::Exists(_) | Data::Recent(_)),
                    ) => true,
                    (
                        ReadKind::Examine | ReadKind::Leave,
                        Response::Status(Status::Untagged(body)),
                    ) => {
                        body.kind == StatusKind::Ok
                            && matches!(
                                body.code,
                                Some(
                                    Code::UidValidity(_)
                                        | Code::UidNext(_)
                                        | Code::PermanentFlags(_)
                                        | Code::Unseen(_)
                                )
                            )
                    }
                    _ => false,
                };
                if !owned {
                    notice(&response, selection.as_ref(), &mut notices)?;
                }
            }
        }
    }
}

fn charge(remaining: &mut usize, bytes: usize, kind: ReadKind) -> Result<(), ImapError> {
    *remaining = remaining
        .checked_sub(bytes)
        .ok_or(ImapError::ResponseBudgetExceeded {
            operation: kind.operation(),
        })?;
    Ok(())
}

fn check_selected_epoch(
    response: &Response<'_>,
    selection: Option<&MailboxContext>,
    kind: ReadKind,
) -> Result<(), ImapError> {
    // UNSELECT and EXAMINE establish a new boundary with fresh epoch evidence.
    // Reads that retain a selection, including LIST, cannot hide a change
    // from a later UID read on this connection.
    if matches!(
        kind,
        ReadKind::Unselect | ReadKind::Leave | ReadKind::Examine
    ) {
        return Ok(());
    }
    let Some(selection) = selection else {
        return if kind.needs_selection() {
            Err(ImapError::NotSelected)
        } else {
            Ok(())
        };
    };
    let code = match response {
        Response::Status(Status::Tagged(reply)) => reply.body.code.as_ref(),
        Response::Status(Status::Untagged(body)) => body.code.as_ref(),
        _ => None,
    };
    match code {
        Some(Code::UidValidity(epoch)) if *epoch != selection.uid_validity => {
            Err(ImapError::SelectionInvalidated)
        }
        Some(Code::Closed | Code::ReadWrite) => Err(ImapError::SelectionInvalidated),
        Some(Code::Other(code)) => crate::mailbox::check_other_selection_code(code.inner())
            .map_err(|message| ImapError::command(kind.operation(), message)),
        _ => Ok(()),
    }
}

fn notice(
    response: &Response<'_>,
    context: Option<&MailboxContext>,
    notices: &mut Vec<MailboxNotice>,
) -> Result<Option<usize>, ImapError> {
    let item = match response {
        Response::Data(Data::List { .. }) => {
            if let Response::Data(data) = response {
                list_row(data)?;
            }
            MailboxNotice::MailboxListChanged
        }
        Response::Data(Data::Status { mailbox, .. })
            if context.is_some_and(|selected| !names(mailbox, &selected.name)) =>
        {
            MailboxNotice::OtherChanged
        }
        Response::Data(Data::Capability(_)) => MailboxNotice::CapabilitiesChanged,
        Response::Status(Status::Untagged(body)) => match (&body.code, &body.kind) {
            (Some(Code::Capability(_)), _) => MailboxNotice::CapabilitiesChanged,
            (Some(Code::Alert), _) => MailboxNotice::Alert,
            (_, StatusKind::No | StatusKind::Bad) => MailboxNotice::Warning,
            (
                Some(
                    Code::UidValidity(_)
                    | Code::UidNext(_)
                    | Code::PermanentFlags(_)
                    | Code::Unseen(_),
                ),
                _,
            ) => {
                return Ok(Some(changed(context, notices)));
            }
            _ => return Ok(None),
        },
        Response::Data(_) => {
            return Ok(Some(changed(context, notices)));
        }
        _ => return Err(ImapError::UnexpectedCompletion),
    };
    let index = match notices.iter().position(|existing| existing == &item) {
        Some(index) => index,
        None => {
            notices.push(item);
            notices.len() - 1
        }
    };
    Ok(Some(index))
}

fn changed(context: Option<&MailboxContext>, notices: &mut Vec<MailboxNotice>) -> usize {
    // One metadata exchange has at most its previous selection and an
    // unattributed switch window. An IDLE watch keeps one fixed selection.
    // Coalesce before cloning a potentially long name; repeated IDLE triggers
    // borrow the cached notice rather than comparing/copying the whole name.
    if let Some(index) = notices.iter().position(|item| matches!(item, MailboxNotice::Changed { mailbox } if mailbox.is_some() == context.is_some())) {
        return index;
    }
    notices.push(MailboxNotice::Changed {
        mailbox: context.cloned(),
    });
    notices.len() - 1
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    #[test]
    fn repeated_notice_indices_borrow_one_long_name_per_exchange_context() {
        let context = MailboxContext {
            name: "m".repeat(100_000),
            uid_validity: std::num::NonZeroU32::new(4100).unwrap(),
        };
        let codec = ResponseCodec::new();
        let (_, response) = codec.decode(b"* 2 EXISTS\r\n").unwrap();
        let mut cache = Vec::new();
        let mut pointer = None;
        for _ in 0..1_000 {
            let index = notice(&response, Some(&context), &mut cache)
                .unwrap()
                .unwrap();
            assert_eq!(index, 0);
            let MailboxNotice::Changed {
                mailbox: Some(mailbox),
            } = &cache[index]
            else {
                panic!("selected update must keep its context");
            };
            let address = mailbox.name.as_ptr();
            assert_eq!(*pointer.get_or_insert(address), address);
            assert_eq!(mailbox.name.len(), 100_000);
        }
        let index = notice(&response, None, &mut cache).unwrap().unwrap();
        assert_eq!(index, 1);
        assert_eq!(cache[index], MailboxNotice::Changed { mailbox: None });
        assert_eq!(
            notice(&response, Some(&context), &mut cache).unwrap(),
            Some(0)
        );
        assert_eq!(notice(&response, None, &mut cache).unwrap(), Some(1));
        assert_eq!(cache.len(), 2);
    }

    #[tokio::test]
    async fn a_metadata_flood_reaches_the_budget_without_a_partial_observation() {
        let (mut client, server) = tokio::io::duplex(8192);
        let exchange = async move {
            let mut gate = Gate::new();
            gate.read(&mut client).await.unwrap();
            let mut selection = None;
            let result = metadata_exchange(
                &mut gate,
                &mut selection,
                &mut client,
                CommandBody::list(String::new(), "*".to_string()).unwrap(),
                ReadKind::List,
                |_| Ok(()),
            )
            .await;
            assert!(matches!(
                result,
                Err(ImapError::ResponseBudgetExceeded { operation: "LIST" })
            ));
        };
        let peer = async {
            let mut server = BufReader::new(server);
            server.write_all(b"* OK ready\r\n").await.unwrap();
            let mut command = String::new();
            server.read_line(&mut command).await.unwrap();
            let tag = command.split_whitespace().next().unwrap();
            let line = format!("* OK {}\r\n", "x".repeat(4089));
            assert_eq!(line.len(), 4096);
            for _ in 0..=(50 * 1024 * 1024 / 4096) {
                if server.write_all(line.as_bytes()).await.is_err() {
                    return;
                }
            }
            // Without the aggregate budget, these individually valid frames
            // would yield a successful empty LIST after this completion.
            let _ = server
                .write_all(format!("{tag} OK listed\r\n").as_bytes())
                .await;
        };
        tokio::time::timeout(std::time::Duration::from_secs(30), async {
            tokio::join!(exchange, peer);
        })
        .await
        .unwrap();
    }
}
