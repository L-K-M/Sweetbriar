//! The per-account HTTPS client: honest identity, pacing, timeouts and
//! backoff (spec/04 "Connections and pacing", spec/10 "The Proton
//! API"). One client is one account; the connection pool keeps at most
//! one idle HTTP/1.1 connection per account.

use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::body::{Body, Incoming};
use hyper::header::{HeaderName, HeaderValue};
use hyper::{Method, Request, Response, StatusCode, Uri};
use hyper_util::client::legacy::Client as LegacyClient;
use hyper_util::client::legacy::connect::{Connected, Connection};
use hyper_util::rt::{TokioExecutor, TokioIo};
use proton_srp::{ModulusSignatureVerifier, ModulusVerifyError, RPGPVerifier};
use rustls::pki_types::{CertificateDer, ServerName};
use rustls::{ClientConfig, RootCertStore};
use rustls_platform_verifier::BuilderVerifierExt;
use sb_types::time::{Clock, Timestamp};
use secrecy::{ExposeSecret, SecretString};
use tokio::net::TcpStream;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio_rustls::TlsConnector;
use tower_service::Service;

use crate::error::ProtonError;

/// The honest product identity (spec/04, spec/10): `Other` is accepted
/// by Proton; Sweetbriar never sends an official Proton client's string.
pub const APP_VERSION: &str = "Other";

/// One request's deadline (spec/04 "Connections and pacing").
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
/// At most two requests in flight per account: the worker and one body
/// fetch (spec/04).
pub const MAX_IN_FLIGHT: usize = 2;
/// Background requests are paced to at most four per second (spec/04).
pub const BACKGROUND_INTERVAL: Duration = Duration::from_millis(250);
/// `Retry-After` is clamped to [1 s, 1 h] (spec/04).
pub const RETRY_AFTER_MIN: Duration = Duration::from_secs(1);
pub const RETRY_AFTER_MAX: Duration = Duration::from_secs(3_600);
/// A `Retry-After` value in neither accepted form waits a minute rather
/// than the floor, so an unreadable rate limit isn't answered by hammering
/// the API (spec/04).
pub const RETRY_AFTER_UNREADABLE: Duration = Duration::from_secs(60);
/// The bound on one JSON reply: 32 MiB. It carries metadata, keys,
/// events and error envelopes; a 150-message metadata page with long
/// recipient lists stays well under it. Message and attachment bodies,
/// and the draft and send replies that echo one, have their own
/// download bounds (spec/04 "Timeouts").
pub const MAX_JSON_BYTES: u64 = 32 * 1024 * 1024;
/// Network errors back off exponentially from 1 s to 5 min (spec/04).
pub const BACKOFF_MIN: Duration = Duration::from_secs(1);
pub const BACKOFF_MAX: Duration = Duration::from_secs(300);
/// How many times a request retries a network error or a 5xx.
pub const MAX_NETWORK_RETRIES: u32 = 5;
/// How many times a request waits out a 429/503.
pub const MAX_RATE_RETRIES: u32 = 3;
/// The connect-phase deadline (spec/05 step 5: a connect timeout
/// proves the connection was never established, unlike a timeout
/// after the request began). It sits well inside the 30 s request
/// deadline, so a stalled TCP connect or TLS handshake is reported
/// as a connect failure before the request deadline.
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// What made the client wait most recently (spec/04's table); cleared
/// at the start of every send, so it describes the finished request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackoffKind {
    /// A 429 or 503 carried `Retry-After` and the client waited it.
    RateLimit,
    /// A 5xx answer was retried with the exponential backoff.
    ServerError,
    /// A connect failure, drop or timeout was retried with the
    /// exponential backoff.
    Network,
}

/// Told before each retry sleep, so the sync worker can show the
/// account's condition and next attempt while the wait runs (spec/07
/// `account_health`).
pub type BackoffObserver = Arc<dyn Fn(BackoffKind, Duration) + Send + Sync>;

/// How a request is queued. Interactive requests (opening a message) go
/// first: they skip the background rate limit; background requests are
/// paced to four per second.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Priority {
    Interactive,
    Background,
}

/// The trust anchors for the API host. Production uses the platform
/// verifier (spec/10); tests pass explicit roots.
#[derive(Clone)]
pub enum Trust {
    /// The system trust store, hostname checked (spec/10).
    Platform,
    /// Explicit DER roots; used only by tests.
    Roots(Vec<CertificateDer<'static>>),
}

impl fmt::Debug for Trust {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Platform => f.write_str("Platform"),
            Self::Roots(roots) => f.debug_tuple("Roots").field(&roots.len()).finish(),
        }
    }
}

/// A client configuration: the account's API host, the macOS version
/// for the honest `User-Agent`, the trust anchors and the modulus
/// verifier (spec/10).
pub struct Config {
    pub base_url: String,
    pub macos_version: String,
    pub trust: Trust,
    pub modulus_verifier: Arc<dyn ModulusSignatureVerifier + Send + Sync>,
    pub clock: Arc<dyn Clock>,
}

impl Config {
    /// Production defaults: the platform verifier and Proton's embedded
    /// modulus key (spec/10).
    pub fn new(
        base_url: impl Into<String>,
        macos_version: impl Into<String>,
        trust: Trust,
        clock: Arc<dyn Clock>,
    ) -> Self {
        Self {
            base_url: base_url.into(),
            macos_version: macos_version.into(),
            trust,
            modulus_verifier: Arc::new(RPGPVerifier::default()),
            clock,
        }
    }

    /// Replaces the modulus verifier. Tests inject one that trusts the
    /// fake server's test key; production never calls this.
    pub fn with_modulus_verifier(
        mut self,
        verifier: Arc<dyn ModulusSignatureVerifier + Send + Sync>,
    ) -> Self {
        self.modulus_verifier = verifier;
        self
    }

    /// The honest `User-Agent` (spec/10): the crate version and the
    /// caller-supplied macOS version, nothing else.
    fn user_agent(&self) -> String {
        format!(
            "Sweetbriar/{} (macOS {})",
            env!("CARGO_PKG_VERSION"),
            self.macos_version
        )
    }
}

impl fmt::Debug for Config {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Config")
            .field("base_url", &self.base_url)
            .field("macos_version", &self.macos_version)
            .field("trust", &self.trust)
            .finish_non_exhaustive()
    }
}

/// The exponential network backoff: 1 s, 2 s, 4 s, ... capped at 5 min
/// (spec/04). `attempt` counts from 1 (the first retry).
pub fn backoff_delay(attempt: u32) -> Duration {
    let shift = attempt.saturating_sub(1).min(9);
    let millis = BACKOFF_MIN.as_millis() as u64 * (1u64 << shift);
    Duration::from_millis(millis.min(BACKOFF_MAX.as_millis() as u64))
}

/// Clamps a `Retry-After` value to [1 s, 1 h] (spec/04). Both
/// delta-seconds and an RFC 9110 IMF-fixdate are accepted; the date is
/// read against the client clock's `now`. A missing header answers the
/// 1 s floor as before; a header in neither form waits
/// [`RETRY_AFTER_UNREADABLE`].
pub fn clamp_retry_after(retry_after: Option<&HeaderValue>, now: Timestamp) -> Duration {
    let Some(header) = retry_after else {
        return RETRY_AFTER_MIN;
    };
    let Ok(value) = header.to_str() else {
        return RETRY_AFTER_UNREADABLE;
    };
    let value = value.trim();
    if !value.is_empty() && value.bytes().all(|b| b.is_ascii_digit()) {
        // delta-seconds has no upper bound (RFC 9110 10.2.3): one past
        // u64 is past the cap too.
        let seconds = value.parse::<u64>().unwrap_or(u64::MAX);
        return Duration::from_secs(
            seconds.clamp(RETRY_AFTER_MIN.as_secs(), RETRY_AFTER_MAX.as_secs()),
        );
    }
    retry_after_date(value, now).unwrap_or(RETRY_AFTER_UNREADABLE)
}

