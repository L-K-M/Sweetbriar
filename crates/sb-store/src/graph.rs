//! Microsoft 365 archive writes. A single worker owns each account's
//! cursors. A replay after a partial page reuses the immutable message ID.
use std::collections::BTreeSet;

use rusqlite::{OptionalExtension, Transaction, params};

use crate::accounts::next_account_sort_order;
use crate::appearance::initialize_account_appearance;
use crate::imports::{AcquisitionSource, ImportSummary, save_summary, store_acquisition};
use crate::objects::{PublishedObject, ReservationRelease, release_reservation};
use crate::{StoreError, Timestamp, list_rows, schema::classify, seen, threads};

pub struct GraphAccount {
    pub account_id: String,
    pub tenant: String,
    pub client: String,
    pub object_id: String,
}

fn sql(error: rusqlite::Error) -> StoreError {
    classify(error, "store Microsoft 365 mail")
}

pub fn graph_accounts(tx: &Transaction) -> Result<Vec<GraphAccount>, StoreError> {
    let mut statement = tx
        .prepare(
            "SELECT account_id,tenant,client,object_id FROM graph_accounts
        JOIN accounts USING(account_id) WHERE kind='graph' AND state='active'",
        )
        .map_err(sql)?;
    statement
        .query_map([], |r| {
            Ok(GraphAccount {
                account_id: r.get(0)?,
                tenant: r.get(1)?,
                client: r.get(2)?,
                object_id: r.get(3)?,
            })
        })
        .map_err(sql)?
        .collect::<Result<_, _>>()
        .map_err(sql)
}

pub fn graph_id(
    tx: &Transaction,
    tenant: &str,
    object: &str,
) -> Result<Option<String>, StoreError> {
    tx.query_row(
        "SELECT account_id FROM graph_accounts JOIN accounts USING(account_id)
         WHERE kind='graph' AND tenant=?1 AND object_id=?2",
        params![tenant, object],
        |row| row.get(0),
    )
    .optional()
    .map_err(sql)
}

/// The lifecycle lock excludes sign-ins and pause/resume during setup.
/// Resolve the local ID with graph_id before storing the credential.
/// A mismatched ID cannot be silently substituted here since the credential
/// is keyed by this ID.
pub fn connect_graph(
    tx: &Transaction,
    a: &GraphAccount,
    name: &str,
    now: Timestamp,
) -> Result<(), StoreError> {
    if let Some(previous) = graph_id(tx, &a.tenant, &a.object_id)? {
        if previous != a.account_id {
            return Err(StoreError::conflict(
                "Microsoft 365 mailbox already connected",
            ));
        }
        clear_restored_cursors(tx, &a.account_id)?;
        tx.execute(
            "UPDATE graph_accounts SET client=?2,can_file=1 WHERE account_id=?1",
            params![a.account_id, a.client],
        )
        .map_err(sql)?;
        tx.execute(
            "UPDATE accounts SET state='active',state_reason=NULL,restore_pending=0,
                    revision=revision+1,config_generation=config_generation+1
                    WHERE account_id=?1 AND kind='graph'",
            [&a.account_id],
        )
        .map_err(sql)?;
        return Ok(());
    }
    tx.execute(
        "INSERT INTO accounts (account_id,kind,provider,display_name,state,sort_order,created_at)
        VALUES (?1,'graph','microsoft_graph',?2,'active',?3,?4)",
        params![
            a.account_id,
            name,
            next_account_sort_order(tx)?,
            now.as_millis()
        ],
    )
    .map_err(sql)?;
    tx.execute(
        "INSERT INTO graph_accounts(account_id,tenant,client,object_id,can_file) VALUES(?1,?2,?3,?4,1)",
        params![a.account_id, a.tenant, a.client, a.object_id],
    )
    .map_err(sql)?;
    initialize_account_appearance(tx, &a.account_id)?;
    Ok(())
}

