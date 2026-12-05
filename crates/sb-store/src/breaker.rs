//! The breaker across account kinds (spec/04 "The breaker", whose
//! rules 04-sync-proton shares): one command resolves an event of a
//! Proton account or of an IMAP account, each through its own store
//! path. The event rows, the states and the user's choices are the
//! same for both.

use rusqlite::{OptionalExtension, Transaction};

use crate::proton::breaker::{BreakerResolution, Classified};
use crate::schema::classify;
use crate::{StoreError, Timestamp};

/// Resolve a breaker event with the user's choice, by the kind of the
/// account it belongs to: Accept applies the disappearances the event
/// holds, Keep leaves them withheld, and either lifts the account's
/// pause. An unknown event is `NotFound`; an event of an account kind
/// that opens none (the local archive) is `Conflict`.
pub fn resolve_account_breaker_event(
    tx: &Transaction,
    event_id: &str,
    choice: BreakerResolution,
    now: Timestamp,
) -> Result<Classified, StoreError> {
    let kind: Option<String> = tx
        .query_row(
            "SELECT a.kind FROM breaker_events b
             JOIN accounts a ON a.account_id = b.account_id
             WHERE b.event_id = ?1",
            [event_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| classify(e, "read a breaker event's account"))?;
    match kind.as_deref() {
        Some("proton") => crate::proton::breaker::resolve_breaker_event(tx, event_id, choice, now),
        Some("imap") => crate::sync::resolve_imap_breaker_event(tx, event_id, choice, now),
        Some(_) => Err(StoreError::conflict(format!(
            "breaker event {event_id} belongs to an account that opens none"
        ))),
        None => Err(StoreError::not_found(format!("breaker event {event_id}"))),
    }
}