/// The wait until an RFC 9110 IMF-fixdate. jiff's RFC 2822 parser
/// accepts the HTTP form's `GMT` as UTC, but also RFC 2822's obsolete
/// two-digit years and zone names, which spec/04 reads as unreadable,
/// so the fixed shape is checked first.
fn retry_after_date(value: &str, now: Timestamp) -> Option<Duration> {
    static PARSER: jiff::fmt::rfc2822::DateTimeParser = jiff::fmt::rfc2822::DateTimeParser::new();
    if !is_imf_fixdate(value) {
        return None;
    }
    let at = PARSER.parse_timestamp(value).ok()?;
    let millis = at.as_millisecond().saturating_sub(now.as_millis());
    let clamped = millis.clamp(
        RETRY_AFTER_MIN.as_millis() as i64,
        RETRY_AFTER_MAX.as_millis() as i64,
    );
    Some(Duration::from_millis(clamped as u64))
}

/// Whether `value` has IMF-fixdate's fixed shape, as in
/// `Sun, 06 Nov 1994 08:49:37 GMT`: a four-digit year and `GMT`. The
/// parser checks the names and numbers.
fn is_imf_fixdate(value: &str) -> bool {
    let bytes = value.as_bytes();
    bytes.len() == 29
        && bytes[3..5] == *b", "
        && bytes[11] == b' '
        && bytes[12..16].iter().all(u8::is_ascii_digit)
        && bytes[16] == b' '
        && value.ends_with(" GMT")
}

/// `SRPAuth::new` takes `&impl ModulusSignatureVerifier` (Sized), so the
/// shared config verifier is wrapped rather than passed as a trait
/// object reference.
pub(crate) struct SharedVerifier(pub Arc<dyn ModulusSignatureVerifier + Send + Sync>);

impl ModulusSignatureVerifier for SharedVerifier {
    fn verify_and_extract_modulus(
        &self,
        modulus: &str,
        server_key: &str,
    ) -> Result<String, ModulusVerifyError> {
        self.0.verify_and_extract_modulus(modulus, server_key)
    }
}

#[derive(Default)]
struct RateState {
    last_background: Option<tokio::time::Instant>,
}

/// One account's client.
pub struct Client {
    inner: LegacyClient<HttpsConnector, Full<Bytes>>,
    pub(crate) config: Arc<Config>,
    semaphore: Arc<Semaphore>,
    rate: Arc<tokio::sync::Mutex<RateState>>,
    /// What the last send waited for; read by the worker after a
    /// failure to classify the retry.
    last_backoff: Arc<std::sync::Mutex<Option<BackoffKind>>>,
    /// The human-verification token riding the next authenticated
    /// request, shared with this client's clones and never logged
    /// (spec/04 "Human verification during sync", spec/10).
    verification: Arc<std::sync::Mutex<Option<(SecretString, String)>>>,
    /// Ends the running network and server-error waits.
    retry_now: Arc<tokio::sync::Notify>,
    /// Told before each retry sleep.
    backoff_observer: Arc<std::sync::Mutex<Option<BackoffObserver>>>,
}

impl fmt::Debug for Client {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Client")
            .field("config", &self.config)
            .finish_non_exhaustive()
    }
}

impl Clone for Client {
    fn clone(&self) -> Self {
        Self {
            inner: self.inner.clone(),
            config: self.config.clone(),
            semaphore: self.semaphore.clone(),
            rate: self.rate.clone(),
            last_backoff: Arc::clone(&self.last_backoff),
            verification: Arc::clone(&self.verification),
            retry_now: Arc::clone(&self.retry_now),
            backoff_observer: Arc::clone(&self.backoff_observer),
        }
    }
}

impl Client {
    /// Builds the client: the TLS configuration (platform or explicit
    /// roots) and the pooling HTTP/1.1 transport.
    pub fn new(config: Config) -> Result<Self, ProtonError> {
        let tls = tls_config(&config.trust)?;
        let connector = HttpsConnector {
            tls: TlsConnector::from(tls),
        };
        let inner = LegacyClient::builder(TokioExecutor::new())
            .pool_max_idle_per_host(1)
            .build(connector);
        Ok(Self {
            inner,
            config: Arc::new(config),
            semaphore: Arc::new(Semaphore::new(MAX_IN_FLIGHT)),
            rate: Arc::new(tokio::sync::Mutex::new(RateState::default())),
            last_backoff: Arc::new(std::sync::Mutex::new(None)),
            verification: Arc::new(std::sync::Mutex::new(None)),
            retry_now: Arc::new(tokio::sync::Notify::new()),
            backoff_observer: Arc::new(std::sync::Mutex::new(None)),
        })
    }

    /// Replace the retry observer (spec/07 `account_health`); one
    /// client belongs to one account's worker, which sets it once.
    pub fn set_backoff_observer(&self, observer: Option<BackoffObserver>) {
        *self
            .backoff_observer
            .lock()
            .expect("the backoff observer lock poisoned") = observer;
    }

    /// The network may answer again (spec/07 `retry_connections`): a
    /// request waiting to be sent again after a network or server error
    /// is sent now. A wait Proton asked for keeps its time.
    pub fn retry_now(&self) {
        self.retry_now.notify_waiters();
    }

    /// Wait out a network or server-error backoff, unless
    /// [`Client::retry_now`] ends it.
    async fn back_off(&self, delay: Duration) {
        let _ = tokio::time::timeout(delay, self.retry_now.notified()).await;
    }

    /// What the last send waited for, or `None` when it never waited
    /// (or succeeded at once). The worker classifies its retry from it.
    pub fn last_backoff(&self) -> Option<BackoffKind> {
        *self.last_backoff.lock().expect("the backoff lock poisoned")
    }

    /// Rides the next authenticated request with Proton's human-
    /// verification headers, once (spec/04 "Human verification during
    /// sync"). The caller passes the token its challenge's URL named.
    pub fn verify_next_request(&self, token: SecretString, token_type: String) {
        *self
            .verification
            .lock()
            .expect("the verification lock poisoned") = Some((token, token_type));
    }

    fn take_verification(&self) -> Option<(SecretString, String)> {
        self.verification
            .lock()
            .expect("the verification lock poisoned")
            .take()
    }

    /// `GET /tests/ping`: the reachability probe (research
    /// `auth-session.md` §1).
    pub async fn ping(&self) -> Result<(), ProtonError> {
        let response = self
            .send(
                Method::GET,
                "/tests/ping",
                None,
                Priority::Interactive,
                None,
                &[],
            )
            .await?;
        let (status, body) = read_response(response).await?;
        expect_success(status, &body)
    }

    /// Sends one request with pacing, the 30 s deadline, `Retry-After`
    /// and exponential backoff. `auth` adds the session headers; the
    /// `extra` headers are the human-verification retry headers.
    pub(crate) async fn send(
        &self,
        method: Method,
        path: &str,
        body: Option<Bytes>,
        priority: Priority,
        auth: Option<(&str, &str)>,
        extra: &[(HeaderName, HeaderValue)],
    ) -> Result<Answer, ProtonError> {
        self.send_classified(method, path, body, priority, auth, extra, Replies::Retry)
            .await
            .map_err(TransportFailure::into_proton)
    }

