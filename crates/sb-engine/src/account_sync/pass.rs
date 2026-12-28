//! One sync pass over a live session (spec/04 "Sync loop" steps 1–3,
//! 5–7 and "Epoch changes"): LIST reconciles the account's mailboxes
//! through its policy; then, for every selectable mailbox, EXAMINE
//! checks the epoch (an epoch change is resolved and the mailbox
//! resyncs), the flag sweep's complete UID list names the UIDs without
//! a current occurrence (new ones above the checkpoint, and ones
//! Bridge materialized late below it), and their headers arrive in
//! batches of at most 250 UIDs, each committed with its `uidnext`
//! checkpoint in one transaction. The sweep's flags reach the
//! occurrences the pass already knows (step 5), its inventory decides
//! what disappeared (step 6), and the identity re-check finds a UID
//! reused below `uidnext` (step 7).
//!
//! The transport's failures end the pass for the caller's reconnect
//! path. A command the server refuses for one mailbox (a tagged NO or
//! BAD on its EXAMINE, UID SEARCH or UID FETCH) ends the session too,
//! as sb-imap drops it, but names the mailbox: the caller skips it for
//! a while and reconnects at once, so one refused mailbox never
//! starves the rest. A store failure only skips what it concerns: the
//! next pass starts over from the committed checkpoints, so nothing is
//! lost or stored twice.

use std::collections::{HashMap, HashSet, VecDeque};
use std::num::NonZeroU32;
use std::sync::Arc;
use std::time::{Duration, Instant};

use sb_resources::sync::{
    EpochCheck, HeaderBatch, MAX_FLAG_SWEEP_ROWS, MAX_HEADER_BATCH, ObservedMailbox, SweptFlags,
    SyncTarget, SyncedFlags, SyncedHeader, apply_flag_sweep, apply_identity_check, check_epoch,
    commit_header_batch, header_columns, mailbox_cursor, open_epoch_change_event,
    reconcile_mailboxes, record_inventory, resolve_epoch_change, sync_targets,
};
use sb_resources::{
    Connection, FlagCoverage, HeaderBytes, HeaderFetchMode, HeaderRequest, HeaderRow, ImapError,
    MailboxStatus, StoreError, Timestamp, UidFlags, WritePriority,
};

use super::bodies::BodyQueue;
use super::idle::{Scope, is_inbox};
use super::{Carried, Queues, run_queues};
use crate::engine::Worker;
use crate::policy::{ListedMailbox, Policy};

/// spec/04 step 3's header fields.
const HEADER_FIELDS: [&str; 18] = [
    "DATE",
    "FROM",
    "REPLY-TO",
    "TO",
    "CC",
    "SUBJECT",
    "MESSAGE-ID",
    "IN-REPLY-TO",
    "REFERENCES",
    "LIST-ID",
    // Its charset reads unencoded text in the other fields.
    "CONTENT-TYPE",
    "DELIVERED-TO",
    "X-ORIGINAL-TO",
    // Whether a program sent the message by itself (spec/05 "Answers").
    "AUTO-SUBMITTED",
    "X-AUTOREPLY",
    "X-AUTORESPOND",
    "PRECEDENCE",
    "X-PM-INTERNAL-ID",
];

/// How long a mailbox the server refused is left out of passes.
pub(super) const REFUSAL_COOLDOWN: Duration = Duration::from_secs(15 * 60);

/// Why a pass ended early. Either way the session is gone.
#[derive(Debug)]
pub(super) enum PassError {
    /// The session failed; the caller's recovery reconnects.
    Session(ImapError),
    /// The server refused a command for this mailbox only.
    Refused { mailbox_id: i64 },
    /// An intent or a body run inside the pass ended the session.
    Queue(ImapError),
    /// The server failed STATUS: the session is gone, and nothing asks
    /// for it again.
    Look,
}

impl From<ImapError> for PassError {
    fn from(error: ImapError) -> Self {
        Self::Session(error)
    }
}

/// Mailboxes the server refused, each left out until its cooldown ends.
#[derive(Debug, Default)]
pub(super) struct Refusals {
    until: HashMap<i64, Instant>,
}

impl Refusals {
    /// Leave `mailbox_id` out of passes for `REFUSAL_COOLDOWN` from `now`.
    pub(super) fn refuse(&mut self, mailbox_id: i64, now: Instant) {
        self.until.insert(mailbox_id, now + REFUSAL_COOLDOWN);
    }

