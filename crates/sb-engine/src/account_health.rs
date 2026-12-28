//! `account_health()` and `subscribe_account_health()` (spec/07;
//! plan M2.7b2): per account, its state, condition (spec/04's table),
//! warnings, open breaker events, coverage, a Proton account's sync
//! coverage and last sync time. Retry and sync times live in worker
//! memory, cleared with the worker; the stored rows have no observer,
//! so their writers bump the generation.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::Mutex;

use sb_resources::graph::unfetched_count;
use sb_resources::proton_sync::{ProtonCoverage, open_breaker_events, proton_coverage};
use sb_resources::{
    APP_IDENTITY_REFUSED_REASON, AccountKind, AccountState, EventLog, HUMAN_VERIFICATION_REASON,
    IMAP_PASSWORD_REFUSED, LogDetail, SESSION_REFUSED_REASON, StoredAccount, accounts,
    diagnostics_message, proton_account,
};

use crate::windows::{AccountHealthSubscription, Windows};
use crate::{Coverage, Engine, EngineError, SearchScope};

/// How the running worker last left an active account; in memory only.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LiveCondition {
    /// Nothing has failed since the last successful sync.
    Synced,
    /// A network error or timeout: the next retry's time.
    Offline { next_retry_ms: i64 },
    /// Proton answered 5xx or a response didn't decode.
    NotAnswering { next_retry_ms: i64 },
    /// Proton asked Sweetbriar to slow down, until this time.
    RateLimited { until_ms: i64 },
}

/// One account's worker status: the last successful sync, if any, and
/// its current condition.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LiveStatus {
    pub last_sync_ms: Option<i64>,
    pub condition: LiveCondition,
}

/// The per-account worker statuses, and the generation every change
/// bumps. Shared with the workers through `crate::engine::Worker`.
pub(crate) struct WorkerStatuses {
    statuses: Mutex<HashMap<String, LiveStatus>>,
    windows: Arc<Windows>,
    log: Arc<EventLog>,
}

impl WorkerStatuses {
    pub(crate) fn new(windows: Arc<Windows>, log: Arc<EventLog>) -> Self {
        Self {
            statuses: Mutex::new(HashMap::new()),
            windows,
            log,
        }
    }

    /// Record the status, waking subscriptions when it changed.
    pub(crate) fn set(&self, account_id: &str, status: LiveStatus) {
        let before = self
            .statuses
            .lock()
            .expect("the worker status lock poisoned")
            .insert(account_id.to_owned(), status);
        if before == Some(status) {
            return;
        }
        if before.map(|before| before.condition) != Some(status.condition) {
            self.log_condition(account_id, status.condition);
        }
        self.windows.account_health_moved();
    }

    /// Every retry, and the sync that ends them.
    fn log_condition(&self, account_id: &str, condition: LiveCondition) {
        let (event, retry_ms) = match condition {
            LiveCondition::Synced => ("account_synced", None),
            LiveCondition::Offline { next_retry_ms } => ("account_offline", Some(next_retry_ms)),
            LiveCondition::NotAnswering { next_retry_ms } => {
                ("account_not_answering", Some(next_retry_ms))
            }
            LiveCondition::RateLimited { until_ms } => ("account_rate_limited", Some(until_ms)),
        };
        let account = ("account", LogDetail::Account(account_id));
        match retry_ms {
            Some(at) => self
                .log
                .record(event, &[account, ("retry_at", LogDetail::Number(at))]),
            None => self.log.record(event, &[account]),
        }
    }

    /// A command or worker write changed a stored row the query reads.
    pub(crate) fn rows_changed(&self) {
        self.windows.account_health_moved();
    }

    /// The worker stopped: the condition comes from the stored state.
    pub(crate) fn clear(&self, account_id: &str) {
        let cleared = {
            let mut statuses = self
                .statuses
                .lock()
                .expect("the worker status lock poisoned");
            statuses.remove(account_id).is_some()
        };
        if cleared {
            self.log.record(
                "account_stopped",
                &[("account", LogDetail::Account(account_id))],
            );
            self.windows.account_health_moved();
        }
    }

