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
        let config = ClientConfig::builder()
            .with_platform_verifier()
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
        tokio::time::timeout(Duration::from_secs(90), async {
            let mut sender = match self.connection.take() {
                Some(mut sender) if !sender.is_closed() => {
                    sender.ready().await.map_err(|_| Error::Network)?;
                    sender
                }
                _ => self.connect().await?,
            };
            let response = sender
                .send_request(request)
                .await
                .map_err(|_| Error::Network)?;
            // A 202 is the entire acknowledgement. Never undo it because
            // the connection closed or an unexpected body followed.
            if expected_status == StatusCode::ACCEPTED {
                match response.status() {
                    StatusCode::ACCEPTED => return Ok(Zeroizing::new(Vec::new())),
                    StatusCode::BAD_REQUEST
                    | StatusCode::PAYLOAD_TOO_LARGE
                    | StatusCode::UNPROCESSABLE_ENTITY => return Err(Error::Rejected),
                    StatusCode::SERVICE_UNAVAILABLE => return Err(Error::Network),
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
                StatusCode::UNAUTHORIZED => return Err(Error::Unauthorized),
                StatusCode::FORBIDDEN => return Err(Error::Access),
                StatusCode::BAD_REQUEST if self.host == LOGIN => return Err(Error::Access),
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
                    let seconds = response
                        .headers()
                        .get("retry-after")
                        .and_then(|s| s.to_str().ok()?.parse::<u64>().ok())
                        .unwrap_or(60);
                    return Err(Error::Throttle(seconds.max(1)));
                }
                status if status.is_server_error() => return Err(Error::Network),
                _ => return Err(Error::Invalid),
            }
            let mut stream = Limited::new(response.into_body(), limit);
            let mut body = Zeroizing::new(Vec::new());
            while let Some(frame) = stream.frame().await {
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
                    body.extend_from_slice(&data);
                }
            }
            self.connection = Some(sender);
            Ok(body)
        })
        .await
        .map_err(|_| Error::Network)?
    }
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

/// The code of a refused request, or `None` when the body holds none.
async fn error_code(body: hyper::body::Incoming) -> Option<String> {
    let body = Limited::new(body, ERROR_LIMIT).collect().await.ok()?;
    let refusal: Refusal = serde_json::from_slice(&body.to_bytes()).ok()?;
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
                    ("503 Unavailable", Err(Error::Network)),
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

    #[test]
    fn response_limits_and_failures_do_not_leak_server_text_or_follow_redirects() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap();
        rt.block_on(async {
            const LOST: &str = r#"{"error":{"code":"SyncStateNotFound","message":"secret"}}"#;
            for (status, body, expected) in [
                ("302 Found", "secret", Error::Invalid),
                ("400 Bad Request", "secret", Error::Invalid),
                ("400 Bad Request", LOST, Error::Expired),
                ("403 Forbidden", "secret", Error::Access),
                (
                    "404 Not Found",
                    r#"{"error":{"code":"ErrorItemNotFound"}}"#,
                    Error::Missing,
                ),
                ("404 Not Found", LOST, Error::Expired),
                ("410 Gone", "secret", Error::Expired),
                ("429 Too Many Requests", "secret", Error::Throttle(78)),
                ("200 OK", "secret", Error::TooLarge),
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
                    ..Endpoint::new(GRAPH)
                };
                let request = Request::get("/").body(Full::default()).unwrap();
                assert_eq!(endpoint.send(request, 5).await.unwrap_err(), expected);
                responder.await.unwrap();
            }
        });
    }
}
