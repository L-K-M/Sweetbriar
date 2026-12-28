//! The account's IDLE watcher (spec/04 "Connections" and step 8): a
//! second session that idles on INBOX and wakes the sync worker on
//! every hint. Hints are triggers, never a journal: the worker's pass
//! reads what changed. The watcher records no account state; the sync
//! worker's own session reports Bridge's health, and a watcher that
//! cannot connect only leaves the worker polling.

use std::future::pending;
use std::time::{Duration, Instant};

use sb_resources::{Connector, IdleEvent, ImapError, MailboxNotice, Reconnector};
use tokio::sync::watch;

use super::{AccountConnector, nudged, stopped};

/// The mailbox the watcher idles on (spec/04: one IDLE on INBOX).
pub(super) const INBOX: &str = "INBOX";

/// Whether a stored mailbox name is INBOX, which IMAP matches
/// case-insensitively (RFC 9051 section 5.1): a server may list it as
/// `Inbox`, and the policy gives that name the inbox role.
pub(super) fn is_inbox(remote_name: &str) -> bool {
    remote_name.eq_ignore_ascii_case(INBOX)
}

/// How long a live session rests between INBOX passes while IDLE is
/// not running (spec/04 "Pace").
pub(super) const POLL_INTERVAL: Duration = Duration::from_secs(60);

/// How often a pass covers every mailbox, not only INBOX: spec/04's
/// interval for the mailboxes IDLE does not watch.
pub(super) const FULL_INTERVAL: Duration = Duration::from_secs(15 * 60);

/// How often the worker looks for changes in the mailboxes other than
/// INBOX between two full passes (spec/04 step 5).
pub(super) const LOOK_INTERVAL: Duration = Duration::from_secs(3 * 60);

/// How soon after a look a hint can bring the next one. A look asks about
/// every mailbox, and a mailing list's traffic hints all day.
pub(super) const HINTED_LOOK_INTERVAL: Duration = Duration::from_secs(15);

/// What the watcher tells the sync worker.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct IdleState {
    /// Whether IDLE runs now; while it doesn't, the worker polls INBOX.
    pub live: bool,
    /// Counts the hints about INBOX.
    pub inbox_hints: u64,
    /// Counts the hints about the other mailboxes, which only a server
    /// with NOTIFY sends.
    pub other_hints: u64,
    /// Counts the hints that the mailbox list changed.
    pub list_hints: u64,
}

/// Which mailboxes a pass covers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Scope {
    /// LIST, then every selectable mailbox.
    All,
    /// INBOX, and the other mailboxes whose STATUS changed.
    Changed,
    /// INBOX alone, after a hint or a poll.
    Inbox,
}

/// When the worker's passes run: a full pass first and every
/// `FULL_INTERVAL` or when the mailbox list changed, a look at the
/// other mailboxes every `LOOK_INTERVAL` between them and on a hint about
/// one, an INBOX pass on each hint about it, or every `POLL_INTERVAL`
/// while IDLE is not live.
pub(super) struct Schedule {
    next_full: Instant,
    next_look: Instant,
    /// When a hint about another mailbox may bring a look.
    next_hinted_look: Instant,
    inbox_seen: u64,
    other_seen: u64,
    list_seen: u64,
}

impl Schedule {
    pub(super) fn new(now: Instant) -> Self {
        Self {
            next_full: now,
            next_look: now + LOOK_INTERVAL,
            next_hinted_look: now,
            inbox_seen: 0,
            other_seen: 0,
            list_seen: 0,
        }
    }

    /// Whether a hint arrived since the last pass began. IDLE starting
    /// or stopping alone is no reason for a pass; it only changes the
    /// rest.
    pub(super) fn hinted(&self, now: Instant, idle: IdleState) -> bool {
        idle.inbox_hints != self.inbox_seen
            || idle.list_hints != self.list_seen
            || (idle.other_hints != self.other_seen && now >= self.next_hinted_look)
    }

    /// The scope of the pass starting now; the hints seen so far are
    /// covered by it.
    pub(super) fn scope(&mut self, now: Instant, idle: IdleState) -> Scope {
        let list_changed = idle.list_hints != self.list_seen;
        let other_changed = idle.other_hints != self.other_seen;
        self.inbox_seen = idle.inbox_hints;
        self.list_seen = idle.list_hints;
        let scope = if now >= self.next_full || list_changed {
            self.next_full = now + FULL_INTERVAL;
            Scope::All
        } else if now >= self.next_look || (other_changed && now >= self.next_hinted_look) {
            Scope::Changed
        } else {
            return Scope::Inbox;
        };
        self.other_seen = idle.other_hints;
        self.next_look = now + LOOK_INTERVAL;
        self.next_hinted_look = now + HINTED_LOOK_INTERVAL;
        scope
    }