    pub(crate) fn get(&self, account_id: &str) -> Option<LiveStatus> {
        self.statuses
            .lock()
            .expect("the worker status lock poisoned")
            .get(account_id)
            .copied()
    }
}

/// One account's condition (spec/04's table, spec/07).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AccountCondition {
    Paused,
    Disconnected,
    SignInAgain,
    /// Proton asked for human verification: whether the engine still
    /// holds the challenge (false after a relaunch), which decides
    /// between "Verify…" and "Try Again" (spec/08).
    Verify {
        challenge_held: bool,
    },
    /// Proton refused this version of Sweetbriar (2064, 5003), with
    /// Proton's message from `diagnostics_json` (empty if none was
    /// recorded).
    VersionRefused {
        message: String,
    },
    /// A secret-store pause (spec/10), with the stored reason.
    SecretStore {
        reason: String,
    },
    Offline {
        next_retry_ms: i64,
    },
    NotAnswering {
        next_retry_ms: i64,
    },
    RateLimited {
        until_ms: i64,
    },
    Healthy,
    /// Only an administrator can allow the app to read this Microsoft 365
    /// mailbox (spec/04-sync-graph).
    AdministratorApproval,
}

/// One open breaker event as the health surface lists it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountBreakerEvent {
    pub event_id: String,
    pub mailbox_id: Option<i64>,
    pub disappeared: u64,
    pub detected_at_ms: i64,
}

/// One account's health (spec/07 `account_health`), in `accounts()` order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountHealth {
    pub account_id: String,
    pub state: AccountState,
    pub state_reason: Option<String>,
    pub condition: AccountCondition,
    /// Addresses whose keys didn't unlock; empty when none or no session.
    pub warnings: Vec<String>,
    pub breaker_events: Vec<AccountBreakerEvent>,
    pub coverage: Coverage,
    /// A Proton account's sync coverage (spec/04-sync-proton
    /// "Coverage"); none for another kind, or before the account's
    /// Proton row exists.
    pub proton: Option<ProtonCoverage>,
    /// Messages Microsoft 365 listed and did not deliver
    /// (spec/04-sync-graph); 0 for another kind.
    pub unfetched: u64,
    /// The last successful sync from memory; none if never synced.
    pub last_sync_ms: Option<i64>,
}

impl Engine {
    /// `account_health()` (spec/07): every account, by sort order then id.
    pub async fn account_health(&self) -> Result<Vec<AccountHealth>, EngineError> {
        let (accounts, diagnostics, events, mut proton, unfetched) = self
            .read_through(|resources| {
                resources.read(|tx| {
                    let accounts = accounts(tx)?;
                    let mut diagnostics = HashMap::new();
                    let mut events = HashMap::new();
                    let mut proton = HashMap::new();
                    let mut unfetched = HashMap::new();
                    for account in &accounts {
                        if account.kind == AccountKind::Graph {
                            unfetched.insert(
                                account.account_id.clone(),
                                unfetched_count(tx, &account.account_id)?,
                            );
                        }
                        if account.kind != AccountKind::Proton {
                            continue;
                        }
                        diagnostics.insert(
                            account.account_id.clone(),
                            diagnostics_message(tx, &account.account_id)?,
                        );
                        events.insert(
                            account.account_id.clone(),
                            open_breaker_events(tx, &account.account_id)?,
                        );
                        // Like the refusal message, a Proton row that
                        // isn't there yet leaves no coverage.
                        if proton_account(tx, &account.account_id)?.is_some() {
                            proton.insert(
                                account.account_id.clone(),
                                proton_coverage(tx, &account.account_id)?,
                            );
                        }
                    }
                    Ok((accounts, diagnostics, events, proton, unfetched))
                })
            })
            .await?;
        let warnings = {
            let sessions = self.proton_sessions.lock().await;
            sessions
                .iter()
                .map(|(id, restored)| (id.clone(), locked_addresses(restored.keys.as_ref())))
                .collect::<HashMap<_, _>>()
        };
        let mut health = Vec::with_capacity(accounts.len());
        for account in accounts {
            let id = account.account_id.clone();
            let live = self.worker_statuses().get(&id);
            let challenge_held = self.proton_verifications.has_challenge(&id);
            let condition = condition(
                &account,
                diagnostics.get(&id).and_then(|message| message.as_deref()),
                live,
                challenge_held,
            );
            let coverage = self.coverage(SearchScope::Account(id.clone())).await?;
            health.push(AccountHealth {
                state_reason: account.state_reason.clone(),
                warnings: warnings.get(&id).cloned().unwrap_or_default(),
                breaker_events: events
                    .get(&id)
                    .map(|events| {
                        events
                            .iter()
                            .map(|event| AccountBreakerEvent {
                                event_id: event.event_id.clone(),
                                mailbox_id: event.mailbox_id,
                                disappeared: event.disappeared,
                                detected_at_ms: event.detected_at_ms,
                            })
                            .collect()
                    })
                    .unwrap_or_default(),
                last_sync_ms: live.and_then(|status| status.last_sync_ms),
                proton: proton.remove(&id),
                unfetched: unfetched.get(&id).copied().unwrap_or(0),
                account_id: id,
                state: account.state,
                condition,
                coverage,
            });
        }
        Ok(health)
    }