    /// The send loop, keeping the failure classes the send transport
    /// needs (spec/05 step 5): a connection that was never established
    /// from one lost after the request began, and a pre-request
    /// failure from an unknown outcome. [`Client::send`] maps them to
    /// the public [`ProtonError`] as before.
    #[allow(clippy::too_many_arguments)] // `send`'s parameters plus the reply policy
    pub(crate) async fn send_classified(
        &self,
        method: Method,
        path: &str,
        body: Option<Bytes>,
        priority: Priority,
        auth: Option<(&str, &str)>,
        extra: &[(HeaderName, HeaderValue)],
        replies: Replies,
    ) -> Result<Answer, TransportFailure> {
        if priority == Priority::Background {
            self.wait_background_slot().await;
        }
        let permit = Arc::clone(&self.semaphore)
            .acquire_owned()
            .await
            .map_err(|_| TransportFailure::Closed {
                message: "the client is closed".to_owned(),
            })?;

        // A stored verification rides this authenticated request once,
        // including the retries of the same request below; a request
        // without auth leaves it for a later one.
        let verification = match auth {
            Some(_) => self.take_verification(),
            None => None,
        };
        let mut headers = extra.to_vec();
        if let Some((token, token_type)) = verification {
            headers.extend(
                hv_headers(Some((token.expose_secret(), token_type.as_str())))
                    .map_err(TransportFailure::from_proton)?,
            );
        }
        let request = self
            .build_request(&method, path, body, auth, &headers)
            .map_err(TransportFailure::from_proton)?;
        // The classification describes this send only.
        *self.last_backoff.lock().expect("the backoff lock poisoned") = None;
        let mut network_attempt = 0;
        let mut rate_attempt = 0;
        loop {
            match tokio::time::timeout(REQUEST_TIMEOUT, self.inner.request(request.clone())).await {
                Ok(Ok(response)) => {
                    let status = response.status();
                    if replies == Replies::Return {
                        return Ok(Answer {
                            response,
                            _permit: permit,
                        });
                    }
                    let throttled = status == StatusCode::TOO_MANY_REQUESTS
                        || (status == StatusCode::SERVICE_UNAVAILABLE
                            && replies != Replies::NoReplayServiceUnavailable);
                    if throttled {
                        let retry_after = clamp_retry_after(
                            response.headers().get("retry-after"),
                            self.config.clock.now(),
                        );
                        let (_, body) = read_body(response)
                            .await
                            .map_err(TransportFailure::from_proton)?;
                        if rate_attempt >= MAX_RATE_RETRIES {
                            return Err(TransportFailure::RateLimited {
                                message: error_message(&body),
                            });
                        }
                        rate_attempt += 1;
                        log::debug!(
                            "Proton asked us to slow down ({}); waiting {:?} (retry {}/{})",
                            status,
                            retry_after,
                            rate_attempt,
                            MAX_RATE_RETRIES
                        );
                        self.wait_backoff(BackoffKind::RateLimit, retry_after);
                        tokio::time::sleep(retry_after).await;
                        continue;
                    }
                    if status.is_server_error() {
                        // A 503 that isn't resent still asks for a
                        // pause; it passes before the outcome returns,
                        // even when the body can't be read, so the
                        // caller's next request doesn't land inside the
                        // server's window (spec/04). Such a 503 is
                        // never resent below.
                        let unreplayed_pause = (status == StatusCode::SERVICE_UNAVAILABLE
                            && replies == Replies::NoReplayServiceUnavailable)
                            .then(|| {
                                clamp_retry_after(
                                    response.headers().get("retry-after"),
                                    self.config.clock.now(),
                                )
                            });
                        let read = read_body(response).await;
                        if let Some(pause) = unreplayed_pause {
                            self.wait_backoff(BackoffKind::RateLimit, pause);
                            tokio::time::sleep(pause).await;
                        }
                        let (_, body) = read.map_err(TransportFailure::from_proton)?;
                        // A server error answered a request that reached
                        // Proton, so only an idempotent one is sent again.
                        if matches!(
                            replies,
                            Replies::NoReplay | Replies::NoReplayServiceUnavailable
                        ) || !may_retry(&method, true)
                            || network_attempt >= MAX_NETWORK_RETRIES
                        {
                            return Err(TransportFailure::ServerRefused {
                                status,
                                message: error_message(&body),
                            });
                        }
                        network_attempt += 1;
                        let delay = backoff_delay(network_attempt);
                        self.wait_backoff(BackoffKind::ServerError, delay);
                        log::debug!(
                            "Proton returned {}; backing off {:?} (retry {}/{})",
                            status,
                            delay,
                            network_attempt,
                            MAX_NETWORK_RETRIES
                        );
                        self.back_off(delay).await;
                        continue;
                    }
                    return Ok(Answer {
                        response,
                        _permit: permit,
                    });
                }
                Ok(Err(error)) => {
                    // A mutation's lost reply is never replayed here: the
                    // executor reconciles from the metadata (plan M3.1a).
                    if replies == Replies::NoReplay {
                        return Err(if error.is_connect() {
                            TransportFailure::NeverEstablished {
                                message: error.to_string(),
                            }
                        } else {
                            TransportFailure::OutcomeUnknown {
                                message: error.to_string(),
                            }
                        });
                    }
                    if !may_retry(&method, !error.is_connect())
                        || network_attempt >= MAX_NETWORK_RETRIES
                    {
                        return Err(if error.is_connect() {
                            TransportFailure::NeverEstablished {
                                message: error.to_string(),
                            }
                        } else {
                            TransportFailure::OutcomeUnknown {
                                message: error.to_string(),
                            }
                        });
                    }
                    network_attempt += 1;
                    let delay = backoff_delay(network_attempt);
                    self.wait_backoff(BackoffKind::Network, delay);
                    self.back_off(delay).await;
                }
                Err(_) => {
                    if replies == Replies::NoReplay {
                        return Err(TransportFailure::Timeout);
                    }
                    if !may_retry(&method, true) || network_attempt >= MAX_NETWORK_RETRIES {
                        return Err(TransportFailure::Timeout);
                    }
                    network_attempt += 1;
                    let delay = backoff_delay(network_attempt);
                    self.wait_backoff(BackoffKind::Network, delay);
                    self.back_off(delay).await;
                }
            }
        }
    }

    /// Record the wait and tell the observer, before sleeping (spec/07
    /// `account_health`).
    fn wait_backoff(&self, kind: BackoffKind, delay: Duration) {
        *self.last_backoff.lock().expect("the backoff lock poisoned") = Some(kind);
        let observer = self
            .backoff_observer
            .lock()
            .expect("the backoff observer lock poisoned")
            .clone();
        if let Some(observer) = observer {
            observer(kind, delay);
        }
    }

    /// Background requests are paced to at most four per second. The
    /// rate lock is held across the wait, so concurrent background
    /// requests queue at 250 ms intervals.
    async fn wait_background_slot(&self) {
        let mut state = self.rate.lock().await;
        let now = tokio::time::Instant::now();
        let next = state
            .last_background
            .map(|last| last + BACKGROUND_INTERVAL)
            .unwrap_or(now);
        if next > now {
            tokio::time::sleep_until(next).await;
        }
        state.last_background = Some(tokio::time::Instant::now());
    }

    /// Builds a request with the honest identity headers on every call
    /// (spec/10). `x-pm-appversion` and `User-Agent` are always sent;
    /// the session headers only for authenticated calls.
    pub(crate) fn build_request(
        &self,
        method: &Method,
        path: &str,
        body: Option<Bytes>,
        auth: Option<(&str, &str)>,
        extra: &[(HeaderName, HeaderValue)],
    ) -> Result<Request<Full<Bytes>>, ProtonError> {
        let uri: Uri = format!("{}{}", self.config.base_url, path)
            .parse()
            .map_err(|e| ProtonError::Malformed {
                message: format!("bad request URI: {e}"),
            })?;
        let mut builder = Request::builder()
            .method(method.clone())
            .uri(uri)
            .header("x-pm-appversion", APP_VERSION)
            .header("user-agent", self.config.user_agent());
        // A caller-supplied content type (the attachment upload's
        // multipart header) replaces the JSON default rather than
        // appending a second value.
        let has_content_type = extra
            .iter()
            .any(|(name, _)| *name == hyper::header::CONTENT_TYPE);
        if body.is_some() && !has_content_type {
            builder = builder.header("content-type", "application/json");
        }
        if let Some((uid, access_token)) = auth {
            builder = builder
                .header("x-pm-uid", uid)
                .header("authorization", format!("Bearer {access_token}"));
        }
        for (name, value) in extra {
            builder = builder.header(name, value);
        }
        let body = body.unwrap_or_default();
        builder
            .body(Full::new(body))
            .map_err(|e| ProtonError::Malformed {
                message: format!("bad request: {e}"),
            })
    }
}

