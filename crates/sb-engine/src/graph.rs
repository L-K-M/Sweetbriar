//! Exchange Online accounts (spec/04-sync-graph).
mod filing;
mod send;
use std::sync::Arc;
use std::time::Duration;

use sb_resources::graph::{
    self, Client, Error, Grant, GraphAccount, GraphMessage, OmittedScope, UnfetchedReason,
};
use sb_resources::{Secret, StoreError, WritePriority, receipt_account_id, replay, run_once};
use tokio::sync::watch;

use crate::account_health::{LiveCondition, LiveStatus};
use crate::account_sync::AccountJobs;
use crate::engine::{Spawn, Worker, validate_idempotency_key};
use crate::threads::{ThreadRebuilds, schedule_threads};
use crate::{Engine, EngineError};

const COMMAND: &str = "connect_graph";
const POLL: u64 = 300;
/// The first wait after the account store cannot be read; it doubles
/// up to the normal poll interval.
const ACCOUNT_READ_RETRY: Duration = Duration::from_secs(1);
/// How many refused messages one sync asks for again.
const MAX_RETRIES_PER_SYNC: usize = 50;
/// The most characters of a folder's name that are kept.
const MAX_FOLDER_NAME: usize = 255;
const UNNAMED_FOLDER: &str = "Unnamed folder";
const KEYCHAIN: &str = "Unlock the Keychain and sign in to Microsoft 365 again.";
pub(crate) const SIGN_IN: &str = "Sign in again using Add Microsoft 365 Account. Your administrator may need to approve mail access.";
pub(crate) const ADMINISTRATOR: &str =
    "Ask your administrator to allow this app to use your mail. Then sign in again.";

fn credential(id: &str) -> String {
    format!("account/{id}/graph-refresh")
}

fn setup_error(error: Error) -> EngineError {
    EngineError::unavailable(match error {
        Error::Network | Error::NotSent => {
            "Microsoft 365 is unreachable. Check your connection and try again."
        }
        Error::Throttle(_) | Error::ThrottleAfterSend(_) => {
            "Microsoft 365 is busy. Wait a few minutes and sign in again."
        }
        Error::Missing => "Microsoft could not find an Exchange Online mailbox for this account.",
        Error::Administrator => ADMINISTRATOR,
        _ => SIGN_IN,
    })
}

/// Why the account waits for the user, when the failure is theirs to
/// resolve.
fn attention(failure: &Failure) -> Option<&'static str> {
    match failure {
        Failure::Keychain => Some(KEYCHAIN),
        Failure::Remote(Error::Administrator) => Some(ADMINISTRATOR),
        Failure::Remote(Error::Access | Error::Unauthorized) => Some(SIGN_IN),
        _ => None,
    }
}

