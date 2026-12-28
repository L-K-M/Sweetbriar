//! `Connection`: the IMAP setup (spec/04 "Connections") and the
//! decoded setup exchanges over the strict gate. Setup order: greeting over
//! implicit TLS, CAPABILITY; LOGIN, or `AUTHENTICATE PLAIN` when the
//! server disables LOGIN and offers that; CAPABILITY unless the
//! tagged OK carried it; ID. No credential is sent before TLS. LOGOUT
//! is best effort.

mod reads;
pub use reads::{
    CopyReceipt, IdleEvent, MailboxContext, MailboxNotice, ReadObservation, SystemFlag,
};

use std::fmt;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;

use io_imap::types::auth::AuthMechanism;
use io_imap::types::command::CommandBody;
use io_imap::types::response::{Capability, Code, StatusKind};
use rustls::pki_types::ServerName;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use tokio_rustls::client::TlsStream;

use crate::error::{CertificateProblem, ImapError};
use crate::exchange::{self, Authentication, Reply};
use crate::gate::Gate;
use crate::secret::Password;
pub use crate::tls::Trust;
use crate::tls::{CertificatePin, observing_client_config, pinned_client_config};

/// Which peer addresses a connection may open.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostPolicy {
    /// Only the literal `127.0.0.1` (the Bridge preset, spec/10). `::1`
    /// is refused too: Bridge's certificate names only the IPv4
    /// address.
    LoopbackOnly,
    /// Any address. Generic IMAP later.
    Any,
}

/// The peer a connection opens to: an address, or a name a generic
/// server is reached by (spec/10 "Generic IMAP").
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Host {
    /// An IP address; the Bridge preset passes `127.0.0.1`.
    Ip(IpAddr),
    /// A DNS name, checked against the certificate by the platform
    /// verifier.
    Name(String),
}

impl fmt::Display for Host {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Ip(address) => write!(f, "{address}"),
            Self::Name(name) => write!(f, "{name}"),
        }
    }
}

/// Everything [`Connection::connect`] needs. The password is held by
/// [`Password`], which never prints or clones it.
#[derive(Debug)]
pub struct ConnectOptions {
    /// The peer. The Bridge preset passes `127.0.0.1`.
    pub host: Host,
    /// The peer port.
    pub port: u16,
    /// The address policy, checked before any socket opens.
    pub host_policy: HostPolicy,
    /// How the server's certificate is trusted (spec/10).
    pub trust: Trust,
    /// The account's IMAP user name.
    pub user: String,
    /// The account's IMAP password.
    pub password: Password,
}

impl fmt::Display for ConnectOptions {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "IMAP connection to {}:{}", self.host, self.port)
    }
}

/// A connected, authenticated IMAP session. The setup is complete when
/// `connect` returns; [`Connection::capability`] and later read
/// operations run over the same strict gate.
pub struct Connection {
    host: Host,
    port: u16,
    wire: Option<Wire>,
    gate: Gate,
    capabilities: Vec<Capability<'static>>,
    selection: Option<MailboxContext>,
    /// The selection reported `EXISTS 0` and nothing has changed since.
    known_empty: bool,
    pending_notices: Vec<MailboxNotice>,
}

impl fmt::Debug for Connection {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Connection")
            .field("host", &self.host)
            .field("port", &self.port)
            .field("closed", &self.wire.is_none())
            .field("capabilities", &self.capabilities)
            .finish()
    }
}

impl fmt::Display for Connection {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "IMAP connection to {}:{}", self.host, self.port)
    }
}

pub(crate) type Wire = TlsStream<TcpStream>;

impl Connection {
    /// Opens the connection, checks the host policy, and runs the
    /// setup. The host policy is checked before any socket opens.
    pub async fn connect(options: ConnectOptions) -> Result<Self, ImapError> {
        let tcp = open_socket(&options.host, options.port, options.host_policy).await?;
        let wire = connect_tls(tcp, options.trust, &options.host).await?;
        let mut connection = Self {
            host: options.host.clone(),
            port: options.port,
            wire: Some(wire),
            gate: Gate::new(),
            capabilities: Vec::new(),
            selection: None,
            known_empty: false,
            pending_notices: Vec::new(),
        };
        connection.setup(&options).await?;
        Ok(connection)
    }