    /// Whether `mailbox_id` is still left out at `now`; forgets expired
    /// refusals.
    fn skips(&mut self, mailbox_id: i64, now: Instant) -> bool {
        self.until.retain(|_, until| now < *until);
        self.until.contains_key(&mailbox_id)
    }
}

/// What each mailbox looked like when a pass last read it, to tell from
/// its STATUS alone whether it changed since (spec/04 step 5).
#[derive(Debug, Default)]
pub(super) struct Looks {
    last: HashMap<i64, MailboxStatus>,
    /// Mailboxes to read with the next look whatever their STATUS: a
    /// message was gone from them, which a second inventory decides
    /// (spec/04 step 6), or their flags couldn't all be read.
    again: HashSet<i64>,
    /// The server failed STATUS once: the full passes find everything.
    unusable: bool,
}

impl Looks {
    /// A pass is reading the mailbox, which looks like `status`.
    fn read(&mut self, mailbox_id: i64, status: MailboxStatus) {
        self.last.insert(mailbox_id, status);
        self.again.remove(&mailbox_id);
    }

    fn read_again(&mut self, mailbox_id: i64) {
        self.again.insert(mailbox_id);
    }

    /// Whether `status` says more than the last pass over the mailbox
    /// knew. One that no pass has read yet waits for the full pass, which
    /// reads it first.
    fn changed(&self, mailbox_id: i64, status: MailboxStatus) -> bool {
        self.last.get(&mailbox_id).is_some_and(|last| {
            let next_differs = last.uid_next.is_some()
                && status.uid_next.is_some()
                && last.uid_next != status.uid_next;
            next_differs
                || last.uid_validity != status.uid_validity
                || last.messages != status.messages
                || last.unseen != status.unseen
        })
    }
}

/// Whether `target` needs a pass, by its STATUS. A mailbox the server
/// refuses it for waits for the full pass.
async fn looks_changed(
    connection: &mut Connection,
    target: &SyncTarget,
    looks: &mut Looks,
) -> Result<bool, PassError> {
    if looks.again.contains(&target.mailbox_id) {
        return Ok(true);
    }
    if looks.unusable {
        return Ok(false);
    }
    // The selected mailbox isn't asked for its STATUS (RFC 3501 section
    // 6.3.10); a pass over it costs little more.
    if connection
        .selection()
        .is_some_and(|selected| selected.name == target.remote_name)
    {
        return Ok(true);
    }
    match connection.status(&target.remote_name).await {
        Ok(status) => Ok(looks.changed(target.mailbox_id, status.observation)),
        Err(ImapError::Refused { .. }) => Ok(false),
        Err(ImapError::Command { .. }) => {
            looks.unusable = true;
            Err(PassError::Look)
        }
        Err(error) => Err(PassError::Session(error)),
    }
}

/// How often a mailbox's identity re-check runs (spec/04 step 7).
const IDENTITY_INTERVAL: Duration = Duration::from_secs(6 * 60 * 60);

/// When each mailbox's identity re-check last ran: every
/// [`IDENTITY_INTERVAL`], and on the first pass of every session, which
/// is the pass after a reconnect.
#[derive(Debug, Default)]
pub(super) struct IdentityChecks {
    last: HashMap<i64, Instant>,
}

impl IdentityChecks {
    /// A new session: every mailbox is due again.
    pub(super) fn reset(&mut self) {
        self.last.clear();
    }

    fn due(&self, mailbox_id: i64, now: Instant) -> bool {
        self.last
            .get(&mailbox_id)
            .is_none_or(|at| now.duration_since(*at) >= IDENTITY_INTERVAL)
    }

    fn mark(&mut self, mailbox_id: i64, now: Instant) {
        self.last.insert(mailbox_id, now);
    }
}