impl Engine {
    /// Redeem a one-time code from the system authentication session.
    /// Without a tenant the code came from the address that any
    /// organization shares, and the account's own tenant is read.
    pub async fn connect_graph(
        &self,
        key: &str,
        tenant: Option<String>,
        client: String,
        code: Vec<u8>,
        verifier: Vec<u8>,
    ) -> Result<String, EngineError> {
        let grant = Grant::Code {
            code: Secret::new(code),
            verifier: Secret::new(verifier),
        };
        validate_idempotency_key(key)?;
        let key = key.to_owned();
        let jobs = self.account_jobs().clone();
        let threads = self.imports().threads().clone();
        self.command(move |worker| async move {
            let _sign_in = jobs.graph_sign_in.lock().await;
            let check = key.clone();
            if let Some(saved) = worker
                .blocking(move |r| r.read(|tx| replay(tx, &check, COMMAND)))
                .await??
            {
                return Ok(receipt_account_id(&saved)?);
            }
            let (mut api, refresh) = Client::sign_in(
                tenant.as_deref(),
                &client,
                grant,
                OmittedScope::Requested,
            )
            .await
            .map_err(setup_error)?;
            if !api.can_file() || !api.can_send() {
                return Err(EngineError::unavailable(
                    "Ask your administrator to allow Mail.ReadWrite and Mail.Send, then sign in again.",
                ));
            }
            let profile = api.profile().await.map_err(setup_error)?;
            api.inbox().await.map_err(setup_error)?;
            let tenant = match tenant {
                Some(tenant) => tenant,
                None => api.organization().await.map_err(setup_error)?,
            };
            let email=profile.mail.filter(|s|sb_resources::AddressOperand::parse(s).is_ok()).ok_or_else(||EngineError::unavailable("Microsoft 365 did not return a primary email address. Check your Exchange Online mailbox."))?;
            let display=profile.display_name.filter(|v|valid(v) && v.len()<=256).unwrap_or_else(||email.clone());
            let name = profile.user_principal_name;
            let object = profile.id;
            if !valid(&object) || !valid(&name) || name.len() > 128 {
                return Err(EngineError::invalid_input(
                    "account",
                    "Microsoft returned an invalid account profile.",
                ));
            }

            // No refresh can overwrite the new grant after this point.
            let _lifecycle = jobs.lifecycle().await;
            let (tenant_key, object_key) = (tenant.clone(), object.clone());
            let previous = worker
                .blocking(move |r| r.read(|tx| graph::graph_id(tx, &tenant_key, &object_key)))
                .await??;
            let id = previous
                .clone()
                .unwrap_or_else(|| worker.resources().new_uuid_string());
            let registration = GraphAccount {
                account_id: id.clone(),
                tenant,
                client,
                object_id: object,
            };
            jobs.stop_account(&id).await;
            let result = register(
                &worker,
                key,
                registration,
                name,
                Sender{email,display},
                refresh,
                previous.is_none(),
            )
            .await;
            jobs.unpause(&id);
            // On failure an existing active account still needs its worker.
            // The worker re-reads state before touching credentials.
            if result.is_ok() || previous.is_some() {
                start(&worker, &jobs, &threads, id.clone());
            }
            worker.statuses().rows_changed();
            result.map(|()| id)
        })
        .await
    }
}

struct Sender {
    email: String,
    display: String,
}

async fn register(
    worker: &Worker,
    key: String,
    account: GraphAccount,
    name: String,
    sender: Sender,
    refresh: Secret,
    new: bool,
) -> Result<(), EngineError> {
    let locator = credential(&account.account_id);
    let item = locator.clone();
    let previous = worker
        .blocking(move |r| {
            let store = r.graph_secrets();
            let previous = if new {
                None
            } else {
                match store.get(&item) {
                    Ok(secret) => Some(secret),
                    Err(sb_resources::SecretError::NotFound) => None,
                    Err(error) => return Err(error),
                }
            };
            store.set(&item, &refresh)?;
            Ok(previous)
        })
        .await?
        .map_err(|_| EngineError::unavailable(KEYCHAIN))?;
    let now = worker.resources().now();
    let identity = worker.resources().new_uuid_string();
    let write = worker
        .resources()
        .write(WritePriority::User, move |tx| {
            run_once(tx, &key, COMMAND, now, |tx| {
                graph::connect_graph(tx, &account, &name, now)?;
                graph::set_sender(
                    tx,
                    &account.account_id,
                    &identity,
                    &sender.email,
                    &sender.display,
                )?;
                Ok(serde_json::json!({"account_id":account.account_id}).to_string())
            })
        })
        .await;
    if write.is_err() {
        worker
            .blocking(move |r| match previous {
                Some(token) => r.graph_secrets().set(&locator, &token),
                None => r.graph_secrets().delete(&locator),
            })
            .await?
            .map_err(|_| EngineError::unavailable(KEYCHAIN))?;
    }
    write.map(|_| ()).map_err(Into::into)
}

pub(crate) fn start(
    spawner: &impl Spawn,
    jobs: &Arc<AccountJobs>,
    threads: &Arc<ThreadRebuilds>,
    id: String,
) {
    let Some(stop) = jobs.claim(&id) else { return };
    let owner = jobs.clone();
    let threads = threads.clone();
    let account = id.clone();
    let mut poll = jobs.poll_signal();
    if spawner
        .spawn_worker(move |worker| async move {
            run(&worker, &account, &threads, stop, &mut poll).await;
            worker.statuses().clear(&account);
            owner.release(&account);
        })
        .is_err()
    {
        jobs.release(&id);
    }
}

#[derive(Debug)]
enum Failure {
    Remote(Error),
    Local,
    Keychain,
}

