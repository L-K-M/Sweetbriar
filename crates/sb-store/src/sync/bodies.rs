//! IMAP body acquisition (spec/04 "Sync loop" step 4, spec/02
//! "Acquisitions: immutable originals"): the queue of logical messages
//! without a body, one fetched body committed as their acquisition, and
//! the account's coverage.
//!
//! A body is fetched once per logical message, whatever the number of
//! its occurrences. The caller checks the mailbox's epoch and the
//! policy's identity before committing (spec/04 step 4); this module
//! never decides that bytes belong to a message.

use std::collections::BTreeSet;

use rusqlite::{OptionalExtension, Transaction, params};

use super::headers::{HeaderColumns, MAX_HEADER_BATCH_BYTES};
use crate::imports::{AcquisitionSource, ImportSummary, save_summary, store_acquisition};
use crate::list_rows;
use crate::objects::{PublishedObject, ReservationRelease, release_reservation};
use crate::proton::listing::{current_occurrences, store_headers};
use crate::schema::classify;
use crate::{StoreError, Timestamp, threads};

/// The most bodies one queue call returns (spec/04 "Acquire bodies").
pub const MAX_PENDING_BODIES: usize = 500;

/// One logical message the body queue may fetch next, with the
/// occurrence to fetch it from and what the identity check compares
/// against (spec/04 step 4).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingImapBody {
    pub message_id: i64,
    pub occurrence_id: i64,
    pub mailbox_id: i64,
    /// The mailbox's decoded IMAP name.
    pub remote_name: String,
    pub uidvalidity: u32,
    pub uid: u32,
    /// The message's provider key (`proton_bridge`: X-Pm-Internal-Id).
    pub provider_key: Option<String>,
    /// The stored `message_headers.header_message_id`, for the generic
    /// policy's identity check.
    pub header_message_id: Option<String>,
    /// The stored `message_headers.date_header`, in epoch milliseconds.
    pub date_header: Option<i64>,
}

/// One fetched IMAP body, as the transport and the MIME leaf leave it:
/// the published object, the message's header section with its parsed
/// columns, and the body's summary.
pub struct ImapBody {
    pub account_id: String,
    pub message_id: i64,
    pub object: PublishedObject,
    /// The occurrence this fetch came from, as its locator.
    pub source_ref: String,
    pub raw_header: Vec<u8>,
    pub columns: HeaderColumns,
    pub summary: ImportSummary,
}

/// What one committed body wrote.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ImapBodyCommit {
    pub message_id: i64,
    pub acquisition_id: i64,
    /// Whether these bytes are a new acquisition; a replay of the same
    /// source, or bytes another source already held, is not.
    pub new_object: bool,
}

/// The account of an IMAP message that has no body yet, or `None` when
/// the message is not an unacquired IMAP message (spec/04 "Acquire
/// bodies": an opened message joins the queue).
pub fn imap_open_state(tx: &Transaction, message_id: i64) -> Result<Option<String>, StoreError> {
    tx.query_row(
        "SELECT lm.account_id FROM logical_messages lm
         JOIN accounts a ON a.account_id = lm.account_id
         WHERE lm.message_id = ?1 AND lm.acquisition_id IS NULL AND a.kind = 'imap'",
        params![message_id],
        |row| row.get(0),
    )
    .optional()
    .map_err(|e| classify(e, "read an IMAP message's open state"))
}