/// Run one pass over `scope`, leaving out the refused mailboxes.
/// A first sync takes minutes: the queues run between its mailboxes
/// and header batches when the engine wakes the worker, so a message the
/// user opens or files doesn't wait for the pass to end.
pub(super) async fn run(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    scope: Scope,
    carried: &mut Carried<'_>,
) -> Result<(), PassError> {
    let targets = match scope {
        Scope::All => discover(worker, account_id, policy, connection).await?,
        Scope::Changed | Scope::Inbox => {
            let id = account_id.to_owned();
            let targets = worker
                .blocking(move |resources| resources.read(|tx| sync_targets(tx, &id)))
                .await;
            let Ok(Ok(targets)) = targets else {
                return Ok(());
            };
            targets
                .into_iter()
                .filter(|target| scope == Scope::Changed || is_inbox(&target.remote_name))
                .collect()
        }
    };
    let mut epoch_changes: Vec<i64> = Vec::new();
    for target in targets {
        if carried.refusals.skips(target.mailbox_id, Instant::now()) {
            continue;
        }
        interrupted(worker, account_id, policy, connection, &mut carried.queues).await?;
        if scope == Scope::Changed
            && !is_inbox(&target.remote_name)
            && !looks_changed(connection, &target, &mut carried.looks).await?
        {
            continue;
        }
        sync_mailbox(
            worker,
            account_id,
            policy,
            connection,
            &target,
            &mut epoch_changes,
            carried,
        )
        .await
        .map_err(|error| match error {
            PassError::Session(ImapError::Command { .. }) => PassError::Refused {
                mailbox_id: target.mailbox_id,
            },
            error => error,
        })?;
    }
    // An epoch change on more than one mailbox at once is a rebuild of
    // the server's mailboxes: one event tells the user (spec/04 "Epoch
    // changes" step 5).
    if epoch_changes.len() > 1 {
        let id = account_id.to_owned();
        let now = worker.resources().now();
        let _ = worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                open_epoch_change_event(tx, &id, &epoch_changes, now)
            })
            .await;
    }
    Ok(())
}

/// Step 1: LIST, reconciled through the policy, then the mailboxes to
/// sync. Without the reconciled rows there is nothing safe to fetch
/// into; the next full pass lists again.
async fn discover(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
) -> Result<Vec<SyncTarget>, ImapError> {
    let listing = connection.list_mailboxes().await?.observation;
    let capabilities: Vec<String> = connection
        .capabilities()
        .iter()
        .map(ToString::to_string)
        .collect();
    let rows: Vec<ListedMailbox<'_>> = listing
        .iter()
        .map(|summary| ListedMailbox {
            name: &summary.name,
            delimiter: summary.delimiter,
            attributes: &summary.attributes,
        })
        .collect();
    let observed: Vec<ObservedMailbox> = listing
        .iter()
        .zip(policy.map_listing(&rows))
        .map(|(summary, mapping)| ObservedMailbox {
            remote_name: summary.name.clone(),
            delimiter: summary.delimiter,
            kind: mapping.kind,
            role: mapping.role,
            selectable: mapping.selectable,
            takes_archived: policy.takes_archived(&mapping, &capabilities),
        })
        .collect();
    let id = account_id.to_owned();
    let targets = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            reconcile_mailboxes(tx, &id, &observed)?;
            sync_targets(tx, &id)
        })
        .await;
    // Without the reconciled mailboxes there is nothing safe to fetch
    // into. A store that failed the write ends the pass, not the
    // session: the next pass lists again.
    Ok(targets.unwrap_or_default())
}

/// Run the queues if the engine woke the worker, and answer whether it
/// did: they may leave another mailbox selected.
async fn interrupted(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    queues: &mut Queues,
) -> Result<bool, PassError> {
    if !queues.take_wake() {
        return Ok(false);
    }
    queues.bodies = BodyQueue::default();
    run_queues(worker, account_id, policy, connection, queues)
        .await
        .map_err(PassError::Queue)?;
    Ok(true)
}