/// Graph owns the one sending identity. Retain old rows for draft
/// history and preserve the signature on reauthorization.
pub fn set_sender(
    tx: &Transaction,
    id: &str,
    identity: &str,
    email: &str,
    name: &str,
) -> Result<(), StoreError> {
    if crate::query::AddressOperand::parse(email).is_err()
        || name.trim().is_empty()
        || name.contains(char::is_control)
        || !filing_account(tx, id)?
    {
        return Err(StoreError::InvalidInput {
            message: "Microsoft 365 returned an invalid sender.".into(),
        });
    }
    tx.execute(
        "UPDATE identities SET is_default=0, sendable='unavailable',revision=revision+1
                WHERE account_id=?1 AND email<>?2 AND (is_default=1 OR sendable<>'unavailable')",
        params![id, email],
    )
    .map_err(sql)?;
    tx.execute(
        "INSERT INTO identities(identity_id,account_id,email,display_name,is_default,sendable)
        VALUES(?1,?2,?3,?4,1,'validated')
        ON CONFLICT(account_id,email) DO UPDATE SET display_name=excluded.display_name,
        reply_to=NULL,is_default=1,sendable='validated',revision=identities.revision+1",
        params![identity, id, email, name],
    )
    .map_err(sql)?;
    Ok(())
}

/// Existing read-only connections have no verified sending identity.
pub fn has_sender(tx: &Transaction, account: &str) -> Result<bool, StoreError> {
    tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM identities WHERE account_id=?1
         AND is_default=1 AND sendable='validated')",
        [account],
        |r| r.get(0),
    )
    .map_err(sql)
}

/// The account worker is the sole submitter. Only an attempt that never
/// crossed the durable request boundary is safe to return to the queue.
pub fn recover_submissions(
    tx: &Transaction,
    account: &str,
    now: Timestamp,
) -> Result<(), StoreError> {
    let mut statement = tx
        .prepare(
            "SELECT attempt_id,graph_requested_at IS NOT NULL FROM send_attempts
         JOIN accounts USING(account_id) WHERE account_id=?1 AND kind='graph'
         AND provider='microsoft_graph' AND send_attempts.state='submitting'",
        )
        .map_err(sql)?;
    let interrupted = statement
        .query_map([account], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, bool>(1)?))
        })
        .map_err(sql)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(sql)?;
    for (id, requested) in interrupted {
        if requested {
            crate::send::mark_outcome_unknown(tx, &id, now)?;
        } else {
            crate::send::requeue_before_request(tx, &id, now)?;
        }
    }
    Ok(())
}

/// Recheck the route in the last transaction before POST. A confirmed
/// configuration change cannot silently substitute a new From address.
pub fn commit_submission(
    tx: &Transaction,
    attempt: &str,
    now: Timestamp,
) -> Result<bool, StoreError> {
    let updated = tx
        .execute(
            "UPDATE send_attempts AS s SET graph_requested_at=?2, updated_at=?2
         WHERE attempt_id=?1 AND state='submitting' AND graph_requested_at IS NULL
           AND EXISTS(SELECT 1 FROM accounts a JOIN graph_accounts g USING(account_id)
                JOIN identities i USING(account_id)
                WHERE a.account_id=s.account_id AND a.kind='graph' AND a.provider='microsoft_graph'
                AND a.state='active' AND g.can_file=1 AND a.config_generation=s.config_generation
                AND i.identity_id=s.identity_id AND i.email=s.envelope_from
                AND i.sendable='validated' AND i.is_default=1)",
            params![attempt, now.as_millis()],
        )
        .map_err(sql)?;
    Ok(updated == 1)
}

pub(crate) fn clear_restored_cursors(tx: &Transaction, id: &str) -> Result<(), StoreError> {
    tx.execute(
        "UPDATE mailboxes SET graph_cursor=NULL, sync_state='backfilling'
         WHERE account_id=?1 AND EXISTS (
             SELECT 1 FROM accounts WHERE account_id=?1 AND kind='graph' AND restore_pending=1)",
        [id],
    )
    .map_err(sql)?;
    Ok(())
}

pub fn graph_attention(tx: &Transaction, id: &str, reason: &str) -> Result<(), StoreError> {
    tx.execute(
        "UPDATE accounts SET state='needs_attention',state_reason=?2,revision=revision+1
        WHERE account_id=?1 AND kind='graph' AND state='active'",
        params![id, reason],
    )
    .map_err(sql)?;
    Ok(())
}

/// Non-Graph accounts use their own planner. Legacy registrations
/// require explicit consent before accepting even a local intent.
pub fn filing_account(tx: &Transaction, id: &str) -> Result<bool, StoreError> {
    match filing_grant(tx, id)? {
        None => Ok(false),
        Some(true) => Ok(true),
        Some(false) => Err(StoreError::InvalidInput {
            message:
                "Sign in again using Add Microsoft 365 Account to allow changes to your mailbox."
                    .into(),
        }),
    }
}