    /// Opens the connection, checks the host policy, and runs the
    /// STARTTLS setup: greeting and pre-TLS CAPABILITY in cleartext,
    /// a checked STARTTLS command, a refusal of any buffered trailing
    /// plaintext, then the pinned TLS handshake and the authenticated
    /// setup. No credential is sent before TLS, and no second greeting
    /// is read after the upgrade.
    pub async fn connect_starttls(options: ConnectOptions) -> Result<Self, ImapError> {
        // The plain socket is owned by this future: an error or a
        // cancel at any await drops it, so no half-open peer is left
        // holding a command.
        let mut tcp = open_socket(&options.host, options.port, options.host_policy).await?;
        let mut gate = Gate::new();
        starttls_prelude(&mut gate, &mut tcp).await?;

        let wire = connect_tls(tcp, options.trust, &options.host).await?;
        let mut connection = Self {
            host: options.host.clone(),
            port: options.port,
            wire: Some(wire),
            gate,
            capabilities: Vec::new(),
            selection: None,
            known_empty: false,
            pending_notices: Vec::new(),
        };
        connection
            .setup_authenticated(&options, Authentication::Required)
            .await?;
        Ok(connection)
    }

    async fn setup(&mut self, options: &ConnectOptions) -> Result<(), ImapError> {
        let authentication = self.greeting().await?;
        self.setup_authenticated(options, authentication).await
    }

    /// The setup after the greeting (implicit TLS) or after the
    /// upgrade (STARTTLS): refresh capabilities, sign in, refresh again
    /// unless the tagged OK carried capabilities, then ID. A server that
    /// still disables LOGIN is refused unless it offers `AUTH=PLAIN`. No
    /// second greeting is read.
    async fn setup_authenticated(
        &mut self,
        options: &ConnectOptions,
        authentication: Authentication,
    ) -> Result<(), ImapError> {
        self.capabilities = self.capability().await?;
        if authentication == Authentication::Required {
            let reply = if !advertises(&self.capabilities, |cap| {
                matches!(cap, Capability::LoginDisabled)
            }) {
                self.login(&options.user, &options.password).await?
            } else if advertises(&self.capabilities, |cap| {
                matches!(cap, Capability::Auth(AuthMechanism::Plain))
            }) {
                self.authenticate_plain(&options.user, &options.password)
                    .await?
            } else {
                return Err(ImapError::LoginDisabled);
            };

            // The sign-in's tagged OK may carry the capabilities; only a
            // round-trip is skipped when it did (spec/04).
            let login_capabilities = signed_in(reply)?;
            self.capabilities = if login_capabilities.is_empty() {
                self.capability().await?
            } else {
                login_capabilities
            };
        }
        self.id().await?;
        if self.wire.is_none() {
            return Err(ImapError::Closed);
        }
        Ok(())
    }

    async fn greeting(&mut self) -> Result<Authentication, ImapError> {
        let mut wire = self.wire.take().ok_or(ImapError::Closed)?;
        let authentication = exchange::greeting(&mut self.gate, &mut wire).await?;
        if self.gate.reusable() {
            self.wire = Some(wire);
        }
        Ok(authentication)
    }