/// Steps 2, 3 and 5 to 7 for one mailbox.
async fn sync_mailbox(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    target: &SyncTarget,
    epoch_changes: &mut Vec<i64>,
    carried: &mut Carried<'_>,
) -> Result<(), PassError> {
    let selection = connection.examine(&target.remote_name).await?.observation;
    let uidvalidity = selection.uid_validity.get();
    let mailbox_id = target.mailbox_id;
    // Step 2: an epoch change is resolved here and the mailbox resyncs
    // from UID 1 (spec/04 "Epoch changes"); a store failure leaves the
    // mailbox as it was and the next pass plans it afresh.
    let id = account_id.to_owned();
    let now = worker.resources().now();
    let epoch = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            match check_epoch(tx, &id, mailbox_id, uidvalidity)? {
                EpochCheck::Changed => {
                    resolve_epoch_change(tx, &id, mailbox_id, uidvalidity, now)?;
                    Ok(true)
                }
                EpochCheck::Adopted | EpochCheck::Unchanged => Ok(false),
            }
        })
        .await;
    match epoch {
        Ok(true) => epoch_changes.push(mailbox_id),
        Ok(false) => {}
        Err(_) => return Ok(()),
    }

    let sweep = connection.flag_sweep().await?.observation;
    let inventory = sweep.inventory;
    let unseen = sweep.rows.iter().filter(|row| {
        !row.flags
            .iter()
            .any(|flag| flag.eq_ignore_ascii_case("\\Seen"))
    });
    let status = MailboxStatus {
        uid_validity: selection.uid_validity,
        uid_next: selection.uid_next,
        messages: selection.exists,
        unseen: u32::try_from(unseen.count()).unwrap_or(u32::MAX),
    };
    carried.looks.read(mailbox_id, status);
    if sweep.coverage == FlagCoverage::Incomplete {
        // The count of unread messages is a guess that the server's could
        // match by chance.
        carried.looks.read_again(mailbox_id);
    }
    // Step 5: the flags of the occurrences this pass already knows.
    // A store failure only skips the sweep: the next pass reads them
    // again, and the rows fetched below carry their own flags.
    apply_sweep(
        worker,
        account_id,
        target.mailbox_id,
        uidvalidity,
        &sweep.rows,
    )
    .await;
    // Step 6: only a complete sweep is evidence that a message is
    // gone; an incomplete one decides nothing (spec/04 "The breaker").
    // A store failure only skips the inventory: the next pass reads
    // the UID list again.
    if sweep.coverage == FlagCoverage::Complete {
        let uids: Vec<u32> = inventory.uids.iter().map(|uid| uid.get()).collect();
        let id = account_id.to_owned();
        let mailbox_id = target.mailbox_id;
        let now = worker.resources().now();
        let recorded = worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                record_inventory(tx, &id, mailbox_id, uidvalidity, &uids, now)
            })
            .await;
        if recorded.is_ok_and(|stats| stats.withheld > 0) {
            carried.looks.read_again(mailbox_id);
        }
    }
    // Step 7: the identity re-check, on the policy's own schedule. A
    // reused UID is superseded there and refetched below, as a UID the
    // cursor no longer knows.
    if policy.identity_header().is_some() && carried.identity.due(mailbox_id, Instant::now()) {
        identity_check(
            worker,
            account_id,
            policy,
            connection,
            mailbox_id,
            uidvalidity,
            &inventory.uids,
        )
        .await?;
        carried.identity.mark(mailbox_id, Instant::now());
    }

    // Step 3's plan: read after the steps that change what is current.
    let id = account_id.to_owned();
    let cursor = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            mailbox_cursor(tx, &id, mailbox_id, uidvalidity)
        })
        .await;
    let cursor = match cursor {
        Ok(cursor) => cursor,
        // The store failed: the mailbox keeps its stored checkpoint and
        // the next pass plans it afresh. The session stays healthy.
        Err(_) => return Ok(()),
    };
    let known: HashSet<u32> = cursor.current_uids.into_iter().collect();
    // A UID of u32::MAX has no checkpoint above it to commit with; it
    // stays unfetched and the mailbox `backfilling`.
    let mut complete = true;
    let wanted: Vec<NonZeroU32> = inventory
        .uids
        .into_iter()
        .filter(|uid| !known.contains(&uid.get()))
        .filter(|uid| {
            let storable = uid.get() < u32::MAX;
            complete &= storable;
            storable
        })
        .collect();

    let mut checkpoint = Checkpoint {
        account_id,
        mailbox_id,
        uidvalidity,
        stored: cursor.uidnext,
        server_next: selection.uid_next.map(NonZeroU32::get),
    };
    if wanted.is_empty() {
        // Only the checkpoint moves: to the server's UIDNEXT, and the
        // mailbox becomes `synced` when nothing was left out.
        if Some(checkpoint.target(None, true)) != checkpoint.stored || cursor.synced != complete {
            // Refused or failed, the stored checkpoint stays and the
            // next pass moves it: nothing was fetched that could be
            // lost.
            let _ = checkpoint
                .commit(worker, None, true, complete, Arc::default())
                .await;
        }
        return Ok(());
    }

    // Newest first (spec/04 step 3): the first batch already moves the
    // checkpoint past every UID, and a pass that ends early leaves gaps
    // below it, which the next one plans from the UID list again.
    let chunks = wanted.rchunks(MAX_HEADER_BATCH).count();
    for (index, chunk) in wanted.rchunks(MAX_HEADER_BATCH).enumerate() {
        if index > 0
            && interrupted(worker, account_id, policy, connection, &mut carried.queues).await?
        {
            let again = connection.examine(&target.remote_name).await?.observation;
            if again.uid_validity.get() != uidvalidity {
                // The next pass resolves the epoch change.
                return Ok(());
            }
        }
        let request = HeaderRequest::new(
            chunk.to_vec(),
            HEADER_FIELDS
                .iter()
                .map(|&field| field.to_owned())
                .collect(),
            HeaderFetchMode::Full,
        )
        .expect("a sync batch is a valid header request");
        let fetched = connection.fetch_headers(&request).await?.observation;
        let headers: Vec<SyncedHeader> = fetched
            .rows
            .iter()
            .filter_map(|row| synced_header(policy, row))
            .collect();
        complete &= headers.len() == chunk.len();
        let last_chunk = index + 1 == chunks;
        let highest = chunk.last().map(|uid| uid.get());
        let committed = commit_chunk(
            worker,
            &mut checkpoint,
            headers,
            highest,
            last_chunk,
            &mut complete,
        )
        .await;
        if !committed {
            // The store refused (the mailbox left syncing, or its
            // checkpoint moved): the next pass plans afresh.
            return Ok(());
        }
    }
    Ok(())
}

