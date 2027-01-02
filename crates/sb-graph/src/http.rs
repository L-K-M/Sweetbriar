//! One HTTP/1.1 connection per origin. Never follow redirects or expose
//! server text, request URLs or headers in diagnostics.
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper::client::conn::http1::{SendRequest, handshake};
use hyper::{Request, StatusCode};
use hyper_util::rt::TokioIo;
use rustls::ClientConfig;
use rustls_platform_verifier::BuilderVerifierExt;
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use url::Url;
use zeroize::Zeroizing;

use crate::Error;

pub(super) const GRAPH: &str = "graph.microsoft.com";
pub(super) const LOGIN: &str = "login.microsoftonline.com";

const ERROR_LIMIT: usize = 64 * 1024;

/// How long connecting, the request and the answer's head may take.
const HEAD_TIMEOUT: Duration = Duration::from_secs(90);

/// How long an accepted body may go without data. It bounds each
/// wait, not the whole body: a message near the MIME limit on a slow
/// link needs minutes, and a short budget for the whole download would
/// cut it off on every sync, at the same message each time.
const READ_TIMEOUT: Duration = Duration::from_secs(30);

/// How long a whole body may take, so that a connection trickling
/// data holds no worker for a day. Generous for the size limit: the
/// 200 MiB a message may have arrive in this time on a link of about
/// 0.9 Mbit/s.
const BODY_TIMEOUT: Duration = Duration::from_secs(30 * 60);

#[cfg(feature = "test-seams")]
type Script = std::collections::VecDeque<(&'static str, Result<&'static str, Error>)>;

pub(super) struct Endpoint {
    #[cfg(feature = "test-seams")]
    pub(super) script: Option<Script>,
    host: &'static str,
    connection: Option<SendRequest<Full<Bytes>>>,
}

impl Endpoint {
    pub(super) fn new(host: &'static str) -> Self {
        Self {
            host,
            #[cfg(feature = "test-seams")]
            script: None,
            connection: None,
        }
    }

    async fn connect(&self) -> Result<SendRequest<Full<Bytes>>, Error> {
        let config = ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::aws_lc_rs::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .and_then(|builder| builder.with_platform_verifier())
        .map_err(|_| Error::Network)?
        .with_no_client_auth();
        let socket = TcpStream::connect((self.host, 443))
            .await
            .map_err(|_| Error::Network)?;
        let tls = TlsConnector::from(Arc::new(config))
            .connect(self.host.try_into().map_err(|_| Error::Invalid)?, socket)
            .await
            .map_err(|_| Error::Network)?;
        let (sender, driver) = handshake(TokioIo::new(tls))
            .await
            .map_err(|_| Error::Network)?;
        tokio::spawn(async move {
            let _ = driver.await;
        });
        Ok(sender)
    }

    pub(super) async fn send(
        &mut self,
        request: Request<Full<Bytes>>,
        limit: usize,
    ) -> Result<Zeroizing<Vec<u8>>, Error> {
        self.send_as(request, limit, StatusCode::OK).await
    }

    pub(super) async fn send_as(
        &mut self,
        request: Request<Full<Bytes>>,
        limit: usize,
        expected_status: StatusCode,
    ) -> Result<Zeroizing<Vec<u8>>, Error> {
        self.send_within(
            request,
            limit,
            expected_status,
            HEAD_TIMEOUT,
            READ_TIMEOUT,
            BODY_TIMEOUT,
        )
        .await
    }