/// Reads a response body to bytes. A body that fails mid-read is a
/// failed request, never a partial observation (spec/04).
/// The in-flight permit is released once the body is read.
pub(crate) async fn read_response(answer: Answer) -> Result<(StatusCode, Bytes), ProtonError> {
    read_body(answer.response).await
}

/// Reads a response body to bytes under a hard size bound, frame by
/// frame, so an oversized body is refused before it is all buffered:
/// a truncated return is never mistaken for the whole packet (spec/04
/// step 3). The in-flight permit is released once the body is read or
/// the bound is breached.
pub(crate) async fn read_response_bounded(
    answer: Answer,
    limit: u64,
) -> Result<(StatusCode, Vec<u8>), ProtonError> {
    let status = answer.response.status();
    let bytes = collect_reply(status, answer.response.into_body(), limit).await?;
    Ok((status, bytes))
}

/// Reads a message's response to bytes under the download deadline,
/// which allows for a body the 30 s request deadline would cut off,
/// and its bound, [`crate::mail::MAX_MESSAGE_BYTES`]. The in-flight
/// permit is released once the body is read or the bound is breached.
pub(crate) async fn read_response_message(
    answer: Answer,
) -> Result<(StatusCode, Vec<u8>), ProtonError> {
    let status = answer.response.status();
    let bytes = collect_reply(
        status,
        answer.response.into_body(),
        crate::mail::MAX_MESSAGE_BYTES,
    )
    .await?;
    Ok((status, bytes))
}

/// Reads a download path's reply: a success under the download's
/// `limit` and deadline. A refusal (429, 503, 4xx, 5xx) is a JSON error
/// whatever the path, so it keeps the JSON bound and the 30 s request
/// deadline (spec/04 "Timeouts").
async fn collect_reply<B>(status: StatusCode, body: B, limit: u64) -> Result<Vec<u8>, ProtonError>
where
    B: Body<Data = Bytes> + Unpin,
    B::Error: fmt::Display,
{
    if status.is_success() {
        collect_download(body, limit).await
    } else {
        collect_json(body).await
    }
}

#[cfg(test)]
async fn collect_attachment<B>(body: B, limit: u64) -> Result<Vec<u8>, ProtonError>
where
    B: Body<Data = Bytes> + Unpin,
    B::Error: fmt::Display,
{
    collect_download(body, limit).await
}

#[cfg(test)]
async fn collect_message<B>(body: B) -> Result<Vec<u8>, ProtonError>
where
    B: Body<Data = Bytes> + Unpin,
    B::Error: fmt::Display,
{
    collect_download(body, crate::mail::MAX_MESSAGE_BYTES).await
}

/// Reads a download frame by frame. Each frame must arrive within the
/// request timeout and the whole within [`download_timeout`] of its
/// size, counted up to `limit`, so a server dribbling frames can't hold
/// the in-flight permit forever.
async fn collect_download<B>(body: B, limit: u64) -> Result<Vec<u8>, ProtonError>
where
    B: Body<Data = Bytes> + Unpin,
    B::Error: fmt::Display,
{
    collect_bounded(body, limit, download_timeout, || {
        ProtonError::DownloadTooLarge
    })
    .await
}

/// Reads a JSON reply through the same bounded frame-by-frame collector
/// as a download, but keeps the 30 s request deadline: the scaling in
/// [`download_timeout`] is for the large message and attachment bodies
/// spec/04 names downloads.
async fn collect_json<B>(body: B) -> Result<Vec<u8>, ProtonError>
where
    B: Body<Data = Bytes> + Unpin,
    B::Error: fmt::Display,
{
    collect_bounded(
        body,
        MAX_JSON_BYTES,
        |_| REQUEST_TIMEOUT,
        || ProtonError::JsonTooLarge,
    )
    .await
}

/// Reads a body frame by frame. Each frame must arrive within the
/// request timeout and the whole within `deadline_for` of its announced
/// or received size, counted up to `limit`. Once the bytes read pass the
/// bound, `too_large` is the typed failure; the partial body is dropped,
/// never returned as a truncated packet (spec/04 step 3).
async fn collect_bounded<B, D, E>(
    mut body: B,
    limit: u64,
    deadline_for: D,
    too_large: E,
) -> Result<Vec<u8>, ProtonError>
where
    B: Body<Data = Bytes> + Unpin,
    B::Error: fmt::Display,
    D: Fn(u64) -> Duration,
    E: Fn() -> ProtonError,
{
    let start = tokio::time::Instant::now();
    let announced = body.size_hint().lower();
    let mut total = 0u64;
    let mut bytes = Vec::new();
    loop {
        let deadline = start + deadline_for(announced.max(total).min(limit));
        let frame_deadline = (tokio::time::Instant::now() + REQUEST_TIMEOUT).min(deadline);
        let frame = match tokio::time::timeout_at(frame_deadline, body.frame()).await {
            Ok(Some(frame)) => frame,
            Ok(None) => break,
            Err(_) => return Err(ProtonError::Timeout),
        };
        let frame = frame.map_err(|e| ProtonError::Unavailable {
            message: format!("the response body didn't read: {e}"),
        })?;
        // Trailers are metadata, not body bytes; skip them as
        // `BodyExt::collect` does.
        let Ok(data) = frame.into_data() else {
            continue;
        };
        total = total.saturating_add(data.len() as u64);
        if total > limit {
            return Err(too_large());
        }
        bytes.extend_from_slice(&data);
    }
    Ok(bytes)
}

/// A download's base deadline (spec/04 "Timeouts").
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(120);
/// The size the base deadline covers.
const DOWNLOAD_BASE_BYTES: u64 = 1024 * 1024;
/// One more second for each further step or part of one: 100 KiB/s.
/// The download's bound caps the size, so an attachment's deadline
/// ends at 417 s and a message's at 1,134 s.
const DOWNLOAD_STEP_BYTES: u64 = 100 * 1024;

/// How long, from its first read, a download of `bytes` may take.
fn download_timeout(bytes: u64) -> Duration {
    let further = bytes.saturating_sub(DOWNLOAD_BASE_BYTES);
    DOWNLOAD_TIMEOUT + Duration::from_secs(further.div_ceil(DOWNLOAD_STEP_BYTES))
}

/// A response with its in-flight permit. The permit is held until the
/// body has been read or the response dropped, so a body still
/// streaming counts against [`MAX_IN_FLIGHT`] (spec/04).
pub(crate) struct Answer {
    response: Response<Incoming>,
    _permit: OwnedSemaphorePermit,
}

/// Whether a failed attempt may be sent again (spec/04 "Backoff"). One
/// that may have reached Proton (a timeout, or a connection lost after
/// it was sent) is retried only when its method is idempotent, so a
/// lost answer never replays a sign-in or refresh.
fn may_retry(method: &Method, may_have_reached: bool) -> bool {
    !may_have_reached || method.is_idempotent()
}

/// What the send loop does with a 429, 503 or other 5xx reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Replies {
    /// Wait out a rate limit and retry a server error where the method
    /// allows it (spec/04 "Backoff").
    Retry,
    /// Return every reply as it came: the send request, whose replies
    /// the send worker interprets once `send_requested_at` is committed
    /// (spec/05 step 5), so sending it again would replay the POST.
    Return,
    /// Wait out a rate limit, then return every other outcome as it
    /// came: a flag mutation's PUT is idempotent, but the executor
    /// reconciles from the metadata (plan M3.1a), so a lost reply, a
    /// deadline or a 5xx is never sent again here.
    NoReplay,
    /// As [`Replies::Retry`], except that a 5xx, 503 included, is
    /// returned rather than sent again: a gateway can answer 503 after
    /// Proton stored the request (an attachment upload). A 503's
    /// `Retry-After` still passes before it returns. A 429 still waits
    /// and resends, and a connection that was never established is
    /// still retried.
    NoReplayServiceUnavailable,
}