/// Step 7 for one mailbox: read each UID's provider id and compare it
/// with the occurrence stored at that locator. A mismatch supersedes
/// the occurrence and quarantines its intents; the pass's next fetch
/// brings the new message in. Reading uses `BODY.PEEK`, so it never
/// sets `\Seen`.
async fn identity_check(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    mailbox_id: i64,
    uidvalidity: u32,
    uids: &[NonZeroU32],
) -> Result<(), ImapError> {
    let Some(field) = policy.identity_header() else {
        return Ok(());
    };
    for chunk in uids.chunks(HeaderRequest::MAX_UIDS) {
        let request = HeaderRequest::new(
            chunk.to_vec(),
            vec![field.to_owned()],
            HeaderFetchMode::Full,
        )
        .expect("an identity request is a valid header request");
        let fetched = connection.fetch_headers(&request).await?.observation;
        let rows: Vec<(u32, Option<String>)> = fetched
            .rows
            .iter()
            .filter_map(|row| {
                let HeaderBytes::Full(raw_fields) = &row.headers else {
                    return None;
                };
                Some((row.uid.get(), policy.grouping_key(raw_fields)))
            })
            .collect();
        let id = account_id.to_owned();
        let now = worker.resources().now();
        let _ = worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                apply_identity_check(tx, &id, mailbox_id, uidvalidity, &rows, now)
            })
            .await;
    }
    Ok(())
}

/// Step 5 for one mailbox: apply the sweep's flag rows in batches of
/// at most [`MAX_FLAG_SWEEP_ROWS`]. Nothing here decides that a
/// message is gone; that is the inventory's (step 6).
async fn apply_sweep(
    worker: &Worker,
    account_id: &str,
    mailbox_id: i64,
    uidvalidity: u32,
    rows: &[UidFlags],
) {
    for chunk in rows.chunks(MAX_FLAG_SWEEP_ROWS) {
        let swept: Vec<SweptFlags> = chunk
            .iter()
            .map(|row| SweptFlags {
                uid: row.uid.get(),
                flags: synced_flags(&row.flags),
            })
            .collect();
        let id = account_id.to_owned();
        let now = worker.resources().now();
        let written = worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                apply_flag_sweep(tx, &id, mailbox_id, uidvalidity, &swept, now)
            })
            .await;
        if written.is_err() {
            return;
        }
    }
}