    /// The account-health stream (spec/07): subscribe first, then read.
    pub fn subscribe_account_health(&self) -> AccountHealthSubscription {
        self.windows().subscribe_account_health()
    }
}

/// The addresses whose keys didn't unlock (spec/04 "Keys").
fn locked_addresses(keys: &dyn sb_resources::KeyStore) -> Vec<String> {
    keys.identities()
        .iter()
        .filter(|identity| !identity.unlocked_key)
        .map(|identity| identity.email.clone())
        .collect()
}

/// The condition for one account (spec/04's table): the three Proton
/// reasons and a refused IMAP password match frozen constants; any other stored reason is a pause.
fn condition(
    account: &StoredAccount,
    refusal_message: Option<&str>,
    live: Option<LiveStatus>,
    challenge_held: bool,
) -> AccountCondition {
    match account.state {
        AccountState::Paused => AccountCondition::Paused,
        AccountState::Disconnected => AccountCondition::Disconnected,
        AccountState::NeedsAttention => match account.state_reason.as_deref() {
            Some(crate::graph::SIGN_IN) if account.kind == AccountKind::Graph => {
                AccountCondition::SignInAgain
            }
            Some(crate::graph::ADMINISTRATOR) if account.kind == AccountKind::Graph => {
                AccountCondition::AdministratorApproval
            }
            Some(SESSION_REFUSED_REASON | IMAP_PASSWORD_REFUSED) => AccountCondition::SignInAgain,
            Some(HUMAN_VERIFICATION_REASON) => AccountCondition::Verify { challenge_held },
            Some(APP_IDENTITY_REFUSED_REASON) => AccountCondition::VersionRefused {
                message: refusal_message.unwrap_or_default().to_owned(),
            },
            Some(reason) => AccountCondition::SecretStore {
                reason: reason.to_owned(),
            },
            None => AccountCondition::SecretStore {
                reason: String::new(),
            },
        },
        AccountState::Active => match live.map(|status| status.condition) {
            Some(LiveCondition::Offline { next_retry_ms }) => {
                AccountCondition::Offline { next_retry_ms }
            }
            Some(LiveCondition::NotAnswering { next_retry_ms }) => {
                AccountCondition::NotAnswering { next_retry_ms }
            }
            Some(LiveCondition::RateLimited { until_ms }) => {
                AccountCondition::RateLimited { until_ms }
            }
            Some(LiveCondition::Synced) | None => AccountCondition::Healthy,
        },
    }
}