pub fn filing_grant(tx: &Transaction, id: &str) -> Result<Option<bool>, StoreError> {
    tx.query_row(
        "SELECT can_file FROM graph_accounts JOIN accounts USING(account_id)
     WHERE account_id=?1 AND kind='graph' AND provider='microsoft_graph'",
        [id],
        |r| r.get::<_, bool>(0),
    )
    .optional()
    .map_err(sql)
}

pub fn special_folder(
    tx: &Transaction,
    id: &str,
    key: &str,
    name: &str,
    role: &str,
) -> Result<(), StoreError> {
    let mailbox = graph_mailbox(tx, id, key, name, false)?;
    let previous: Vec<i64> = {
        let mut statement = tx
            .prepare(
                "SELECT mailbox_id FROM mailboxes
                 WHERE account_id=?1 AND role=?2 AND mailbox_id<>?3",
            )
            .map_err(sql)?;
        statement
            .query_map(params![id, role, mailbox.id], |row| row.get(0))
            .map_err(sql)?
            .collect::<Result<_, _>>()
            .map_err(sql)?
    };
    let cleared = tx
        .execute(
            "UPDATE mailboxes SET role=NULL,revision=revision+1
             WHERE account_id=?1 AND role=?2 AND mailbox_id<>?3",
            params![id, role, mailbox.id],
        )
        .map_err(sql)?;
    let assigned = tx
        .execute(
            "UPDATE mailboxes SET role=?2,revision=revision+1
             WHERE mailbox_id=?1 AND role IS NOT ?2",
            params![mailbox.id, role],
        )
        .map_err(sql)?;
    let mut copied = 0;
    for previous in previous {
        copied += tx
            .execute(
                "UPDATE d_list_rows SET mailbox_role=NULL
                 WHERE mailbox_id=?1 AND mailbox_role IS NOT NULL",
                [previous],
            )
            .map_err(sql)?;
    }
    copied += tx
        .execute(
            "UPDATE d_list_rows SET mailbox_role=?2
             WHERE mailbox_id=?1 AND mailbox_role IS NOT ?2",
            params![mailbox.id, role],
        )
        .map_err(sql)?;
    if cleared + assigned + copied > 0 {
        list_rows::advance_generation(tx)?;
    }
    Ok(())
}

pub struct GraphMailbox {
    pub id: i64,
    pub cursor: Option<String>,
}

pub fn graph_mailbox(
    tx: &Transaction,
    id: &str,
    key: &str,
    name: &str,
    inbox: bool,
) -> Result<GraphMailbox, StoreError> {
    let previous: Option<(i64, String, Option<String>, String)> = tx
        .query_row(
            "SELECT mailbox_id,remote_name,graph_cursor,sync_state FROM mailboxes
         WHERE account_id=?1 AND provider_key=?2",
            params![id, key],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()
        .map_err(sql)?;
    // Two folders with the same name can have different parents. Never
    // conflate them or use their display name as a sync key.
    let mut label = name.to_string();
    let mut suffix = 1;
    while tx
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM mailboxes
            WHERE account_id=?1 AND remote_name=?2 AND provider_key IS NOT ?3)",
            params![id, label, key],
            |r| r.get::<_, bool>(0),
        )
        .map_err(sql)?
    {
        suffix += 1;
        label = format!("{name} ({suffix})");
    }
    if let Some((mailbox, old, cursor, sync_state)) = previous {
        let mut changed = false;
        if old != label {
            tx.execute(
                "UPDATE mailboxes SET remote_name=?2,revision=revision+1 WHERE mailbox_id=?1",
                params![mailbox, label],
            )
            .map_err(sql)?;
            changed = true;
        }
        let cursor = if sync_state == "gone" {
            tx.execute(
                "UPDATE mailboxes SET sync_state='backfilling',graph_cursor=NULL,
                     revision=revision+1 WHERE mailbox_id=?1",
                [mailbox],
            )
            .map_err(sql)?;
            changed = true;
            None
        } else {
            cursor
        };
        if changed {
            list_rows::advance_generation(tx)?;
        }
        return Ok(GraphMailbox {
            id: mailbox,
            cursor,
        });
    }
    tx.execute(
        "INSERT INTO mailboxes(account_id,remote_name,role,kind,selectable,sync_state,provider_key)
        VALUES(?1,?2,?3,'folder',1,'backfilling',?4)",
        params![id, label, inbox.then_some("inbox"), key],
    )
    .map_err(sql)?;
    let mailbox = tx.last_insert_rowid();
    list_rows::advance_generation(tx)?;
    Ok(GraphMailbox {
        id: mailbox,
        cursor: None,
    })
}