    /// Refresh capabilities. While selected, epoch changes fail closed
    /// and reconciliation notices are retained for the next read.
    pub async fn capability(&mut self) -> Result<Vec<Capability<'static>>, ImapError> {
        let capabilities = if self.selection.is_some() {
            self.selected_capability().await?
        } else {
            let mut wire = self.wire.take().ok_or(ImapError::Closed)?;
            let outcome = exchange::capability(&mut self.gate, &mut wire).await?;
            if outcome.reusable {
                self.wire = Some(wire);
            }
            outcome.result
        };
        self.capabilities = capabilities.clone();
        Ok(capabilities)
    }

    async fn login(&mut self, user: &str, password: &Password) -> Result<Reply, ImapError> {
        let body = CommandBody::login(user.to_string(), password.as_str().to_string())
            .map_err(|_| ImapError::command("LOGIN", "invalid credentials"))?;
        self.run_setup(body, "LOGIN").await
    }

    /// The sign-in for a server that disables `LOGIN` though the wire is
    /// encrypted, and offers `AUTH=PLAIN` instead.
    async fn authenticate_plain(
        &mut self,
        user: &str,
        password: &Password,
    ) -> Result<Reply, ImapError> {
        let mut wire = self.wire.take().ok_or(ImapError::Closed)?;
        let outcome =
            exchange::authenticate_plain(&mut self.gate, &mut wire, user, password.as_str())
                .await?;
        if outcome.reusable && outcome.result.succeeded() {
            self.wire = Some(wire);
        }
        Ok(outcome.result)
    }

    /// `ID` (RFC 2971, spec/04), sent only to a server that advertises
    /// it. It only identifies the client, so a refusal keeps a session
    /// that is still in step; a BYE or a broken exchange still ends it.
    async fn id(&mut self) -> Result<(), ImapError> {
        if !advertises(&self.capabilities, |cap| matches!(cap, Capability::Id)) {
            return Ok(());
        }
        let parameters = vec![
            (
                "name".try_into().expect("id atom"),
                "Sweetbriar".try_into().expect("id value"),
            ),
            (
                "version".try_into().expect("id atom"),
                env!("CARGO_PKG_VERSION").try_into().expect("id value"),
            ),
        ];
        let mut wire = self.wire.take().ok_or(ImapError::Closed)?;
        let outcome = exchange::run(
            &mut self.gate,
            &mut wire,
            CommandBody::Id {
                parameters: Some(parameters),
            },
            "ID",
            |_| Ok(()),
        )
        .await?;
        if outcome.reusable && matches!(outcome.result, Reply::Tagged(_)) {
            self.wire = Some(wire);
        }
        Ok(())
    }

    /// `LOGOUT`, best effort (the M2.1b decision): a valid BYE is
    /// sufficient even when the peer closes before its tagged reply.
    pub async fn logout(&mut self) -> Result<(), ImapError> {
        let result = self.run_setup(CommandBody::Logout, "LOGOUT").await;
        self.wire = None;
        match result? {
            Reply::Bye => Ok(()),
            _ => Err(ImapError::command("LOGOUT", "server did not report BYE")),
        }
    }

    /// The capabilities from the last refresh.
    pub fn capabilities(&self) -> &[Capability<'static>] {
        &self.capabilities
    }

    async fn run_setup(
        &mut self,
        body: CommandBody<'static>,
        operation: &'static str,
    ) -> Result<Reply, ImapError> {
        // This future owns the socket across all writes and reads. Errors
        // and cancellation cannot leave a reply for a following command.
        let mut wire = self.wire.take().ok_or(ImapError::Closed)?;
        let outcome = exchange::run(&mut self.gate, &mut wire, body, operation, |_| Ok(())).await?;
        if outcome.result.succeeded() && outcome.reusable {
            self.wire = Some(wire);
        }
        Ok(outcome.result)
    }
}

pub(crate) async fn write_command(
    wire: &mut (impl AsyncWrite + Unpin),
    bytes: &[u8],
) -> std::io::Result<()> {
    wire.write_all(bytes).await?;
    wire.flush().await
}

/// spec/10's fingerprint fallback over implicit TLS: the pin of the
/// leaf the endpoint presents, read in a handshake this side always
/// refuses. No session is established and nothing is sent, so no
/// credential is involved. The host policy is checked before any
/// socket opens. The pin is for the user to confirm, never to trust on
/// its own.
pub async fn presented_certificate(
    host: &Host,
    port: u16,
    host_policy: HostPolicy,
) -> Result<CertificatePin, ImapError> {
    let tcp = open_socket(host, port, host_policy).await?;
    observe_tls(tcp, host).await
}

/// [`presented_certificate`] over STARTTLS: the cleartext greeting,
/// CAPABILITY and STARTTLS run with the same checks as
/// [`Connection::connect_starttls`] (a missing STARTTLS, a refusal and
/// injected plaintext all fail), then the refused handshake.
pub async fn presented_certificate_starttls(
    host: &Host,
    port: u16,
    host_policy: HostPolicy,
) -> Result<CertificatePin, ImapError> {
    let mut tcp = open_socket(host, port, host_policy).await?;
    let mut gate = Gate::new();
    starttls_prelude(&mut gate, &mut tcp).await?;
    observe_tls(tcp, host).await
}