/// The account's bodies to fetch (spec/04 "Acquire bodies"): the opened
/// `first` message ids that still qualify, in the given order, then the
/// newest qualifying messages. A message qualifies while it has no
/// acquisition and a `present` occurrence.
///
/// `NotFound` for an unknown account; `InvalidInput` for a non-IMAP
/// account or a limit above [`MAX_PENDING_BODIES`].
pub fn pending_imap_bodies(
    tx: &Transaction,
    account_id: &str,
    first: &[i64],
    limit: usize,
) -> Result<Vec<PendingImapBody>, StoreError> {
    if limit > MAX_PENDING_BODIES {
        return Err(invalid("the IMAP body queue limit is too large"));
    }
    require_imap_account(tx, account_id)?;
    let mut pending: Vec<PendingImapBody> = Vec::new();
    let mut seen: BTreeSet<i64> = BTreeSet::new();
    for message_id in first {
        if pending.len() >= limit {
            break;
        }
        if let Some(body) = qualifying(tx, account_id, *message_id)?
            && seen.insert(body.message_id)
        {
            pending.push(body);
        }
    }
    if pending.len() < limit {
        for body in newest_pending(tx, account_id, limit - pending.len())? {
            if seen.insert(body.message_id) {
                pending.push(body);
            }
        }
    }
    Ok(pending)
}

/// The one occurrence a message's body is fetched from, with the
/// evidence the identity check compares.
fn qualifying(
    tx: &Transaction,
    account_id: &str,
    message_id: i64,
) -> Result<Option<PendingImapBody>, StoreError> {
    tx.query_row(
        "SELECT o.occurrence_id, o.mailbox_id, m.remote_name, o.uidvalidity, o.uid,
                lm.provider_key, mh.header_message_id, mh.date_header
         FROM logical_messages lm
         JOIN occurrences o ON o.occurrence_id = (
             SELECT o2.occurrence_id FROM occurrences o2
             WHERE o2.message_id = lm.message_id AND o2.state = 'present'
             ORDER BY o2.occurrence_id LIMIT 1)
         JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
         LEFT JOIN message_headers mh ON mh.message_id = lm.message_id
         WHERE lm.message_id = ?1 AND lm.account_id = ?2 AND lm.acquisition_id IS NULL",
        params![message_id, account_id],
        |row| {
            Ok(PendingImapBody {
                message_id,
                occurrence_id: row.get(0)?,
                mailbox_id: row.get(1)?,
                remote_name: row.get(2)?,
                uidvalidity: row.get::<_, i64>(3)? as u32,
                uid: row.get::<_, i64>(4)? as u32,
                provider_key: row.get(5)?,
                header_message_id: row.get(6)?,
                date_header: row.get(7)?,
            })
        },
    )
    .optional()
    .map_err(|e| classify(e, "read a pending IMAP body"))
}

/// The account's newest qualifying messages, newest first.
fn newest_pending(
    tx: &Transaction,
    account_id: &str,
    limit: usize,
) -> Result<Vec<PendingImapBody>, StoreError> {
    let read = |e| classify(e, "read the IMAP body queue");
    let mut statement = tx
        .prepare(
            "SELECT lm.message_id FROM logical_messages lm
             JOIN occurrences o ON o.message_id = lm.message_id AND o.state = 'present'
             WHERE lm.account_id = ?1 AND lm.acquisition_id IS NULL
             GROUP BY lm.message_id
             ORDER BY MAX(COALESCE(o.internal_date, o.first_seen_at)) DESC, lm.message_id DESC
             LIMIT ?2",
        )
        .map_err(read)?;
    let ids = statement
        .query_map(
            params![account_id, i64::try_from(limit).unwrap_or(i64::MAX)],
            |row| row.get::<_, i64>(0),
        )
        .map_err(read)?;
    let mut pending = Vec::new();
    for id in ids {
        let message_id = id.map_err(read)?;
        if let Some(body) = qualifying(tx, account_id, message_id)? {
            pending.push(body);
        }
    }
    Ok(pending)
}