/// Commit one fetched chunk. A part the store refuses as invalid (in
/// practice: over the write budget, as long `References` lists in a
/// mailing-list folder can make 250 headers) is halved and retried in
/// UID order; one header too large on its own stays unfetched and the
/// mailbox `backfilling`, so a pass never stalls on it. Answers
/// whether the chunk's checkpoint committed.
async fn commit_chunk(
    worker: &Worker,
    checkpoint: &mut Checkpoint<'_>,
    headers: Vec<SyncedHeader>,
    highest: Option<u32>,
    last_chunk: bool,
    complete: &mut bool,
) -> bool {
    let mut pending: VecDeque<Vec<SyncedHeader>> = VecDeque::from([headers]);
    while let Some(part) = pending.pop_front() {
        let final_part = pending.is_empty();
        // A part's checkpoint covers its own UIDs; the chunk's last part
        // covers the whole chunk, the pass's last one the server's
        // UIDNEXT.
        let above = if final_part {
            highest
        } else {
            part.last().map(|header| header.uid)
        };
        let caught_up = last_chunk && final_part;
        let part = Arc::new(part);
        let committed = checkpoint
            .commit(
                worker,
                above,
                caught_up,
                caught_up && *complete,
                Arc::clone(&part),
            )
            .await;
        match committed {
            Ok(()) => {}
            Err(StoreError::InvalidInput { .. }) if part.len() > 1 => {
                let (front, back) = part.split_at(part.len() / 2);
                pending.push_front(back.to_vec());
                pending.push_front(front.to_vec());
            }
            Err(StoreError::InvalidInput { .. }) if part.len() == 1 => {
                *complete = false;
                if final_part {
                    // The checkpoint still moves past it.
                    pending.push_back(Vec::new());
                }
            }
            Err(_) => return false,
        }
    }
    true
}

/// The mailbox's checkpoint as the pass advances it.
struct Checkpoint<'a> {
    account_id: &'a str,
    mailbox_id: i64,
    uidvalidity: u32,
    /// The stored `uidnext` the next batch expects.
    stored: Option<u32>,
    /// EXAMINE's UIDNEXT, when the server reported one.
    server_next: Option<u32>,
}

impl Checkpoint<'_> {
    /// The checkpoint a batch commits: above its highest UID, never
    /// below the stored one, and at the server's UIDNEXT once the pass
    /// reached it.
    fn target(&self, highest: Option<u32>, reached_server: bool) -> u32 {
        let mut next = self.stored.unwrap_or(1);
        if let Some(highest) = highest {
            next = next.max(highest.saturating_add(1));
        }
        if reached_server && let Some(server) = self.server_next {
            next = next.max(server);
        }
        next
    }

    /// Commit one batch and advance past it.
    async fn commit(
        &mut self,
        worker: &Worker,
        highest: Option<u32>,
        reached_server: bool,
        caught_up: bool,
        headers: Arc<Vec<SyncedHeader>>,
    ) -> Result<(), StoreError> {
        let next_uidnext = self.target(highest, reached_server);
        let account_id = self.account_id.to_owned();
        let (mailbox_id, uidvalidity, expected_uidnext) =
            (self.mailbox_id, self.uidvalidity, self.stored);
        let now = worker.resources().now();
        worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                commit_header_batch(
                    tx,
                    &HeaderBatch {
                        account_id: &account_id,
                        mailbox_id,
                        uidvalidity,
                        expected_uidnext,
                        next_uidnext,
                        caught_up,
                        headers: &headers,
                    },
                    now,
                )
            })
            .await?;
        self.stored = Some(next_uidnext);
        Ok(())
    }
}

/// One fetched row as the store keeps it, or `None` for a row whose
/// header section the server withheld (it is fetched again later).
fn synced_header(policy: Policy, row: &HeaderRow) -> Option<SyncedHeader> {
    let HeaderBytes::Full(raw_fields) = &row.headers else {
        return None;
    };
    Some(SyncedHeader {
        uid: row.uid.get(),
        flags: synced_flags(&row.flags),
        internal_date: Some(Timestamp::from_millis(row.internal_date_ms)),
        rfc822_size: Some(u64::from(row.rfc822_size)),
        provider_key: policy.grouping_key(raw_fields),
        columns: header_columns(raw_fields),
        raw_fields: raw_fields.clone(),
    })
}

/// IMAP's system flags onto the occurrence columns; every other flag
/// is a keyword. `\Recent` is session state, not the message's.
fn synced_flags(flags: &[String]) -> SyncedFlags {
    let mut synced = SyncedFlags::default();
    for flag in flags {
        let column = match flag.to_ascii_lowercase().as_str() {
            "\\seen" => &mut synced.seen,
            "\\flagged" => &mut synced.flagged,
            "\\answered" => &mut synced.answered,
            "\\draft" => &mut synced.draft,
            "\\deleted" => &mut synced.deleted,
            "\\recent" => continue,
            _ => {
                synced.keywords.push(flag.clone());
                continue;
            }
        };
        *column = true;
    }
    synced
}

#[cfg(test)]
mod tests;