/// Check the host policy, then open the plain socket under the connect
/// deadline. No socket opens for a refused address.
async fn open_socket(
    host: &Host,
    port: u16,
    host_policy: HostPolicy,
) -> Result<TcpStream, ImapError> {
    if host_policy == HostPolicy::LoopbackOnly && *host != Host::Ip(IpAddr::V4(Ipv4Addr::LOCALHOST))
    {
        return Err(ImapError::NotLoopback);
    }
    crate::timeout::command("connect", async {
        let addresses: Vec<SocketAddr> = match host {
            Host::Ip(address) => vec![SocketAddr::new(*address, port)],
            // Resolved apart from the connect, so a name that resolves
            // to nothing is told from a server that does not answer.
            Host::Name(name) => tokio::net::lookup_host((name.as_str(), port))
                .await
                .map_err(|_| ImapError::HostNotFound)?
                .collect(),
        };
        if addresses.is_empty() {
            return Err(ImapError::HostNotFound);
        }
        TcpStream::connect(addresses.as_slice())
            .await
            .map_err(ImapError::from_io)
    })
    .await
}

/// The STARTTLS cleartext prelude (spec/04): the greeting must ask for
/// authentication, the pre-TLS CAPABILITY must advertise STARTTLS, and
/// the checked STARTTLS must leave no trailing plaintext.
async fn starttls_prelude(gate: &mut Gate, tcp: &mut TcpStream) -> Result<(), ImapError> {
    if exchange::greeting(gate, tcp).await? != Authentication::Required {
        return Err(ImapError::StartTlsRefused);
    }
    let pre_tls = exchange::capability(gate, tcp).await?;
    if gate.poisoned() {
        return Err(ImapError::Malformed);
    }
    if !pre_tls.reusable {
        return Err(ImapError::Closed);
    }
    if !advertises(&pre_tls.result, |cap| matches!(cap, Capability::StartTls)) {
        return Err(ImapError::StartTlsMissing);
    }
    request_starttls(gate, tcp).await
}

/// Exactly one matched completion authorizes TLS, and every byte already
/// received after it remains plaintext and prevents the upgrade.
async fn request_starttls(
    gate: &mut Gate,
    wire: &mut (impl AsyncRead + AsyncWrite + Unpin),
) -> Result<(), ImapError> {
    let outcome =
        match exchange::run(gate, wire, CommandBody::StartTLS, "STARTTLS", |_| Ok(())).await {
            Err(ImapError::UnexpectedCompletion) => return Err(ImapError::StartTlsRefused),
            other => other?,
        };
    if !outcome.result.succeeded() {
        return Err(ImapError::StartTlsRefused);
    }
    if gate.poisoned() {
        return Err(ImapError::Malformed);
    }
    if gate.has_plaintext_residual() {
        return Err(ImapError::StartTlsInjection);
    }
    Ok(())
}

/// The capabilities a sign-in's tagged OK carried, if any.
fn signed_in(reply: Reply) -> Result<Vec<Capability<'static>>, ImapError> {
    match reply {
        Reply::Tagged(reply) if reply.body.kind == StatusKind::Ok => match reply.body.code {
            Some(Code::Capability(values)) => Ok(values.into_inner()),
            _ => Ok(Vec::new()),
        },
        // Only a tagged NO refuses the credentials. A BYE ends the
        // session before the sign-in is answered (a busy or closing
        // server) and BAD is a protocol fault: neither says the password
        // is wrong, so neither may ask the user for another one.
        Reply::Tagged(reply) if reply.body.kind == StatusKind::No => Err(ImapError::LoginRefused),
        Reply::Bye => Err(ImapError::Closed),
        _ => Err(ImapError::command(
            "LOGIN",
            "the server did not accept the command",
        )),
    }
}