    /// Look at the other mailboxes with the next pass, which starts now:
    /// the worker changed one of them.
    pub(super) fn look_now(&mut self, now: Instant) {
        self.next_look = now;
    }

    /// How long to rest after a pass, unless a hint arrives first.
    pub(super) fn rest(&self, now: Instant, idle: IdleState) -> Duration {
        let mut next = self.next_full.min(self.next_look);
        if idle.other_hints != self.other_seen {
            next = next.min(self.next_hinted_look);
        }
        let next = next.saturating_duration_since(now);
        if idle.live {
            next
        } else {
            next.min(POLL_INTERVAL)
        }
    }
}

/// Idle on INBOX until the worker stops or drops its receiver. A
/// failed session reconnects through the backoff, and a network that
/// changed or came back replaces the session at once, since an idle
/// socket can be dead for its whole renewal without saying so; a failure
/// the backoff will not retry, or a server without IDLE, ends the watcher
/// and leaves the worker polling. A server with NOTIFY (RFC 5465) reports
/// the other mailboxes too; one whose session fails with it is not asked
/// again, since the worker looks at them by itself anyway.
pub(super) async fn watch_inbox(
    mut connector: AccountConnector,
    stop: watch::Receiver<bool>,
    mut network: watch::Receiver<()>,
    state: watch::Sender<IdleState>,
) {
    let mut reconnector = Reconnector::new();
    let mut failure: Option<ImapError> = None;
    let mut asks_about_others = true;
    loop {
        let connected = match failure.take() {
            None => tokio::select! {
                result = connector.connect() => result,
                () = nudged(&mut network) => continue,
                () = ended(&stop, &state) => return,
            },
            Some(failure) => {
                let mut again = false;
                let interrupted = async {
                    tokio::select! {
                        () = nudged(&mut network) => again = true,
                        () = ended(&stop, &state) => {}
                    }
                };
                let retried = reconnector
                    .retry(failure, &mut connector, interrupted, |_| {})
                    .await;
                match retried {
                    Ok(connection) => Ok(connection),
                    Err(_) if again => {
                        reconnector = Reconnector::new();
                        continue;
                    }
                    // Stopped, or a pause the sync worker records itself.
                    Err(_) => return,
                }
            }
        };
        let mut connection = match connected {
            Ok(connection) => connection,
            Err(error) => {
                failure = Some(error);
                continue;
            }
        };
        let selected = tokio::select! {
            result = connection.examine(INBOX) => result,
            () = ended(&stop, &state) => return,
        };
        if let Err(error) = selected {
            failure = Some(error);
            continue;
        }
        let mut told_about_others = false;
        if asks_about_others {
            let asked = tokio::select! {
                result = connection.notify_others() => result,
                () = ended(&stop, &state) => return,
            };
            match asked {
                Ok(accepted) => told_about_others = accepted,
                Err(error) => {
                    asks_about_others = false;
                    failure = Some(error);
                    continue;
                }
            }
        }
        // Dropping the IDLE future on stop closes the socket at once;
        // a graceful DONE could hold shutdown for its 30 s deadline.
        let watched = tokio::select! {
            result = connection.watch_idle(pending(), |event| hint(&state, &event)) => Some(result),
            () = nudged(&mut network) => None,
            () = ended(&stop, &state) => return,
        };
        state.send_if_modified(|current| std::mem::replace(&mut current.live, false));
        let Some(watched) = watched else {
            continue;
        };
        match watched {
            Err(ImapError::IdleUnavailable) => return,
            Err(error) => {
                // A lost connection says nothing about NOTIFY; an answer
                // this client can't read may be one of its reports.
                asks_about_others &= !(told_about_others && matches!(error, ImapError::Malformed));
                failure = Some(error);
            }
            // IDLE never ends by itself while its stop is pending.
            Ok(()) => failure = Some(ImapError::Closed),
        }
    }
}

/// Pass one IDLE event on, coalesced: the worker reads counts, not
/// events.
fn hint(state: &watch::Sender<IdleState>, event: &IdleEvent<'_>) {
    match event {
        IdleEvent::Started { .. } => {
            state.send_if_modified(|current| !std::mem::replace(&mut current.live, true));
        }
        IdleEvent::Notice(MailboxNotice::Changed { .. }) => {
            state.send_modify(|current| current.inbox_hints += 1);
        }
        IdleEvent::Notice(MailboxNotice::OtherChanged) => {
            state.send_modify(|current| current.other_hints += 1);
        }
        IdleEvent::Notice(MailboxNotice::MailboxListChanged) => {
            state.send_modify(|current| current.list_hints += 1);
        }
        IdleEvent::Notice(_) => {}
    }
}

/// Resolves when the worker is told to stop or has ended.
async fn ended(stop: &watch::Receiver<bool>, state: &watch::Sender<IdleState>) {
    tokio::select! {
        () = stopped(stop.clone()) => {}
        () = state.closed() => {}
    }
}

#[cfg(test)]
mod tests;