/// Mark a folder Microsoft 365 no longer lists as gone. It stays for
/// history and is excluded from filing pickers; if it returns, its
/// next sync starts fresh.
pub fn retire_graph_mailbox(
    tx: &Transaction,
    account_id: &str,
    key: &str,
) -> Result<bool, StoreError> {
    let Some(mailbox_id) = tx
        .query_row(
            "SELECT mailbox_id FROM mailboxes WHERE account_id=?1 AND provider_key=?2",
            params![account_id, key],
            |row| row.get::<_, i64>(0),
        )
        .optional()
        .map_err(sql)?
    else {
        return Ok(false);
    };
    let changed = tx
        .execute(
            "UPDATE mailboxes SET graph_cursor=NULL,sync_state='gone',revision=revision+1
             WHERE mailbox_id=?1 AND sync_state<>'gone'",
            [mailbox_id],
        )
        .map_err(sql)?;
    let dropped = tx
        .execute(
            "DELETE FROM graph_unfetched WHERE mailbox_id=?1",
            [mailbox_id],
        )
        .map_err(sql)?;
    if changed > 0 {
        list_rows::advance_generation(tx)?;
    }
    Ok(changed + dropped > 0)
}

/// A Graph delta removal takes matching occurrences in this folder out
/// of the list while keeping the archived logical message and object.
pub fn vanish_graph_messages(
    tx: &Transaction,
    account: &str,
    mailbox: i64,
    keys: &[String],
) -> Result<(), StoreError> {
    if keys.is_empty() {
        return Ok(());
    }
    forget_unfetched(tx, account, mailbox, keys)?;
    let mut affected = BTreeSet::new();
    let mut statement = tx
        .prepare(
            "SELECT o.occurrence_id FROM occurrences o
             JOIN logical_messages l USING(message_id)
             WHERE l.account_id=?1 AND l.provider_key=?2 AND o.mailbox_id=?3
               AND o.state IN ('present','vanish_pending')",
        )
        .map_err(sql)?;
    for key in keys {
        let rows = statement
            .query_map(params![account, key, mailbox], |row| row.get::<_, i64>(0))
            .map_err(sql)?;
        for occurrence in rows {
            affected.insert(occurrence.map_err(sql)?);
        }
    }
    drop(statement);
    for occurrence in &affected {
        tx.execute(
            "UPDATE occurrences SET state='vanished' WHERE occurrence_id=?1",
            [occurrence],
        )
        .map_err(sql)?;
    }
    if !affected.is_empty() {
        refresh(tx, &affected)?;
    }
    Ok(())
}

/// A search folder shows messages that live in other folders. One synced
/// as a folder took its messages over, as each has one place here. It
/// becomes a view, and the account's listings start over, which puts every
/// message back. Does nothing for one the archive holds no folder for.
pub fn leave_search_folder(tx: &Transaction, id: &str, key: &str) -> Result<(), StoreError> {
    let taken = tx
        .execute(
            "UPDATE mailboxes SET kind='virtual',revision=revision+1
             WHERE account_id=?1 AND provider_key=?2 AND kind='folder'",
            params![id, key],
        )
        .map_err(sql)?;
    if taken == 0 {
        return Ok(());
    }

    // Listing the message's own folder records it again.
    tx.execute(
        "DELETE FROM graph_unfetched WHERE mailbox_id IN
           (SELECT mailbox_id FROM mailboxes WHERE account_id=?1 AND provider_key=?2)",
        params![id, key],
    )
    .map_err(sql)?;
    tx.execute(
        "UPDATE mailboxes SET graph_cursor=NULL,
             sync_state=CASE kind WHEN 'virtual' THEN 'synced' ELSE 'backfilling' END
         WHERE account_id=?1",
        [id],
    )
    .map_err(sql)?;
    list_rows::advance_generation(tx).map(drop)
}

pub fn graph_checkpoint(
    tx: &Transaction,
    mailbox: i64,
    link: Option<&str>,
    done: bool,
) -> Result<(), StoreError> {
    tx.execute(
        "UPDATE mailboxes SET graph_cursor=?2,sync_state=?3 WHERE mailbox_id=?1",
        params![mailbox, link, if done { "synced" } else { "backfilling" }],
    )
    .map_err(sql)?;
    Ok(())
}