fn advertises(
    capabilities: &[Capability<'static>],
    wanted: impl Fn(&Capability<'_>) -> bool,
) -> bool {
    capabilities.iter().any(wanted)
}

async fn connect_tls(tcp: TcpStream, trust: Trust, host: &Host) -> Result<Wire, ImapError> {
    let verifier = match trust {
        Trust::Platform => Verifier::Platform,
        Trust::Pinned(_) | Trust::Observe => Verifier::Pin,
    };
    let (config, presented) = match trust {
        Trust::Pinned(pin) => pinned_client_config(pin),
        Trust::Observe => observing_client_config(),
        Trust::Platform => (
            crate::tls::platform_client_config(),
            Arc::new(std::sync::Mutex::new(None)),
        ),
    };
    let server = ServerName::try_from(host.to_string())
        .map_err(|_| ImapError::command("TLS", "invalid server name"))?;
    crate::timeout::command("TLS", async {
        match TlsConnector::from(config).connect(server, tcp).await {
            Ok(tls) => Ok(tls),
            Err(err) => {
                let presented = presented.lock().expect("verifier mutex").take();
                Err(handshake_error(err, presented, verifier))
            }
        }
    })
    .await
}

/// Who verified the server's certificate in a handshake.
#[derive(Clone, Copy)]
enum Verifier {
    /// The platform's trust store: a generic server (spec/10).
    Platform,
    /// A pin, or the observing verifier that records one.
    Pin,
}

/// What a failed handshake means. A refused pin names the certificate
/// presented. The platform verifier's refusal arrives wrapped in the
/// I/O error, and setup has to tell it from a dropped connection to
/// say what is wrong (spec/10). A pinned leaf that fails its own
/// validity check (a wrong clock, say) is no platform verdict: the pin
/// is that account's trust, so it stays the transport error the worker
/// retries rather than a pause for an untrusted server.
fn handshake_error(
    err: std::io::Error,
    presented: Option<CertificatePin>,
    verifier: Verifier,
) -> ImapError {
    if let Some(presented) = presented {
        return ImapError::PinMismatch {
            presented_sha256: presented.hex(),
        };
    }
    if let Verifier::Platform = verifier
        && let Some(problem) = certificate_problem(&err)
    {
        return ImapError::CertificateRejected { problem };
    }
    ImapError::from_io(err)
}

/// The certificate refusal a failed handshake carries, if it is one.
fn certificate_problem(err: &std::io::Error) -> Option<CertificateProblem> {
    match err.get_ref()?.downcast_ref::<rustls::Error>()? {
        rustls::Error::InvalidCertificate(error) => Some(CertificateProblem::of(error)),
        _ => None,
    }
}

/// A handshake the observing verifier always refuses: its recorded pin
/// is the answer. A handshake that fails before a certificate arrives
/// is the transport's error.
async fn observe_tls(tcp: TcpStream, host: &Host) -> Result<CertificatePin, ImapError> {
    let (config, presented) = observing_client_config();
    let server = ServerName::try_from(host.to_string())
        .map_err(|_| ImapError::command("TLS", "invalid server name"))?;
    crate::timeout::command("TLS", async {
        let refused = TlsConnector::from(config).connect(server, tcp).await;
        if let Some(pin) = presented.lock().expect("verifier mutex").take() {
            return Ok(pin);
        }
        match refused {
            Err(err) => Err(ImapError::from_io(err)),
            // The observing verifier refuses every certificate, so a
            // completed handshake cannot happen; treat it as a fault.
            Ok(_) => Err(ImapError::command(
                "TLS",
                "the observing handshake unexpectedly completed",
            )),
        }
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::BufWriter;

    fn invalid_certificate(error: rustls::CertificateError) -> std::io::Error {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            rustls::Error::InvalidCertificate(error),
        )
    }

    /// Only the platform verifier's refusal is a certificate rejection;
    /// a pinned leaf past its dates stays the retried transport error.
    #[test]
    fn only_the_platform_verifier_rejects_a_certificate() {
        let expired = || invalid_certificate(rustls::CertificateError::Expired);
        assert!(matches!(
            handshake_error(expired(), None, Verifier::Platform),
            ImapError::CertificateRejected {
                problem: CertificateProblem::Expired
            }
        ));
        let pinned = handshake_error(expired(), None, Verifier::Pin);
        assert!(
            !matches!(pinned, ImapError::CertificateRejected { .. }),
            "{pinned:?}"
        );
        let wrong_pin = handshake_error(
            invalid_certificate(rustls::CertificateError::UnknownIssuer),
            Some(CertificatePin::from_bytes([7; 32])),
            Verifier::Pin,
        );
        assert!(matches!(wrong_pin, ImapError::PinMismatch { .. }));
    }

    #[tokio::test]
    async fn command_is_flushed_before_return() {
        let (client, _server) = tokio::io::duplex(64);
        let mut wire = BufWriter::new(client);
        write_command(&mut wire, b"A1 CAPABILITY\r\n")
            .await
            .unwrap();
        assert!(wire.buffer().is_empty(), "command remains buffered");
    }
}