/// A request failure before it is mapped to [`ProtonError`], keeping
/// the distinction the send transport needs (spec/05 step 5): a
/// connection that was never established proves nothing was sent,
/// while a connection lost or a deadline after the request began
/// leaves the outcome unknown.
#[derive(Debug)]
pub(crate) enum TransportFailure {
    /// The connection was never established (refused, DNS, connect
    /// timeout, failed TLS handshake).
    NeverEstablished { message: String },
    /// The connection was lost or the reply didn't read after the
    /// request began; the outcome is unknown.
    OutcomeUnknown { message: String },
    /// 429/503 with the backoff exhausted: nothing was sent, retry
    /// later (spec/04).
    RateLimited { message: String },
    /// A 5xx reply: Proton answered, so the request reached it.
    ServerRefused { status: StatusCode, message: String },
    /// The request deadline elapsed after the request began.
    Timeout,
    /// The request could not be built.
    Malformed { message: String },
    /// A JSON reply grew past its bound while it was read.
    JsonTooLarge,
    /// The client is closed.
    Closed { message: String },
}

impl TransportFailure {
    fn from_proton(error: ProtonError) -> Self {
        match error {
            ProtonError::Timeout => Self::Timeout,
            ProtonError::Malformed { message } => Self::Malformed { message },
            ProtonError::JsonTooLarge => Self::JsonTooLarge,
            other => Self::OutcomeUnknown {
                message: other.to_string(),
            },
        }
    }

    /// The public mapping, unchanged from the send loop's original
    /// errors: a connect failure and a rate limit are both
    /// `Unavailable`, and a deadline is `Timeout`.
    fn into_proton(self) -> ProtonError {
        match self {
            Self::NeverEstablished { message }
            | Self::OutcomeUnknown { message }
            | Self::RateLimited { message }
            | Self::ServerRefused { message, .. }
            | Self::Closed { message } => ProtonError::Unavailable { message },
            Self::Timeout => ProtonError::Timeout,
            Self::Malformed { message } => ProtonError::Malformed { message },
            Self::JsonTooLarge => ProtonError::JsonTooLarge,
        }
    }
}

/// Reads a JSON body within the request deadline and [`MAX_JSON_BYTES`],
/// so a stalled or oversized body can't hold an in-flight permit or
/// allocate without bound.
async fn read_body(response: Response<Incoming>) -> Result<(StatusCode, Bytes), ProtonError> {
    let status = response.status();
    let bytes = collect_json(response.into_body()).await?;
    Ok((status, Bytes::from(bytes)))
}

/// Proton's `Error` text from a JSON body, or a static fallback.
pub(crate) fn error_message(body: &[u8]) -> String {
    serde_json::from_slice::<serde_json::Value>(body)
        .ok()
        .and_then(|value| {
            value
                .get("Error")
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned)
        })
        .unwrap_or_else(|| "Proton refused the request".to_owned())
}

/// Proton's human-verification headers for a retry: the token and its
/// type (research `auth-session.md` §5).
pub(crate) fn hv_headers(
    hv: Option<(&str, &str)>,
) -> Result<Vec<(HeaderName, HeaderValue)>, ProtonError> {
    let Some((token, token_type)) = hv else {
        return Ok(Vec::new());
    };
    Ok(vec![
        (
            HeaderName::from_static("x-pm-human-verification-token"),
            HeaderValue::from_str(token).map_err(|e| ProtonError::Malformed {
                message: format!("the human-verification token is not a header value: {e}"),
            })?,
        ),
        (
            HeaderName::from_static("x-pm-human-verification-token-type"),
            HeaderValue::from_str(token_type).map_err(|e| ProtonError::Malformed {
                message: format!("the human-verification token type is not a header value: {e}"),
            })?,
        ),
    ])
}

/// A JSON body's `Details` object, or an empty object.
pub(crate) fn details_of(body: &[u8]) -> serde_json::Value {
    serde_json::from_slice::<serde_json::Value>(body)
        .ok()
        .and_then(|value| value.get("Details").cloned())
        .unwrap_or_else(|| serde_json::json!({}))
}

/// The numeric `Code` from a JSON body.
pub(crate) fn code_of(body: &[u8]) -> Option<i64> {
    serde_json::from_slice::<serde_json::Value>(body)
        .ok()?
        .get("Code")?
        .as_i64()
}

/// Checks a success response: HTTP 2xx and `Code` 1000/1001.
pub(crate) fn expect_success(status: StatusCode, body: &[u8]) -> Result<(), ProtonError> {
    let code = code_of(body).unwrap_or(0);
    let message = error_message(body);
    if status == StatusCode::UNAUTHORIZED {
        return Err(ProtonError::Unauthorized);
    }
    if status.is_success() && matches!(code, 1000 | 1001) {
        return Ok(());
    }
    match crate::error::ApiCode::from_i64(code) {
        // 9001 keeps Proton's challenge, so the caller can answer it
        // (spec/04 "Human verification during sync").
        Some(crate::error::ApiCode::HumanVerificationRequired) => {
            Err(ProtonError::HumanVerificationRequired {
                challenge: crate::auth::sync_human_verification(&details_of(body)),
            })
        }
        Some(api) => {
            Err(ProtonError::from_api(api, &message)
                .unwrap_or(ProtonError::Unavailable { message }))
        }
        None => Err(ProtonError::Unavailable { message }),
    }
}

fn tls_config(trust: &Trust) -> Result<Arc<ClientConfig>, ProtonError> {
    let builder = ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .map_err(|e| ProtonError::Unavailable {
        message: format!("cannot configure TLS: {e}"),
    })?;
    match trust {
        Trust::Platform => builder
            .with_platform_verifier()
            .map_err(|e| ProtonError::Unavailable {
                message: format!("the platform TLS verifier is unavailable: {e}"),
            })
            .map(|builder| Arc::new(builder.with_no_client_auth())),
        Trust::Roots(roots) => {
            let mut store = RootCertStore::empty();
            for root in roots {
                store
                    .add(root.clone())
                    .map_err(|e| ProtonError::Unavailable {
                        message: format!("a configured trust root is invalid: {e}"),
                    })?;
            }
            Ok(Arc::new(
                builder.with_root_certificates(store).with_no_client_auth(),
            ))
        }
    }
}

/// The TLS connector: one HTTPS connection per account, SNI and
/// hostname checked by rustls.
#[derive(Clone)]
struct HttpsConnector {
    tls: TlsConnector,
}

impl Service<Uri> for HttpsConnector {
    type Response = TlsConn;
    type Error = Box<dyn std::error::Error + Send + Sync>;
    type Future = Pin<Box<dyn Future<Output = Result<Self::Response, Self::Error>> + Send>>;

    fn poll_ready(&mut self, _cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, uri: Uri) -> Self::Future {
        let tls = self.tls.clone();
        Box::pin(async move {
            let host = uri.host().ok_or("the URI has no host")?.to_string();
            let port = uri.port_u16().unwrap_or(443);
            // DNS with TCP, then the TLS handshake, each have the
            // connect-phase deadline, so a stalled one is a connect failure
            // (never established), not a request timeout (spec/05
            // step 5).
            let connecting = TcpStream::connect((host.as_str(), port));
            let tcp = tokio::time::timeout(CONNECT_TIMEOUT, connecting)
                .await
                .map_err(|_| connect_timeout("the connection timed out"))??;
            let _ = tcp.set_nodelay(true);
            let name = ServerName::try_from(host)?;
            let handshake = tls.connect(name, tcp);
            let stream = tokio::time::timeout(CONNECT_TIMEOUT, handshake)
                .await
                .map_err(|_| connect_timeout("the TLS handshake timed out"))??;
            Ok(TlsConn(TokioIo::new(stream)))
        })
    }
}