#[derive(Clone)]
pub struct GraphMessage {
    pub account: String,
    pub mailbox: i64,
    pub key: String,
    /// `None` when the change didn't name the property.
    pub read: Option<bool>,
    pub starred: Option<bool>,
    pub draft: Option<bool>,
}

/// Why Microsoft 365 listed a message and did not deliver it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UnfetchedReason {
    /// Access to this one message was refused.
    Refused,
    /// The message exceeds the download limit.
    TooLarge,
}

const FIRST_RETRY_MS: i64 = 60 * 60 * 1000;
const LAST_RETRY_MS: i64 = 24 * FIRST_RETRY_MS;

/// Record a message that could not be fetched, so the folder's delta
/// link can move past it (04-sync-graph). A refused one is asked for
/// again after an hour, then four times as long each time, up to a day;
/// one over the limit is not, as its size won't change.
pub fn note_unfetched(
    tx: &Transaction,
    m: &GraphMessage,
    reason: UnfetchedReason,
    now: Timestamp,
) -> Result<(), StoreError> {
    let earlier: i64 = tx
        .query_row(
            "SELECT attempts FROM graph_unfetched WHERE account_id=?1 AND provider_key=?2",
            params![m.account, m.key],
            |r| r.get(0),
        )
        .optional()
        .map_err(sql)?
        .unwrap_or(0);
    let (name, next) = match reason {
        UnfetchedReason::Refused => {
            let wait = 4_i64
                .checked_pow(u32::try_from(earlier).unwrap_or(u32::MAX))
                .and_then(|factor| factor.checked_mul(FIRST_RETRY_MS))
                .map_or(LAST_RETRY_MS, |wait| wait.min(LAST_RETRY_MS));
            ("refused", Some(now.as_millis().saturating_add(wait)))
        }
        UnfetchedReason::TooLarge => ("too_large", None),
    };
    tx.execute(
        "INSERT INTO graph_unfetched
           (account_id,provider_key,mailbox_id,reason,attempts,first_at,next_attempt_at)
         VALUES(?1,?2,?3,?4,1,?5,?6)
         ON CONFLICT(account_id,provider_key) DO UPDATE SET mailbox_id=excluded.mailbox_id,
           reason=excluded.reason,attempts=attempts+1,next_attempt_at=excluded.next_attempt_at",
        params![m.account, m.key, m.mailbox, name, now.as_millis(), next],
    )
    .map_err(sql)?;
    Ok(())
}

/// The refused messages whose next attempt is due, oldest first.
pub fn due_unfetched(
    tx: &Transaction,
    account: &str,
    now: Timestamp,
    limit: usize,
) -> Result<Vec<GraphMessage>, StoreError> {
    let mut statement = tx
        .prepare(
            "SELECT provider_key,mailbox_id FROM graph_unfetched
             WHERE account_id=?1 AND next_attempt_at<=?2
             ORDER BY next_attempt_at,provider_key LIMIT ?3",
        )
        .map_err(sql)?;
    statement
        .query_map(params![account, now.as_millis(), limit as i64], |r| {
            Ok(GraphMessage {
                account: account.to_owned(),
                mailbox: r.get(1)?,
                key: r.get(0)?,
                read: None,
                starred: None,
                draft: None,
            })
        })
        .map_err(sql)?
        .collect::<Result<_, _>>()
        .map_err(sql)
}

/// Drop the records of messages that left `mailbox`. One that moved is
/// recorded under its new folder and stays.
pub fn forget_unfetched(
    tx: &Transaction,
    account: &str,
    mailbox: i64,
    keys: &[String],
) -> Result<(), StoreError> {
    let mut statement = tx
        .prepare(
            "DELETE FROM graph_unfetched
             WHERE account_id=?1 AND mailbox_id=?2 AND provider_key=?3",
        )
        .map_err(sql)?;
    for key in keys {
        statement
            .execute(params![account, mailbox, key])
            .map_err(sql)?;
    }
    Ok(())
}

/// How many listed messages the account's archive lacks.
pub fn unfetched_count(tx: &Transaction, account: &str) -> Result<u64, StoreError> {
    let count: i64 = tx
        .query_row(
            "SELECT count(*) FROM graph_unfetched WHERE account_id=?1",
            [account],
            |r| r.get(0),
        )
        .map_err(sql)?;
    u64::try_from(count).map_err(|_| StoreError::corrupt("a negative message count"))
}