/// Commit one fetched body (spec/04 "Sync loop" step 4), in the
/// caller's transaction. The account must be an IMAP account and
/// `message_id` must name one of its logical messages; a body never
/// creates one. Everything commits together and the reservation is
/// released last.
///
/// `NotFound` for a non-IMAP account or a message of another account;
/// `Conflict` when the same source ref delivered different bytes (an
/// original is never overwritten).
pub fn commit_imap_body(
    tx: &Transaction,
    body: &ImapBody,
    now: Timestamp,
) -> Result<ImapBodyCommit, StoreError> {
    require_imap_account(tx, &body.account_id)?;
    let message_id: Option<i64> = tx
        .query_row(
            "SELECT message_id FROM logical_messages
             WHERE message_id = ?1 AND account_id = ?2",
            params![body.message_id, body.account_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| classify(e, "find the IMAP message"))?;
    let Some(message_id) = message_id else {
        return Err(StoreError::not_found(format!(
            "account {} has no message {}",
            body.account_id, body.message_id
        )));
    };
    let hash = body.object.id().sha256_hex();
    let length = i64::try_from(body.object.id().byte_length())
        .map_err(|_| StoreError::corrupt("an IMAP body exceeds SQLite's range"))?;
    let previous: Option<(i64, String)> = tx
        .query_row(
            "SELECT s.acquisition_id, a.content_sha256
             FROM acquisition_sources s JOIN acquisitions a USING(acquisition_id)
             WHERE s.account_id = ?1 AND s.source_kind = 'imap_fetch' AND s.source_ref = ?2",
            params![body.account_id, body.source_ref],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(|e| classify(e, "find the IMAP fetch source"))?;
    if let Some((acquisition_id, bytes)) = previous {
        if bytes != hash {
            return Err(StoreError::conflict(format!(
                "IMAP source {} delivered different bytes",
                body.source_ref
            )));
        }
        // The source row is the idempotency record: a replay after a
        // crash changes nothing, and a later fetch's link stays.
        release_reservation(tx, &body.object, ReservationRelease::Tolerated)?;
        return Ok(ImapBodyCommit {
            message_id,
            acquisition_id,
            new_object: false,
        });
    }
    let (acquisition_id, new_object) = store_acquisition(
        tx,
        &AcquisitionSource {
            account_id: &body.account_id,
            source_kind: "imap_fetch",
            source_ref: &body.source_ref,
        },
        &hash,
        length,
        None,
        now,
    )?;
    // A body fetched later replaces the message's acquisition; the old
    // acquisition and its source row stay, since originals are
    // immutable (spec/02).
    tx.execute(
        "UPDATE logical_messages SET acquisition_id = ?2 WHERE message_id = ?1",
        params![message_id, acquisition_id],
    )
    .map_err(|e| classify(e, "link the IMAP body"))?;
    store_headers(tx, message_id, &body.raw_header, &body.columns, now)?;
    let stored = save_summary(tx, acquisition_id, &body.summary)?;
    let mut changed = BTreeSet::new();
    for (occurrence_id, _) in current_occurrences(tx, message_id)? {
        changed.insert(occurrence_id);
    }
    if stored && !new_object {
        // A first summary for bytes already held changes the rows of
        // every message sharing them (spec/02).
        changed.extend(list_rows::sharing_acquisition(tx, acquisition_id)?);
    }
    let mut remaining = MAX_HEADER_BATCH_BYTES
        .checked_sub(body.raw_header.len())
        .ok_or_else(|| invalid("an IMAP header block exceeds the write budget"))?;
    if list_rows::refresh_priced(tx, &changed, &mut |bytes| {
        remaining = remaining
            .checked_sub(bytes)
            .ok_or_else(|| invalid("an IMAP body's list rows exceed the write budget"))?;
        Ok(())
    })? {
        list_rows::advance_generation(tx)?;
    }
    // The body's References arrive after the headers, so thread sources
    // changed and a rebuild is due.
    threads::note_new_messages(tx)?;
    crate::seen::note_inputs(tx)?;
    release_reservation(tx, &body.object, ReservationRelease::Required)?;
    Ok(ImapBodyCommit {
        message_id,
        acquisition_id,
        new_object,
    })
}

/// One mailbox's coverage (spec/04 "Coverage").
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImapMailboxCoverage {
    pub mailbox_id: i64,
    pub remote_name: String,
    /// Whether every UID the last complete inventory reported below
    /// `uidnext` has an occurrence.
    pub headers_complete: bool,
    /// Logical messages with a `present` occurrence here.
    pub messages: i64,
    /// Of those, the ones with a body.
    pub with_bodies: i64,
}

/// An IMAP account's coverage: each mailbox's header completeness and
/// how many of its messages have bodies, with the account's totals.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImapCoverage {
    pub mailboxes: Vec<ImapMailboxCoverage>,
    /// The account's logical messages with a `present` occurrence.
    pub messages: i64,
    /// Of those, the ones with a body.
    pub with_bodies: i64,
}

/// One IMAP account's coverage (spec/04 "Coverage", spec/06). Nothing
/// here writes.
///
/// `NotFound` for an unknown account; `InvalidInput` for a non-IMAP one.
pub fn imap_coverage(tx: &Transaction, account_id: &str) -> Result<ImapCoverage, StoreError> {
    require_imap_account(tx, account_id)?;
    let read = |e| classify(e, "read an IMAP account's coverage");
    let mut statement = tx
        .prepare(
            "SELECT m.mailbox_id, m.remote_name, m.uidvalidity, m.uidnext, m.listed_uids,
                    (SELECT COUNT(DISTINCT o.message_id) FROM occurrences o
                     WHERE o.mailbox_id = m.mailbox_id AND o.state = 'present'),
                    (SELECT COUNT(DISTINCT o.message_id) FROM occurrences o
                     JOIN logical_messages lm ON lm.message_id = o.message_id
                     WHERE o.mailbox_id = m.mailbox_id AND o.state = 'present'
                       AND lm.acquisition_id IS NOT NULL),
                    (SELECT COUNT(*) FROM occurrences o
                     WHERE o.mailbox_id = m.mailbox_id AND o.uidvalidity = m.uidvalidity
                       AND o.state IN ('present', 'vanish_pending')
                       AND (m.uidnext IS NULL OR o.uid < m.uidnext))
             FROM mailboxes m
             WHERE m.account_id = ?1 AND m.selectable = 1 AND m.sync_state <> 'gone'
             ORDER BY (m.remote_name = 'INBOX') DESC, m.remote_name",
        )
        .map_err(read)?;
    let rows = statement
        .query_map(params![account_id], |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<i64>>(4)?,
                row.get::<_, i64>(5)?,
                row.get::<_, i64>(6)?,
                row.get::<_, i64>(7)?,
            ))
        })
        .map_err(read)?;
    let mut mailboxes = Vec::new();
    for row in rows {
        let (mailbox_id, remote_name, listed, messages, with_bodies, stored) = row.map_err(read)?;
        mailboxes.push(ImapMailboxCoverage {
            mailbox_id,
            remote_name,
            headers_complete: listed.is_some_and(|listed| listed == stored),
            messages,
            with_bodies,
        });
    }
    let (messages, with_bodies): (i64, i64) = tx
        .query_row(
            "SELECT COUNT(DISTINCT lm.message_id),
                    COUNT(DISTINCT CASE WHEN lm.acquisition_id IS NOT NULL THEN lm.message_id END)
             FROM logical_messages lm
             JOIN occurrences o ON o.message_id = lm.message_id AND o.state = 'present'
             WHERE lm.account_id = ?1",
            params![account_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(read)?;
    Ok(ImapCoverage {
        mailboxes,
        messages,
        with_bodies,
    })
}

/// The account must exist and sync over IMAP.
fn require_imap_account(tx: &Transaction, account_id: &str) -> Result<(), StoreError> {
    let kind: Option<String> = tx
        .query_row(
            "SELECT kind FROM accounts WHERE account_id = ?1",
            params![account_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| classify(e, "read the account kind"))?;
    match kind.as_deref() {
        Some("imap") => Ok(()),
        Some(_) => Err(invalid("only an IMAP account has a body queue")),
        None => Err(StoreError::not_found(format!("account {account_id}"))),
    }
}

fn invalid(message: &str) -> StoreError {
    StoreError::InvalidInput {
        message: message.to_owned(),
    }
}