/// A connect-phase deadline elapse: a connect timeout, which proves
/// the connection was never established (spec/05 step 5).
fn connect_timeout(message: &'static str) -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::TimedOut, message)
}

/// A TLS stream that hyper's legacy client can pool.
struct TlsConn(TokioIo<tokio_rustls::client::TlsStream<TcpStream>>);

impl Connection for TlsConn {
    fn connected(&self) -> Connected {
        Connected::new()
    }
}

impl hyper::rt::Read for TlsConn {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: hyper::rt::ReadBufCursor<'_>,
    ) -> Poll<Result<(), std::io::Error>> {
        Pin::new(&mut self.get_mut().0).poll_read(cx, buf)
    }
}

impl hyper::rt::Write for TlsConn {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<Result<usize, std::io::Error>> {
        Pin::new(&mut self.get_mut().0).poll_write(cx, buf)
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Result<(), std::io::Error>> {
        Pin::new(&mut self.get_mut().0).poll_flush(cx)
    }

    fn poll_shutdown(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Result<(), std::io::Error>> {
        Pin::new(&mut self.get_mut().0).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use sb_test_support::{FakeProtonServer, Fault, cert_der, system_clock};

    fn test_client(server: &FakeProtonServer) -> Client {
        let config = Config::new(
            server.base_url(),
            "15.1",
            Trust::Roots(vec![cert_der()]),
            system_clock(),
        );
        Client::new(config).expect("the test client configures")
    }

    /// A body read after a 429 or 5xx keeps its error's class: a stall
    /// past the deadline is still `Timeout` to `send`'s callers, and a
    /// failed read is `Unavailable`, as before the classification.
    #[test]
    fn a_failed_body_read_keeps_its_public_error() {
        let stalled = TransportFailure::from_proton(ProtonError::Timeout);
        assert!(matches!(stalled, TransportFailure::Timeout));
        assert!(matches!(stalled.into_proton(), ProtonError::Timeout));

        let lost = TransportFailure::from_proton(ProtonError::Unavailable {
            message: "the body didn't read".to_owned(),
        });
        assert!(matches!(lost, TransportFailure::OutcomeUnknown { .. }));
        assert!(matches!(
            lost.into_proton(),
            ProtonError::Unavailable { .. }
        ));
    }

    #[tokio::test]
    async fn an_unread_body_keeps_its_in_flight_slot() {
        let server = FakeProtonServer::serve(Vec::new()).await.expect("serve");
        let client = test_client(&server);
        let send = || {
            client.send(
                Method::GET,
                "/tests/ping",
                None,
                Priority::Interactive,
                None,
                &[],
            )
        };
        let first = send().await.expect("the first request answers");
        let second = send().await.expect("the second request answers");
        assert_eq!(client.semaphore.available_permits(), 0);
        let third = tokio::time::timeout(Duration::from_millis(200), send()).await;
        assert!(
            third.is_err(),
            "a third request waits while two bodies are unread"
        );

        read_response(first).await.expect("the body reads");
        assert_eq!(client.semaphore.available_permits(), 1);
        drop(second);
        assert_eq!(client.semaphore.available_permits(), MAX_IN_FLIGHT);
    }

    #[tokio::test]
    async fn a_dropped_post_is_not_sent_again() {
        let server = FakeProtonServer::serve(Vec::new()).await.expect("serve");
        server.set_fault(Some(Fault::Drop));
        let client = test_client(&server);
        let result = client
            .send(
                Method::POST,
                "/tests/ping",
                Some(Bytes::from_static(b"{}")),
                Priority::Interactive,
                None,
                &[],
            )
            .await;
        assert!(matches!(result, Err(ProtonError::Unavailable { .. })));
        assert_eq!(server.requests().len(), 1, "the POST went out once");
    }

    #[tokio::test]
    async fn a_post_answered_with_a_server_error_is_not_sent_again() {
        // A 5xx answer reached Proton, so a sign-in or refresh must not be
        // replayed (spec/04 "Backoff").
        let server = FakeProtonServer::serve(Vec::new()).await.expect("serve");
        server.set_fault(Some(Fault::Code {
            status: 500,
            code: 500,
        }));
        let client = test_client(&server);
        let result = client
            .send(
                Method::POST,
                "/tests/ping",
                Some(Bytes::from_static(b"{}")),
                Priority::Interactive,
                None,
                &[],
            )
            .await;
        assert!(matches!(result, Err(ProtonError::Unavailable { .. })));
        assert_eq!(server.requests().len(), 1, "the POST went out once");
    }

    // Real time: a paused clock can auto-advance past the request
    // deadline while the fake server's task waits.
    #[tokio::test]
    async fn a_retry_is_observable_before_the_wait() {
        let server = FakeProtonServer::serve(Vec::new()).await.expect("serve");
        server.set_fault(Some(Fault::RateLimit {
            status: 429,
            retry_after: Some(1),
        }));
        let client = test_client(&server);
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let recorded = Arc::clone(&seen);
        client.set_backoff_observer(Some(Arc::new(move |kind, delay| {
            recorded
                .lock()
                .expect("the observed waits lock poisoned")
                .push((kind, delay));
        })));
        let _ = client
            .send(
                Method::GET,
                "/tests/ping",
                None,
                Priority::Interactive,
                None,
                &[],
            )
            .await;
        let seen = seen.lock().expect("the observed waits lock poisoned");
        assert_eq!(seen.len(), 3, "three waits, then the refusal");
        assert!(seen.iter().all(
            |(kind, delay)| *kind == BackoffKind::RateLimit && *delay == Duration::from_secs(1)
        ));
        assert_eq!(client.last_backoff(), Some(BackoffKind::RateLimit));
    }

    /// Send one GET into `fault` while `retry_now` is called over and
    /// over; answers how long it took and the waits it announced.
    async fn nudged_get(fault: Fault) -> (Duration, Vec<Duration>) {
        let server = FakeProtonServer::serve(Vec::new()).await.expect("serve");
        server.set_fault(Some(fault));
        let client = test_client(&server);
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let recorded = Arc::clone(&seen);
        client.set_backoff_observer(Some(Arc::new(move |_, delay| {
            recorded
                .lock()
                .expect("the observed waits lock poisoned")
                .push(delay);
        })));
        let started = std::time::Instant::now();
        let nudges = async {
            loop {
                tokio::time::sleep(Duration::from_millis(10)).await;
                client.retry_now();
            }
        };
        tokio::select! {
            _ = client.send(
                Method::GET,
                "/tests/ping",
                None,
                Priority::Interactive,
                None,
                &[],
            ) => {}
            () = nudges => {}
        }
        let waits = seen.lock().expect("the observed waits lock poisoned");
        (started.elapsed(), waits.clone())
    }

    // Real time, as above.
    #[tokio::test]
    async fn retry_now_ends_a_backoff_and_never_a_retry_after() {
        let (took, waits) = nudged_get(Fault::Code {
            status: 500,
            code: 500,
        })
        .await;
        let announced: Duration = waits.iter().sum();
        assert!(
            announced >= Duration::from_secs(3) && took < announced,
            "{took:?} of {waits:?}"
        );

        let (took, waits) = nudged_get(Fault::RateLimit {
            status: 429,
            retry_after: Some(1),
        })
        .await;
        assert!(took >= waits.iter().sum(), "{took:?} of {waits:?}");
    }

    // Real time, as above. A 503 that isn't resent keeps its pause even
    // when its body can't be read, so the caller's next request doesn't
    // land inside the server's window (spec/04).
    #[tokio::test]
    async fn an_unreadable_unreplayed_503_still_waits_its_retry_after() {
        let server = FakeProtonServer::serve(Vec::new()).await.expect("serve");
        server.set_fault(Some(Fault::Once(Box::new(Fault::RateLimitOversized {
            status: 503,
            retry_after: 1,
            bytes: (MAX_JSON_BYTES + 1) as usize,
        }))));
        let client = test_client(&server);
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let recorded = Arc::clone(&seen);
        client.set_backoff_observer(Some(Arc::new(move |kind, delay| {
            recorded
                .lock()
                .expect("the observed waits lock poisoned")
                .push((kind, delay));
        })));
        let started = std::time::Instant::now();
        let result = client
            .send_classified(
                Method::POST,
                "/tests/ping",
                Some(Bytes::from_static(b"{}")),
                Priority::Interactive,
                None,
                &[],
                Replies::NoReplayServiceUnavailable,
            )
            .await;
        let waited = started.elapsed();
        assert!(
            matches!(result, Err(TransportFailure::JsonTooLarge)),
            "the unreadable refusal is returned: {:?}",
            result.as_ref().err()
        );
        assert_eq!(
            *seen.lock().expect("the observed waits lock poisoned"),
            [(BackoffKind::RateLimit, Duration::from_secs(1))],
            "the 503's Retry-After is waited once"
        );
        assert!(
            waited >= Duration::from_secs(1),
            "returned after {waited:?}, inside the server's window"
        );
        assert_eq!(server.requests().len(), 1, "the POST went out once");
    }

    #[test]
    fn only_idempotent_requests_are_retried_once_they_may_have_reached_proton() {
        assert!(may_retry(&Method::POST, false));
        assert!(!may_retry(&Method::POST, true));
        assert!(may_retry(&Method::GET, true));
        assert!(may_retry(&Method::DELETE, true));
    }

    #[test]
    fn backoff_grows_from_one_second_and_caps_at_five_minutes() {
        assert_eq!(backoff_delay(1), Duration::from_secs(1));
        assert_eq!(backoff_delay(2), Duration::from_secs(2));
        assert_eq!(backoff_delay(3), Duration::from_secs(4));
        assert_eq!(backoff_delay(4), Duration::from_secs(8));
        assert_eq!(backoff_delay(5), Duration::from_secs(16));
        assert_eq!(backoff_delay(6), Duration::from_secs(32));
        assert_eq!(backoff_delay(7), Duration::from_secs(64));
        assert_eq!(backoff_delay(8), Duration::from_secs(128));
        assert_eq!(backoff_delay(9), Duration::from_secs(256));
        assert_eq!(backoff_delay(10), BACKOFF_MAX);
        assert_eq!(backoff_delay(u32::MAX), BACKOFF_MAX);
    }

    #[test]
    fn retry_after_is_clamped_to_one_second_and_one_hour() {
        let header = |value: &str| HeaderValue::from_str(value).unwrap();
        let now = Timestamp::from_millis(0);
        assert_eq!(clamp_retry_after(None, now), Duration::from_secs(1));
        assert_eq!(
            clamp_retry_after(Some(&header("0")), now),
            Duration::from_secs(1)
        );
        assert_eq!(
            clamp_retry_after(Some(&header("7")), now),
            Duration::from_secs(7)
        );
        assert_eq!(
            clamp_retry_after(Some(&header("100000")), now),
            Duration::from_secs(3_600)
        );
        assert_eq!(
            clamp_retry_after(Some(&header("99999999999999999999999")), now),
            Duration::from_secs(3_600),
            "delta-seconds past u64 is past the cap"
        );
        assert_eq!(
            clamp_retry_after(Some(&header("not-a-number")), now),
            Duration::from_secs(60)
        );
    }

    #[test]
    fn retry_after_http_dates_are_read_against_the_clock() {
        let header = |value: &str| HeaderValue::from_str(value).unwrap();
        // Sun, 06 Nov 1994 08:49:37 GMT, in milliseconds since the epoch.
        let now = Timestamp::from_millis(784_111_777_000);
        assert_eq!(
            clamp_retry_after(Some(&header("Sun, 06 Nov 1994 08:50:07 GMT")), now),
            Duration::from_secs(30)
        );
        assert_eq!(
            clamp_retry_after(Some(&header("Sun, 06 Nov 1994 08:49:36 GMT")), now),
            Duration::from_secs(1)
        );
        // RFC 2822's obsolete forms are no IMF-fixdate (spec/04).
        for obsolete in [
            "Sun, 06 Nov 94 08:50:07 GMT",
            "Sun, 06 Nov 1994 08:50:07 EST",
            "Sun, 06 Nov 1994 08:50:07 +0000",
            "Sunday, 06-Nov-94 08:50:07 GMT",
            "Sun Nov  6 08:50:07 1994",
        ] {
            assert_eq!(
                clamp_retry_after(Some(&header(obsolete)), now),
                Duration::from_secs(60),
                "{obsolete}"
            );
        }
    }

    // Real time: the 2 s wait is the client's own.
    #[tokio::test]
    async fn the_send_loop_reads_an_http_date_against_the_clients_clock() {
        let server = FakeProtonServer::serve(Vec::new()).await.expect("serve");
        // 2026-12-07 12:00:00 UTC; the server asks for 2 s later.
        let now = Timestamp::from_millis(1_796_644_800_000);
        let config = Config::new(
            server.base_url(),
            "15.1",
            Trust::Roots(vec![cert_der()]),
            Arc::new(sb_test_support::FixedClock::new(now)),
        );
        let client = Client::new(config).expect("the test client configures");
        server.set_fault(Some(Fault::Once(Box::new(Fault::RateLimitUntil {
            status: 429,
            retry_after: "Mon, 07 Dec 2026 12:00:02 GMT".to_owned(),
        }))));
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let recorded = Arc::clone(&seen);
        client.set_backoff_observer(Some(Arc::new(move |kind, delay| {
            recorded
                .lock()
                .expect("the observed waits lock poisoned")
                .push((kind, delay));
        })));
        client.ping().await.expect("the retry succeeds");
        let seen = seen.lock().expect("the observed waits lock poisoned");
        assert_eq!(
            *seen,
            [(BackoffKind::RateLimit, Duration::from_secs(2))],
            "the date is read against the injected clock"
        );
    }

    #[tokio::test]
    async fn json_replies_are_bounded() {
        let server = FakeProtonServer::serve(Vec::new()).await.expect("serve");
        let client = test_client(&server);
        let oversized = (MAX_JSON_BYTES + 1) as usize;
        server.set_fault(Some(Fault::OnceAt {
            path: "/tests/ping".to_owned(),
            fault: Box::new(Fault::Oversized(oversized)),
        }));
        let answer = client
            .send(
                Method::GET,
                "/tests/ping",
                None,
                Priority::Interactive,
                None,
                &[],
            )
            .await
            .expect("the oversized reply answers");
        let read = read_response(answer).await;
        assert!(
            matches!(read, Err(ProtonError::JsonTooLarge)),
            "a JSON reply past its bound is refused: {read:?}"
        );

        client
            .ping()
            .await
            .expect("a JSON reply under the bound succeeds");
    }

    #[tokio::test(start_paused = true)]
    async fn background_slots_are_paced_to_four_per_second() {
        let client = Client::new(Config::new(
            "https://127.0.0.1:1",
            "15.1",
            Trust::Roots(vec![]),
            system_clock(),
        ))
        .expect("the client configures");
        let start = tokio::time::Instant::now();
        for _ in 0..4 {
            client.wait_background_slot().await;
        }
        let elapsed = start.elapsed();
        assert!(
            elapsed >= Duration::from_millis(750),
            "four background slots took {elapsed:?}"
        );
    }

    const KIB: u64 = 1024;
    const MIB: u64 = 1024 * KIB;
    const ATTACHMENT_LIMIT: u64 = 30 * MIB;

    /// A body that sends `frames` equal frames, one `every` apart, on
    /// the test's clock.
    struct Trickle {
        frames: u32,
        frame: Bytes,
        every: Duration,
        announced: Option<u64>,
        next: Pin<Box<tokio::time::Sleep>>,
    }

    impl Trickle {
        fn new(frames: u32, size: u64, every_secs: u64, announced: Option<u64>) -> Self {
            let every = Duration::from_secs(every_secs);
            Trickle {
                frames,
                frame: Bytes::from(vec![0; usize::try_from(size).expect("a test frame fits")]),
                every,
                announced,
                next: Box::pin(tokio::time::sleep(every)),
            }
        }
    }

    impl Body for Trickle {
        type Data = Bytes;
        type Error = std::io::Error;

        fn poll_frame(
            mut self: Pin<&mut Self>,
            context: &mut Context<'_>,
        ) -> Poll<Option<Result<hyper::body::Frame<Bytes>, Self::Error>>> {
            if self.frames == 0 {
                return Poll::Ready(None);
            }
            std::task::ready!(self.next.as_mut().poll(context));

            self.frames -= 1;
            let due = tokio::time::Instant::now() + self.every;
            self.next.as_mut().reset(due);
            Poll::Ready(Some(Ok(hyper::body::Frame::data(self.frame.clone()))))
        }

        fn size_hint(&self) -> hyper::body::SizeHint {
            self.announced
                .map(hyper::body::SizeHint::with_exact)
                .unwrap_or_default()
        }
    }

    /// A refusal on a download path is a JSON error: the JSON bound and
    /// the 30 s request deadline, not the download's; a success keeps
    /// the download's.
    #[tokio::test(start_paused = true)]
    async fn a_download_refusal_keeps_the_json_bound_and_deadline() {
        let limit = crate::mail::MAX_MESSAGE_BYTES;
        let frames = u32::try_from(MAX_JSON_BYTES / MIB).expect("a frame count") + 1;
        let read = collect_reply(
            StatusCode::UNPROCESSABLE_ENTITY,
            Trickle::new(frames, MIB, 0, None),
            limit,
        )
        .await;
        assert!(
            matches!(read, Err(ProtonError::JsonTooLarge)),
            "{:?}",
            read.as_ref().map(Vec::len)
        );

        let start = tokio::time::Instant::now();
        let read = collect_reply(
            StatusCode::TOO_MANY_REQUESTS,
            Trickle::new(100, 1, 20, Some(limit)),
            limit,
        )
        .await;
        assert!(matches!(read, Err(ProtonError::Timeout)), "{read:?}");
        assert_eq!(start.elapsed().as_secs(), 30);

        let bytes = collect_reply(StatusCode::OK, Trickle::new(frames, MIB, 0, None), limit)
            .await
            .expect("a success past the JSON bound is a download");
        assert_eq!(bytes.len() as u64, u64::from(frames) * MIB);
    }

    /// One data frame, then trailers.
    struct WithTrailers(u8);

    impl Body for WithTrailers {
        type Data = Bytes;
        type Error = std::io::Error;

        fn poll_frame(
            mut self: Pin<&mut Self>,
            _context: &mut Context<'_>,
        ) -> Poll<Option<Result<hyper::body::Frame<Bytes>, Self::Error>>> {
            self.0 += 1;
            Poll::Ready(match self.0 {
                1 => Some(Ok(hyper::body::Frame::data(Bytes::from_static(b"{}")))),
                2 => Some(Ok(hyper::body::Frame::trailers(hyper::HeaderMap::new()))),
                _ => None,
            })
        }
    }

    #[tokio::test]
    async fn trailers_end_a_body_without_failing_it() {
        let bytes = collect_json(WithTrailers(0)).await.expect("the data reads");
        assert_eq!(bytes, b"{}");
    }

    #[tokio::test(start_paused = true)]
    async fn a_message_body_outlasts_the_request_deadline() {
        let bytes = collect_message(Trickle::new(10, KIB, 10, None))
            .await
            .expect("100 s is within a body's 120 s");
        assert_eq!(bytes.len() as u64, 10 * KIB);
    }

    /// A message past its bound is refused as it grows, never
    /// truncated; one at the bound is read whole.
    #[tokio::test(start_paused = true)]
    async fn a_message_past_its_bound_is_too_large() {
        let limit = crate::mail::MAX_MESSAGE_BYTES;
        let frames = u32::try_from(limit / MIB).expect("a frame count");
        let bytes = collect_message(Trickle::new(frames, MIB, 0, None))
            .await
            .expect("a message at its bound");
        assert_eq!(bytes.len() as u64, limit);
        drop(bytes);
        let read = collect_message(Trickle::new(frames + 1, MIB, 0, None)).await;
        assert!(
            matches!(read, Err(ProtonError::DownloadTooLarge)),
            "{:?}",
            read.as_ref().map(Vec::len)
        );
    }

    #[tokio::test(start_paused = true)]
    async fn a_dribbled_download_ends_at_120_seconds() {
        let start = tokio::time::Instant::now();
        let read = collect_attachment(Trickle::new(100, 1, 25, None), ATTACHMENT_LIMIT).await;
        assert!(matches!(read, Err(ProtonError::Timeout)));
        assert_eq!(start.elapsed().as_secs(), 120);

        let start = tokio::time::Instant::now();
        let read = collect_message(Trickle::new(100, 1, 25, None)).await;
        assert!(matches!(read, Err(ProtonError::Timeout)));
        assert_eq!(start.elapsed().as_secs(), 120);
    }

    #[tokio::test(start_paused = true)]
    async fn received_bytes_move_the_deadline_later() {
        // 5 MiB by 150 s: past the base, inside its 161 s.
        let bytes = collect_message(Trickle::new(6, MIB, 25, None))
            .await
            .expect("a large body scales by what arrived");
        assert_eq!(bytes.len() as u64, 6 * MIB);
    }

    #[tokio::test(start_paused = true)]
    async fn an_announced_size_scales_the_deadline_up_to_30_mib() {
        for (announced, deadline) in [
            (MIB, 120),
            (MIB + 1, 121),
            (MIB + 100 * KIB, 121),
            (MIB + 100 * KIB + 1, 122),
            (30 * MIB, 417),
            (u64::MAX, 417),
        ] {
            let start = tokio::time::Instant::now();
            let body = Trickle::new(100, 1, 20, Some(announced));
            let read = collect_attachment(body, ATTACHMENT_LIMIT).await;
            assert!(matches!(read, Err(ProtonError::Timeout)), "{announced}");
            assert_eq!(start.elapsed().as_secs(), deadline, "{announced}");
        }
    }

    /// A message scales up to its own bound, not an attachment's, so
    /// 100 MiB fits at 100 KiB/s.
    #[tokio::test(start_paused = true)]
    async fn an_announced_message_scales_its_deadline_up_to_100_mib() {
        for (announced, deadline) in [
            (30 * MIB, 417),
            (31 * MIB, 428),
            (100 * MIB, 1_134),
            (u64::MAX, 1_134),
        ] {
            let start = tokio::time::Instant::now();
            let body = Trickle::new(100, 1, 20, Some(announced));
            let read = collect_message(body).await;
            assert!(matches!(read, Err(ProtonError::Timeout)), "{announced}");
            assert_eq!(start.elapsed().as_secs(), deadline, "{announced}");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_download_without_data_ends_after_30_seconds() {
        let start = tokio::time::Instant::now();
        let body = Trickle::new(1, KIB, 600, Some(30 * MIB));
        let read = collect_attachment(body, ATTACHMENT_LIMIT).await;
        assert!(matches!(read, Err(ProtonError::Timeout)));
        assert_eq!(start.elapsed().as_secs(), 30);
    }

    #[test]
    fn config_debug_and_user_agent_are_honest() {
        let config = Config::new(
            "https://127.0.0.1:1",
            "15.1",
            Trust::Platform,
            system_clock(),
        );
        let agent = config.user_agent();
        let expected = format!("Sweetbriar/{} (macOS 15.1)", env!("CARGO_PKG_VERSION"));
        assert_eq!(agent, expected);
        assert!(!format!("{config:?}").contains("RPGPVerifier"));
    }
}