    /// `head` bounds connecting, the request, the answer's status line
    /// and headers, and the small body of a refusal; `read` bounds the
    /// wait for each piece of an accepted body and `body` the whole of
    /// it.
    async fn send_within(
        &mut self,
        request: Request<Full<Bytes>>,
        limit: usize,
        expected_status: StatusCode,
        head: Duration,
        read: Duration,
        body: Duration,
    ) -> Result<Zeroizing<Vec<u8>>, Error> {
        #[cfg(feature = "test-seams")]
        if let Some(script) = self.script.as_mut() {
            let (expected, response) = script.pop_front().expect("unexpected Graph request");
            if request.method() == hyper::Method::GET {
                assert_eq!(request.uri(), expected);
            } else {
                let (parts, body) = request.into_parts();
                let data = body.collect().await.unwrap().to_bytes();
                assert_eq!(parts.headers["prefer"], r#"IdType="ImmutableId""#);
                if parts.uri == "/v1.0/me/sendMail" {
                    assert_eq!(parts.method, hyper::Method::POST);
                    assert_eq!(parts.headers["content-type"], "text/plain");
                    assert!(!data.is_empty());
                    assert_eq!(expected, "POST /v1.0/me/sendMail");
                    assert_eq!(expected_status, StatusCode::ACCEPTED);
                    return response.map(|s| Zeroizing::new(s.as_bytes().to_vec()));
                }
                assert_eq!(
                    format!(
                        "{} {} {}",
                        parts.method,
                        parts.uri,
                        String::from_utf8_lossy(&data)
                    ),
                    expected
                );
            }
            return response.map(|s| Zeroizing::new(s.as_bytes().to_vec()));
        }
        enum Answered {
            /// A 202 is the entire acknowledgement. Never undo it because
            /// the connection closed or an unexpected body followed.
            Accepted,
            /// A body to read.
            Body(
                SendRequest<Full<Bytes>>,
                hyper::Response<hyper::body::Incoming>,
            ),
        }
        let mut sent = false;
        let answered = tokio::time::timeout(head, async {
            let mut sender = match self.connection.take() {
                Some(mut sender) if !sender.is_closed() => {
                    sender
                        .ready()
                        .await
                        .map_err(|_| unsent_error(expected_status))?;
                    sender
                }
                _ => self
                    .connect()
                    .await
                    .map_err(|_| unsent_error(expected_status))?,
            };
            sent = true;
            let response = sender
                .send_request(request)
                .await
                .map_err(|_| Error::Network)?;
            if expected_status == StatusCode::ACCEPTED {
                match response.status() {
                    StatusCode::ACCEPTED => return Ok(Answered::Accepted),
                    StatusCode::BAD_REQUEST
                    | StatusCode::PAYLOAD_TOO_LARGE
                    | StatusCode::UNPROCESSABLE_ENTITY => return Err(Error::Rejected),
                    StatusCode::SERVICE_UNAVAILABLE => {
                        return Err(Error::ThrottleAfterSend(retry_after(response.headers())));
                    }
                    _ => {}
                }
            }
            match response.status() {
                status if status == expected_status => (),
                StatusCode::GONE => return Err(Error::Expired),
                StatusCode::NOT_FOUND => {
                    return Err(match error_code(response.into_body()).await.as_deref() {
                        Some(code) if lost_sync_state(code) => Error::Expired,
                        _ => Error::Missing,
                    });
                }
                StatusCode::BAD_REQUEST | StatusCode::UNAUTHORIZED if self.host == LOGIN => {
                    return Err(match refused_body(response.into_body()).await {
                        Some(refusal) if needs_administrator(&refusal) => Error::Administrator,
                        _ => Error::Access,
                    });
                }
                StatusCode::UNAUTHORIZED => return Err(Error::Unauthorized),
                StatusCode::FORBIDDEN => return Err(Error::Access),
                // Only the code tells an expired delta link from a
                // request Graph can't read.
                StatusCode::BAD_REQUEST
                | StatusCode::CONFLICT
                | StatusCode::PRECONDITION_FAILED => {
                    return Err(match error_code(response.into_body()).await.as_deref() {
                        Some(code) if lost_sync_state(code) => Error::Expired,
                        _ => Error::Invalid,
                    });
                }
                StatusCode::TOO_MANY_REQUESTS | StatusCode::SERVICE_UNAVAILABLE => {
                    return Err(Error::Throttle(retry_after(response.headers())));
                }
                status if status.is_server_error() => return Err(Error::Network),
                _ => return Err(Error::Invalid),
            }
            Ok(Answered::Body(sender, response))
        })
        .await
        .map_err(|_| {
            if sent {
                Error::Network
            } else {
                unsent_error(expected_status)
            }
        })??;
        let (sender, response) = match answered {
            Answered::Accepted => return Ok(Zeroizing::new(Vec::new())),
            Answered::Body(sender, response) => (sender, response),
        };
        let mut stream = Limited::new(response.into_body(), limit);
        let received = tokio::time::timeout(body, async {
            let mut received = Zeroizing::new(Vec::new());
            loop {
                let frame = tokio::time::timeout(read, stream.frame())
                    .await
                    .map_err(|_| Error::Network)?;
                let Some(frame) = frame else { break };
                if let Ok(data) = frame
                    .map_err(|e| {
                        if e.is::<http_body_util::LengthLimitError>() {
                            Error::TooLarge
                        } else {
                            Error::Network
                        }
                    })?
                    .into_data()
                {
                    received.extend_from_slice(&data);
                }
            }
            Ok(received)
        })
        .await
        .map_err(|_| Error::Network)??;
        self.connection = Some(sender);
        Ok(received)
    }
}

fn unsent_error(expected_status: StatusCode) -> Error {
    if expected_status == StatusCode::ACCEPTED {
        Error::NotSent
    } else {
        Error::Network
    }
}

fn retry_after(headers: &hyper::header::HeaderMap) -> u64 {
    headers
        .get("retry-after")
        .and_then(|s| s.to_str().ok()?.parse::<u64>().ok())
        .unwrap_or(60)
        .max(1)
}

/// Graph's documented error object. Its message is server text and is
/// never read.
#[derive(serde::Deserialize)]
struct Refusal {
    error: RefusalCode,
}

#[derive(serde::Deserialize)]
struct RefusalCode {
    code: String,
}

/// The sign-in service's error object, of which only the numeric codes are
/// read.
#[derive(serde::Deserialize)]
struct SignInRefusal {
    #[serde(default)]
    error_codes: Vec<u32>,
}

/// The sign-in codes (`AADSTS…`) that only an administrator can resolve: the
/// user isn't assigned to the app (50105), may not grant its permissions
/// (90093, 90094), has asked for approval (90095), or the app counts as
/// risky (900941).
const ADMINISTRATOR_CODES: [u32; 5] = [50105, 90093, 90094, 90095, 900_941];

fn needs_administrator(refusal: &SignInRefusal) -> bool {
    refusal
        .error_codes
        .iter()
        .any(|code| ADMINISTRATOR_CODES.contains(code))
}

/// The bounded error object of a refused request, or `None` when the body
/// holds none.
async fn refused_body<T: serde::de::DeserializeOwned>(body: hyper::body::Incoming) -> Option<T> {
    let body = Limited::new(body, ERROR_LIMIT).collect().await.ok()?;
    serde_json::from_slice(&body.to_bytes()).ok()
}

/// The code of a refused request, or `None` when the body holds none.
async fn error_code(body: hyper::body::Incoming) -> Option<String> {
    let refusal: Refusal = refused_body(body).await?;
    Some(refusal.error.code)
}

/// Whether Graph no longer knows a delta link, which it reports with
/// 410 or another 4xx and one of these codes.
fn lost_sync_state(code: &str) -> bool {
    ["syncStateNotFound", "syncStateInvalid", "resyncRequired"]
        .iter()
        .any(|known| code.eq_ignore_ascii_case(known))
}

pub(super) fn graph_url(raw: &str) -> Result<Url, Error> {
    let url = Url::parse(raw).map_err(|_| Error::Invalid)?;
    if raw.len() > 32768
        || url.scheme() != "https"
        || url.host_str() != Some(GRAPH)
        || url.port().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
        || !url.path().starts_with("/v1.0/")
    {
        return Err(Error::Invalid);
    }
    Ok(url)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[test]
    fn send_mail_accepts_only_202_and_does_not_retry_ambiguous_errors() {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap()
            .block_on(async {
                for (status, expected) in [
                    ("202 Accepted", Ok(())),
                    ("200 OK", Err(Error::Invalid)),
                    ("302 Found", Err(Error::Invalid)),
                    ("400 Bad Request", Err(Error::Rejected)),
                    ("401 Unauthorized", Err(Error::Unauthorized)),
                    ("403 Forbidden", Err(Error::Access)),
                    ("413 Payload Too Large", Err(Error::Rejected)),
                    ("429 Too Many Requests", Err(Error::Throttle(31))),
                    ("503 Unavailable", Err(Error::ThrottleAfterSend(31))),
                ] {
                    let (socket, mut server) = tokio::io::duplex(4096);
                    let (sender, driver) = handshake(TokioIo::new(socket)).await.unwrap();
                    tokio::spawn(driver);
                    let responder = tokio::spawn(async move {
                        let mut request = [0; 1024];
                        assert_ne!(server.read(&mut request).await.unwrap(), 0);
                        let reply = format!(
                            "HTTP/1.1 {status}\r\nRetry-After: 31\r\nContent-Length: 0\r\n\r\n"
                        );
                        server.write_all(reply.as_bytes()).await.unwrap();
                    });
                    let mut endpoint = Endpoint {
                        connection: Some(sender),
                        ..Endpoint::new(GRAPH)
                    };
                    let request = Request::post("/v1.0/me/sendMail")
                        .body(Full::default())
                        .unwrap();
                    assert_eq!(
                        endpoint
                            .send_as(request, 0, StatusCode::ACCEPTED)
                            .await
                            .map(|_| ()),
                        expected
                    );
                    responder.await.unwrap();
                }
            });
    }

    /// A body may outlast the head's budget so long as its bytes keep
    /// coming: a message near the MIME limit on a slow link is cut off
    /// otherwise, at the same message on every sync.
    #[test]
    fn a_slow_body_lands_while_its_bytes_keep_coming() {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .build()
            .unwrap()
            .block_on(async {
                let (socket, mut server) = tokio::io::duplex(4096);
                let (sender, driver) = handshake(TokioIo::new(socket)).await.unwrap();
                tokio::spawn(driver);
                let responder = tokio::spawn(async move {
                    let mut request = [0; 1024];
                    assert_ne!(server.read(&mut request).await.unwrap(), 0);
                    let head = b"HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\n";
                    server.write_all(head).await.unwrap();
                    for _ in 0..6 {
                        tokio::time::sleep(Duration::from_millis(40)).await;
                        server.write_all(b"ab").await.unwrap();
                    }
                });
                let mut endpoint = Endpoint {
                    connection: Some(sender),
                    ..Endpoint::new(GRAPH)
                };
                let request = Request::get("/").body(Full::default()).unwrap();
                // Six gaps of 40 ms outlast the head's 200 ms; none
                // reaches the read timeout.
                let body = endpoint
                    .send_within(
                        request,
                        100,
                        StatusCode::OK,
                        Duration::from_millis(200),
                        Duration::from_millis(100),
                        Duration::from_secs(1),
                    )
                    .await;
                assert_eq!(
                    body.as_deref().ok().map(|body| body.as_slice()),
                    Some(&b"abababababab"[..])
                );
                responder.await.unwrap();
            });
    }

    /// A body that falls silent fails once `read` passes without a
    /// byte, instead of waiting for the end of the message.
    #[test]
    fn a_body_that_falls_silent_fails_after_the_read_timeout() {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .build()
            .unwrap()
            .block_on(async {
                let (socket, mut server) = tokio::io::duplex(4096);
                let (sender, driver) = handshake(TokioIo::new(socket)).await.unwrap();
                tokio::spawn(driver);
                let responder = tokio::spawn(async move {
                    let mut request = [0; 1024];
                    assert_ne!(server.read(&mut request).await.unwrap(), 0);
                    let start = b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nab";
                    server.write_all(start).await.unwrap();
                    tokio::time::sleep(Duration::from_secs(3600)).await;
                });
                let mut endpoint = Endpoint {
                    connection: Some(sender),
                    ..Endpoint::new(GRAPH)
                };
                let request = Request::get("/").body(Full::default()).unwrap();
                let began = tokio::time::Instant::now();
                let read = Duration::from_millis(100);
                let body = endpoint
                    .send_within(
                        request,
                        100,
                        StatusCode::OK,
                        Duration::from_secs(1),
                        read,
                        Duration::from_secs(1),
                    )
                    .await;
                assert_eq!(body.as_ref().map(|_| ()), Err(&Error::Network));
                assert!(began.elapsed() >= read);
                responder.await.unwrap();
            });
    }

    /// Data that keeps trickling still ends within the whole body's
    /// budget, so a slow server holds no worker for a day.
    #[test]
    fn a_trickling_body_ends_within_the_whole_body_s_budget() {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .build()
            .unwrap()
            .block_on(async {
                let (socket, mut server) = tokio::io::duplex(4096);
                let (sender, driver) = handshake(TokioIo::new(socket)).await.unwrap();
                tokio::spawn(driver);
                let responder = tokio::spawn(async move {
                    let mut request = [0; 1024];
                    assert_ne!(server.read(&mut request).await.unwrap(), 0);
                    let head = b"HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n";
                    server.write_all(head).await.unwrap();
                    for _ in 0..12 {
                        tokio::time::sleep(Duration::from_millis(40)).await;
                        if server.write_all(b"ab").await.is_err() {
                            return;
                        }
                    }
                });
                let mut endpoint = Endpoint {
                    connection: Some(sender),
                    ..Endpoint::new(GRAPH)
                };
                let request = Request::get("/").body(Full::default()).unwrap();
                let began = tokio::time::Instant::now();
                let body = endpoint
                    .send_within(
                        request,
                        100,
                        StatusCode::OK,
                        Duration::from_secs(1),
                        Duration::from_millis(100),
                        Duration::from_millis(300),
                    )
                    .await;
                assert_eq!(body.as_ref().map(|_| ()), Err(&Error::Network));
                assert!(began.elapsed() >= Duration::from_millis(300));
                responder.await.unwrap();
            });
    }

    /// An answer whose head never comes fails within the head's budget.
    #[test]
    fn a_silent_answer_fails_within_the_heads_budget() {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .build()
            .unwrap()
            .block_on(async {
                let (socket, mut server) = tokio::io::duplex(4096);
                let (sender, driver) = handshake(TokioIo::new(socket)).await.unwrap();
                tokio::spawn(driver);
                let responder = tokio::spawn(async move {
                    let mut request = [0; 1024];
                    assert_ne!(server.read(&mut request).await.unwrap(), 0);
                    tokio::time::sleep(Duration::from_secs(3600)).await;
                });
                let mut endpoint = Endpoint {
                    connection: Some(sender),
                    ..Endpoint::new(GRAPH)
                };
                let request = Request::get("/").body(Full::default()).unwrap();
                let began = tokio::time::Instant::now();
                let head = Duration::from_millis(200);
                let body = endpoint
                    .send_within(
                        request,
                        100,
                        StatusCode::OK,
                        head,
                        Duration::from_secs(1),
                        Duration::from_secs(1),
                    )
                    .await;
                assert_eq!(body.as_ref().map(|_| ()), Err(&Error::Network));
                assert!(began.elapsed() >= head);
                responder.await.unwrap();
            });
    }

    #[test]
    fn a_connection_that_never_opens_is_not_sent() {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .enable_io()
            .build()
            .unwrap()
            .block_on(async {
                let mut endpoint = Endpoint::new("127.0.0.1");
                let request = Request::post("/v1.0/me/sendMail")
                    .body(Full::default())
                    .unwrap();
                assert_eq!(
                    endpoint
                        .send_as(request, 0, StatusCode::ACCEPTED)
                        .await
                        .map(|_| ()),
                    Err(Error::NotSent)
                );
            });
    }

    #[test]
    fn response_limits_and_failures_do_not_leak_server_text_or_follow_redirects() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap();
        rt.block_on(async {
            const LOST: &str = r#"{"error":{"code":"SyncStateNotFound","message":"secret"}}"#;
            const APPROVAL: &str = r#"{"error":"invalid_grant","error_codes":[90094],
                "error_description":"AADSTS90094: secret"}"#;
            const REVOKED: &str = r#"{"error":"invalid_grant","error_codes":[50173]}"#;
            for (host, status, body, expected) in [
                (GRAPH, "302 Found", "secret", Error::Invalid),
                (GRAPH, "400 Bad Request", "secret", Error::Invalid),
                (GRAPH, "400 Bad Request", LOST, Error::Expired),
                (GRAPH, "401 Unauthorized", APPROVAL, Error::Unauthorized),
                (GRAPH, "403 Forbidden", "secret", Error::Access),
                (
                    GRAPH,
                    "404 Not Found",
                    r#"{"error":{"code":"ErrorItemNotFound"}}"#,
                    Error::Missing,
                ),
                (GRAPH, "404 Not Found", LOST, Error::Expired),
                (GRAPH, "410 Gone", "secret", Error::Expired),
                (
                    GRAPH,
                    "429 Too Many Requests",
                    "secret",
                    Error::Throttle(78),
                ),
                (GRAPH, "200 OK", "secret", Error::TooLarge),
                (LOGIN, "400 Bad Request", APPROVAL, Error::Administrator),
                (LOGIN, "401 Unauthorized", APPROVAL, Error::Administrator),
                (LOGIN, "400 Bad Request", REVOKED, Error::Access),
                (LOGIN, "400 Bad Request", "secret", Error::Access),
            ] {
                let (socket, mut server) = tokio::io::duplex(4096);
                let (sender, driver) = handshake(TokioIo::new(socket)).await.unwrap();
                tokio::spawn(driver);
                let responder = tokio::spawn(async move {
                    let mut request = [0; 1024];
                    assert_ne!(server.read(&mut request).await.unwrap(), 0);
                    let response = format!(
                        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nRetry-After: 78\r\n\
                         Location: https://example.org/\r\n\r\n{body}",
                        body.len()
                    );
                    server.write_all(response.as_bytes()).await.unwrap();
                });
                let mut endpoint = Endpoint {
                    connection: Some(sender),
                    ..Endpoint::new(host)
                };
                let request = Request::get("/").body(Full::default()).unwrap();
                assert_eq!(endpoint.send(request, 5).await.unwrap_err(), expected);
                responder.await.unwrap();
            }
        });
    }
}