/// Reflect a move or flag change without replacing the archived original.
/// A missing occurrence requests a MIME fetch.
pub fn update_graph_message(
    tx: &Transaction,
    m: &GraphMessage,
    now: Timestamp,
) -> Result<bool, StoreError> {
    let current: Option<i64> = tx
        .query_row(
            "SELECT o.occurrence_id FROM logical_messages l JOIN occurrences o USING(message_id)
         WHERE l.account_id=?1 AND l.provider_key=?2",
            params![m.account, m.key],
            |r| r.get(0),
        )
        .optional()
        .map_err(sql)?;
    let Some(id) = current else { return Ok(false) };
    let mut m = m.clone();
    crate::intents::hold_graph_changes(tx, &mut m)?;
    if tx
        .execute(
            "UPDATE occurrences SET state='present',mailbox_id=?2,f_seen=ifnull(?3,f_seen),
             f_flagged=ifnull(?4,f_flagged),f_draft=ifnull(?5,f_draft),last_seen_at=?6
        WHERE occurrence_id=?1 AND (state<>'present' OR mailbox_id<>?2 OR f_seen<>ifnull(?3,f_seen)
             OR f_flagged<>ifnull(?4,f_flagged) OR f_draft<>ifnull(?5,f_draft))",
            params![id, m.mailbox, m.read, m.starred, m.draft, now.as_millis()],
        )
        .map_err(sql)?
        != 0
    {
        refresh(tx, &BTreeSet::from([id]))?;
    }
    Ok(true)
}

pub fn insert_graph_message(
    tx: &Transaction,
    m: &GraphMessage,
    object: &PublishedObject,
    summary: &ImportSummary,
    now: Timestamp,
) -> Result<(), StoreError> {
    tx.execute(
        "DELETE FROM graph_unfetched WHERE account_id=?1 AND provider_key=?2",
        params![m.account, m.key],
    )
    .map_err(sql)?;
    if update_graph_message(tx, m, now)? {
        return release_reservation(tx, object, ReservationRelease::Tolerated);
    }
    let (Some(read), Some(starred), Some(draft)) = (m.read, m.starred, m.draft) else {
        return Err(StoreError::InvalidInput {
            message: "a new Microsoft 365 message needs its flags".to_owned(),
        });
    };
    let size = object.id().byte_length() as i64;
    let (acquisition, new) = store_acquisition(
        tx,
        &AcquisitionSource {
            account_id: &m.account,
            source_kind: "graph_fetch",
            source_ref: &m.key,
        },
        &object.id().sha256_hex(),
        size,
        None,
        now,
    )?;
    tx.execute(
        "INSERT INTO logical_messages(account_id,provider_key,acquisition_id,created_at)
        VALUES(?1,?2,?3,?4)",
        params![m.account, m.key, acquisition, now.as_millis()],
    )
    .map_err(sql)?;
    let logical = tx.last_insert_rowid();
    tx.execute(
        "INSERT INTO occurrences(account_id,mailbox_id,message_id,rfc822_size,
            f_seen,f_flagged,f_draft,state,first_seen_at,last_seen_at)
        VALUES(?1,?2,?3,?4,?5,?6,?7,'present',?8,?8)",
        params![
            m.account,
            m.mailbox,
            logical,
            size,
            read,
            starred,
            draft,
            now.as_millis()
        ],
    )
    .map_err(sql)?;
    let mut affected = BTreeSet::from([tx.last_insert_rowid()]);
    if save_summary(tx, acquisition, summary)? && !new {
        affected.extend(list_rows::sharing_acquisition(tx, acquisition)?);
    }
    refresh(tx, &affected)?;
    threads::note_new_messages(tx)?;
    seen::note_inputs(tx)?;
    release_reservation(tx, object, ReservationRelease::Required)
}

fn refresh(tx: &Transaction, affected: &BTreeSet<i64>) -> Result<(), StoreError> {
    let mut remaining = crate::imports::MAX_IMPORT_CHANGES_BYTES;
    if list_rows::refresh_priced(tx, affected, &mut |bytes| {
        remaining = remaining
            .checked_sub(bytes)
            .ok_or_else(|| StoreError::conflict("Microsoft 365 list update exceeds budget"))?;
        Ok(())
    })? {
        list_rows::advance_generation(tx)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests;