impl From<Error> for Failure {
    fn from(error: Error) -> Self {
        Self::Remote(error)
    }
}
impl From<StoreError> for Failure {
    fn from(_: StoreError) -> Self {
        Self::Local
    }
}
impl From<EngineError> for Failure {
    fn from(_: EngineError) -> Self {
        Self::Local
    }
}

async fn run(
    worker: &Worker,
    id: &str,
    threads: &Arc<ThreadRebuilds>,
    stop: watch::Receiver<bool>,
    poll: &mut watch::Receiver<()>,
) {
    run_with(worker, id, threads, stop, poll, |resources| {
        resources.read(graph::graph_accounts)
    })
    .await;
}

async fn run_with<F>(
    worker: &Worker,
    id: &str,
    threads: &Arc<ThreadRebuilds>,
    mut stop: watch::Receiver<bool>,
    poll: &mut watch::Receiver<()>,
    read_accounts: F,
) where
    F: Fn(&sb_resources::Resources) -> Result<Vec<GraphAccount>, StoreError>
        + Clone
        + Send
        + Sync
        + 'static,
{
    let mut last_sync_ms = None;
    let mut api = None;
    let mut read_backoff = ACCOUNT_READ_RETRY;
    while !*stop.borrow() {
        let read = read_accounts.clone();
        let accounts = worker.blocking(move |r| read(r)).await;
        if *stop.borrow() {
            return;
        }
        let active = match accounts {
            Ok(Ok(active)) => {
                read_backoff = ACCOUNT_READ_RETRY;
                active
            }
            Ok(Err(_)) | Err(_) => {
                let wait = read_backoff;
                let seconds = wait.as_secs();
                read_backoff = (read_backoff * 2).min(Duration::from_secs(POLL));
                let now = worker.resources().now().as_millis();
                worker.statuses().set(
                    id,
                    LiveStatus {
                        last_sync_ms,
                        condition: LiveCondition::NotAnswering {
                            next_retry_ms: now + seconds as i64 * 1000,
                        },
                    },
                );
                tokio::select! {
                    _ = stop.changed() => return,
                    _ = poll.changed() => {},
                    _ = tokio::time::sleep(wait) => {},
                }
                continue;
            }
        };
        let Some(account) = active.into_iter().find(|a| a.account_id == id) else {
            return;
        };
        let cached = api.is_some();
        let began = std::time::Instant::now();
        let result = sync(worker, &account, &mut api, threads, &mut stop).await;
        // A cancelled profile lookup can leave a claim. Let the user
        // cancel it again without waiting for the next successful sign-in.
        if result.is_err() {
            let _ = send::recover(worker, id).await;
        }
        if *stop.borrow() {
            return;
        }
        crate::events::log_slow(worker, "slow_graph_sync", id, began.elapsed());
        let now = worker.resources().now().as_millis();
        let (seconds, condition) = match result {
            Ok(()) => {
                last_sync_ms = Some(now);
                let can_send = api.as_ref().is_some_and(|api| api.can_send());
                (
                    send::delay(worker, id, can_send).await,
                    LiveCondition::Synced,
                )
            }
            Err(Failure::Remote(Error::Unauthorized)) if cached => {
                api = None;
                continue;
            }
            Err(ref failure) if let Some(reason) = attention(failure) => {
                let account = id.to_owned();
                if worker
                    .resources()
                    .write(WritePriority::Sync, move |tx| {
                        graph::graph_attention(tx, &account, reason)
                    })
                    .await
                    .is_ok()
                {
                    worker.statuses().rows_changed();
                    return;
                }
                (
                    POLL,
                    LiveCondition::NotAnswering {
                        next_retry_ms: now + 300_000,
                    },
                )
            }
            Err(Failure::Remote(Error::Throttle(seconds) | Error::ThrottleAfterSend(seconds))) => {
                let seconds = seconds.min(86400);
                (
                    seconds,
                    LiveCondition::RateLimited {
                        until_ms: now + seconds as i64 * 1000,
                    },
                )
            }
            Err(Failure::Remote(Error::Network | Error::NotSent)) => (
                60,
                LiveCondition::Offline {
                    next_retry_ms: now + 60_000,
                },
            ),
            Err(_) => (
                POLL,
                LiveCondition::NotAnswering {
                    next_retry_ms: now + 300_000,
                },
            ),
        };
        let throttled = matches!(condition, LiveCondition::RateLimited { .. });
        worker.statuses().set(
            id,
            LiveStatus {
                last_sync_ms,
                condition,
            },
        );
        tokio::select! {
            _=stop.changed()=>return,
            _=poll.changed(), if !throttled=>{},
            _=tokio::time::sleep(Duration::from_secs(seconds))=>{},
        }
    }
}

async fn restore(
    worker: &Worker,
    account: &GraphAccount,
    stop: &mut watch::Receiver<bool>,
) -> Result<Client, Failure> {
    let item = credential(&account.account_id);
    let reference = item.clone();
    let refresh = worker
        .blocking(move |r| r.graph_secrets().get(&reference))
        .await?
        .map_err(|_| Failure::Keychain)?;
    let local_id = account.account_id.clone();
    let (needs_write, needs_send) = worker
        .blocking(move |r| {
            r.read(|tx| {
                Ok((
                    graph::filing_grant(tx, &local_id)?,
                    graph::has_sender(tx, &local_id)?,
                ))
            })
        })
        .await??;
    // A refresh does not revoke the previous Microsoft token. On a
    // cancelled or unverified response retain it for the next attempt.
    let (mut api, rotated) = request(
        stop,
        Client::sign_in(
            Some(&account.tenant),
            &account.client,
            Grant::Refresh(refresh),
            stored_scope(needs_write, needs_send),
        ),
    )
    .await?;
    if (needs_write == Some(true) && !api.can_file())
        || (needs_send && !api.can_send())
        || request(stop, api.profile()).await?.id != account.object_id
    {
        return Err(Error::Access.into());
    }
    worker
        .blocking(move |r| r.graph_secrets().set(&item, &rotated))
        .await?
        .map_err(|_| Failure::Keychain)?;
    Ok(api)
}

/// What a folder is called here. Its name is only shown, so one that
/// can't be shown as it is must not cost the folder's mail.
fn folder_name(raw: Option<String>) -> String {
    let shown: String = raw
        .unwrap_or_default()
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect::<String>()
        .trim()
        .chars()
        .take(MAX_FOLDER_NAME)
        .collect();
    if shown.is_empty() {
        UNNAMED_FOLDER.to_owned()
    } else {
        shown
    }
}

/// The capabilities an omitted refresh scope preserves. A legacy row
/// without a recorded filing grant keeps writes refused.
fn stored_scope(needs_write: Option<bool>, needs_send: bool) -> OmittedScope {
    OmittedScope::Stored {
        can_file: needs_write.unwrap_or(false),
        can_send: needs_send,
    }
}

fn valid(id: &str) -> bool {
    !id.trim().is_empty()
        && id.len() <= 1024
        && !id.contains(char::is_control)
        && !matches!(id, "." | "..")
}

// Cancel a read immediately on pause. A Keychain rotation or a writer
// transaction must instead finish before releasing the account worker.
async fn request<T>(
    stop: &mut watch::Receiver<bool>,
    call: impl Future<Output = Result<T, Error>>,
) -> Result<T, Error> {
    if *stop.borrow() {
        return Err(Error::Network);
    }
    tokio::select! {
        biased;
        _ = stop.changed() => Err(Error::Network),
        result = call => result,
    }
}

async fn sync(
    worker: &Worker,
    account: &GraphAccount,
    session: &mut Option<Client>,
    threads: &Arc<ThreadRebuilds>,
    stop: &mut watch::Receiver<bool>,
) -> Result<(), Failure> {
    let polled = worker.resources().now();
    send::recover(worker, &account.account_id).await?;
    if session.is_none() {
        *session = Some(restore(worker, account, stop).await?);
    }
    let api = session.as_mut().expect("restored above");
    let id = &account.account_id;
    send::drain(worker, account, api, stop, None).await?;
    if api.can_file() {
        filing::drain(worker, id, api, stop).await?;
        filing::roles(worker, id, api, stop).await?;
    }
    let inbox = request(stop, api.inbox()).await?;
    let inbox_key = inbox.id.clone();
    folder(worker, account, api, threads, stop, inbox, true).await?;
    let mut cursor = None;
    // A fresh folder inventory also discovers additions and renames.
    for _ in 0..1000 {
        if *stop.borrow() {
            return Err(Failure::Local);
        }
        let page = request(stop, api.folders(cursor.as_deref())).await?;
        let (next, done) = page.checkpoint()?;
        cursor = Some(next.to_owned());
        for entry in page.value {
            if entry.removed.is_some() {
                let account = id.clone();
                let key = entry.id.clone();
                worker
                    .resources()
                    .write(WritePriority::Sync, move |tx| {
                        graph::retire_graph_mailbox(tx, &account, &key)
                    })
                    .await?;
                continue;
            }
            if entry.id == inbox_key || entry.is_hidden() {
                continue;
            }
            if entry.is_search() {
                let account = id.clone();
                worker
                    .resources()
                    .write(WritePriority::Sync, move |tx| {
                        graph::leave_search_folder(tx, &account, &entry.id)
                    })
                    .await?;
                continue;
            }
            match folder(worker, account, api, threads, stop, entry, false).await {
                // Its listing makes no sense. The others still can.
                Err(Failure::Remote(Error::Invalid)) => {}
                result => result?,
            }
        }
        if done {
            retry_unfetched(worker, id, api, threads, stop).await?;
            return send::drain(worker, account, api, stop, Some(polled)).await;
        }
    }
    Err(Error::Invalid.into())
}

/// Ask again for the refused messages whose wait is over.
async fn retry_unfetched(
    worker: &Worker,
    id: &str,
    api: &mut Client,
    threads: &Arc<ThreadRebuilds>,
    stop: &mut watch::Receiver<bool>,
) -> Result<(), Failure> {
    let account = id.to_owned();
    let now = worker.resources().now();
    let due = worker
        .blocking(move |r| {
            r.read(|tx| graph::due_unfetched(tx, &account, now, MAX_RETRIES_PER_SYNC))
        })
        .await??;
    let mut acquired = false;
    let mut retried = Ok(());
    for message in due {
        let (account, mailbox, key) = (
            message.account.clone(),
            message.mailbox,
            message.key.clone(),
        );
        match fetch(worker, api, stop, message).await {
            Ok(Fetched::Acquired) => acquired = true,
            Ok(Fetched::Unfetched) => {}
            Ok(Fetched::Current | Fetched::Gone) => {
                worker
                    .resources()
                    .write(WritePriority::Sync, move |tx| {
                        graph::forget_unfetched(tx, &account, mailbox, &[key])
                    })
                    .await?;
            }
            Err(failure) => {
                retried = Err(failure);
                break;
            }
        }
    }
    if acquired {
        announce(worker, threads);
    }
    retried
}

/// New mail is in the archive: index it, file its senders and thread it.
fn announce(worker: &Worker, threads: &Arc<ThreadRebuilds>) {
    worker.indexer().wake();
    worker.received().wake();
    schedule_threads(worker, threads);
}

/// What became of one listed message.
enum Fetched {
    /// Its original was fetched and stored.
    Acquired,
    /// The archive already holds it; its folder and flags were updated.
    Current,
    /// It left the mailbox after it was listed.
    Gone,
    /// Microsoft 365 did not deliver it; it is recorded as unfetched.
    Unfetched,
}

/// Bring one listed message into the archive. A refusal of this message
/// alone, an answer that can't be used, or one over the download limit,
/// is recorded so that the rest of the account goes on; every other failure ends the sync.
async fn fetch(
    worker: &Worker,
    api: &mut Client,
    stop: &mut watch::Receiver<bool>,
    mut message: GraphMessage,
) -> Result<Fetched, Failure> {
    let update = message.clone();
    let now = worker.resources().now();
    if worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            graph::update_graph_message(tx, &update, now)
        })
        .await?
    {
        return Ok(Fetched::Current);
    }
    let listed = match (message.read, message.starred, message.draft) {
        (Some(_), Some(_), Some(_)) => Ok(()),
        // A change names only what changed; a new row needs all three.
        _ => request(stop, api.message(&message.key)).await.map(|full| {
            message.read = full.is_read;
            message.starred = full.flag.map(|flag| flag.status == FLAGGED);
            message.draft = full.is_draft;
        }),
    };
    let delivered = match listed {
        Ok(()) => request(stop, api.mime(&message.key)).await,
        Err(error) => Err(error),
    };
    let reason = match delivered {
        Ok(mime) => {
            worker
                .blocking(move |r| graph::acquire(r, message, &mime))
                .await??;
            return Ok(Fetched::Acquired);
        }
        Err(Error::Missing) => return Ok(Fetched::Gone),
        // Asked again later, as one unusable answer may be the last.
        Err(Error::Access | Error::Invalid) => UnfetchedReason::Refused,
        Err(Error::TooLarge) => UnfetchedReason::TooLarge,
        Err(error) => return Err(error.into()),
    };
    let now = worker.resources().now();
    worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            graph::note_unfetched(tx, &message, reason, now)
        })
        .await?;
    worker.statuses().rows_changed();
    Ok(Fetched::Unfetched)
}

async fn folder(
    worker: &Worker,
    owner: &GraphAccount,
    api: &mut Client,
    threads: &Arc<ThreadRebuilds>,
    stop: &mut watch::Receiver<bool>,
    entry: graph::Folder,
    inbox: bool,
) -> Result<(), Failure> {
    let id = owner.account_id.as_str();
    let name = folder_name(entry.display_name);
    if !valid(&entry.id) {
        return Err(Error::Invalid.into());
    }
    let account = id.to_owned();
    let key = entry.id.clone();
    let mailbox = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            graph::graph_mailbox(tx, &account, &key, &name, inbox)
        })
        .await?;
    let mut cursor = mailbox.cursor;
    let mut restarted = false;
    loop {
        if *stop.borrow() {
            return Err(Failure::Local);
        }
        let page = match request(stop, api.messages(&entry.id, cursor.as_deref())).await {
            Err(Error::Expired) if cursor.is_some() && !restarted => {
                restarted = true;
                cursor = None;
                continue;
            }
            // The Inbox stands for the account. Any other folder that is
            // gone or refused stays as it was and the rest go on.
            Err(Error::Missing | Error::Access) if !inbox => return Ok(()),
            result => result?,
        };
        let (link, done) = page.checkpoint()?;
        if !done && cursor.as_deref() == Some(link) {
            return Err(Error::Invalid.into());
        }
        cursor = Some(link.to_owned());
        let mut acquired = false;
        let mut removed = std::collections::BTreeSet::new();
        // Earlier writes remain committed if a later fetch on the page fails.
        let applied = async {
            for change in page.value {
                if *stop.borrow() {
                    return Err(Failure::Local);
                }
                if change.removed.is_some() {
                    removed.insert(change.id);
                    continue;
                }
                // Without a usable id there is nothing to ask for.
                let Some(message) = observation(id, mailbox.id, change) else {
                    continue;
                };
                let key = message.key.clone();
                removed.remove(&key);
                match fetch(worker, api, stop, message).await? {
                    Fetched::Acquired => acquired = true,
                    Fetched::Gone => {
                        removed.insert(key);
                    }
                    Fetched::Current | Fetched::Unfetched => {}
                }
            }
            Ok::<_, Failure>(())
        }
        .await;
        if acquired {
            announce(worker, threads);
        }
        applied?;
        // A large initial download must still give user commands a turn.
        send::drain(worker, owner, api, stop, None).await?;
        filing::drain(worker, id, api, stop).await?;
        let checkpoint = cursor.clone();
        let account = id.to_owned();
        worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                let removed: Vec<_> = removed.into_iter().collect();
                graph::vanish_graph_messages(tx, &account, mailbox.id, &removed)?;
                graph::graph_checkpoint(tx, mailbox.id, checkpoint.as_deref(), done)
            })
            .await?;
        if done {
            return Ok(());
        }
    }
}

const FLAGGED: &str = "flagged";

fn observation(id: &str, mailbox: i64, change: graph::Message) -> Option<GraphMessage> {
    valid(&change.id).then(|| GraphMessage {
        account: id.to_owned(),
        mailbox,
        key: change.id,
        read: change.is_read,
        starred: change.flag.map(|flag| flag.status == FLAGGED),
        draft: change.is_draft,
    })
}

#[cfg(test)]
mod tests;
