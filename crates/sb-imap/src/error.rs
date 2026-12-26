//! `ImapError`: the typed failures [`Connection`](crate::Connection)
//! reports. Callers classify the variant, never the formatted text.

use std::fmt;
use std::io;

use io_imap::rfc2971::id::ImapServerIdError;
use io_imap::rfc3501::capability::ImapCapabilityGetError;
use io_imap::rfc3501::greeting::ImapGreetingGetError;
use io_imap::rfc3501::login::ImapLoginError;
use io_imap::rfc3501::logout::ImapLogoutError;

/// A connection or command failure. No variant carries a credential.
#[derive(Debug)]
pub enum ImapError {
    /// The presented leaf's SHA-256 differs from the pin;
    /// `presented_sha256` is the presented hash in hex, so setup can
    /// show it (spec/10).
    PinMismatch { presented_sha256: String },
    /// The platform verifier rejected the server's certificate
    /// (spec/10 "Generic IMAP"). Never accepted silently and never
    /// retried: nothing changes until the server's certificate does.
    CertificateRejected { problem: CertificateProblem },
    /// The host policy refused the address before any socket opened.
    NotLoopback,
    /// The host name resolved to no address: mistyped, or no network
    /// to resolve it on.
    HostNotFound,
    /// The server advertised `LOGINDISABLED`.
    LoginDisabled,
    /// The server did not advertise STARTTLS in its pre-TLS
    /// capabilities, so no upgrade is possible (spec/04).
    StartTlsMissing,
    /// STARTTLS was refused: a NO, BAD or BYE status, a continuation
    /// request, or a tagged reply whose tag did not match the command.
    StartTlsRefused,
    /// Plaintext was already buffered past the STARTTLS tagged OK (in
    /// the gate or the command fragmentizer), so the upgrade is
    /// refused rather than letting those bytes cross into TLS
    /// (RFC 3501 §6.2.1).
    StartTlsInjection,
    /// The server refused LOGIN (NO, BAD or BYE).
    LoginRefused,
    /// The strict gate found an undecodable response. The connection
    /// is closed and unusable; nothing after the fault was delivered.
    Malformed,
    /// One response exceeded the metadata frame budget. The failed
    /// exchange closes; callers may choose a smaller or bounded request.
    FrameBudgetExceeded,
    /// A body exceeded the decimal message budget, by announcement or
    /// decoded quoted bytes. No completed body is returned.
    BodyBudgetExceeded { bytes: u64, limit: u64 },
    /// Individually valid frames exceeded one metadata command's total
    /// response budget. No partial observation is returned.
    ResponseBudgetExceeded {
        /// The metadata command whose response exceeded its budget.
        operation: &'static str,
    },
    /// A tagged completion did not belong to the command being run,
    /// or was buffered outside an exchange. The session is closed.
    UnexpectedCompletion,
    /// Selecting again needs a fresh connection because the server did not
    /// advertise UNSELECT. No CLOSE or EXPUNGE fallback is permitted.
    FreshConnectionRequired,
    /// A UID read requires an established read-only selection. This local
    /// precondition failure does not close an authenticated connection.
    NotSelected,
    /// The authenticated capabilities did not advertise IDLE. No command was sent.
    IdleUnavailable,
    /// The server contradicted the selected epoch or reported that the
    /// selection closed. The session is closed; select again after reconnecting.
    SelectionInvalidated,
    /// The connection is closed; no further command can run.
    Closed,
    /// The operation exceeded its deadline. The owned session is closed;
    /// callers must open a fresh connection before trying another command.
    TimedOut {
        /// Static operation name; never server text or message content.
        operation: &'static str,
    },
    /// An I/O failure, with its native kind.
    Io {
        /// The native kind of the failure.
        kind: io::ErrorKind,
        /// The failing operation's message.
        message: String,
    },
    /// The server answered a mutation or STATUS with a tagged NO: it
    /// changed nothing, and the session stays usable.
    Refused {
        /// The command that was refused.
        operation: &'static str,
        /// Whether its response code says that asking again won't help
        /// (spec/04 "Intents and the mutation matrix").
        lasting: bool,
    },
    /// A command exchange failed; `message` is the typed cause's text.
    Command {
        /// The command that failed.
        operation: &'static str,
        /// The failure's text, for diagnostics.
        message: String,
    },
}

/// Why the platform verifier rejected a certificate, in the words a
/// person fixing the server needs; the verifier's own text is not kept.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CertificateProblem {
    /// No trusted authority issued it, as for a self-signed one.
    UnknownIssuer,
    /// It names a different host than the one connected to.
    NameMismatch,
    /// Its validity period has ended.
    Expired,
    /// Its validity period has not begun.
    NotYetValid,
    /// Its issuer revoked it.
    Revoked,
    /// Any other refusal: a bad signature, an unsupported algorithm, an
    /// unreadable certificate.
    Other,
}

impl CertificateProblem {
    /// The problem a rustls verifier error names.
    pub(crate) fn of(error: &rustls::CertificateError) -> Self {
        use rustls::CertificateError as E;
        match error {
            E::UnknownIssuer => Self::UnknownIssuer,
            E::NotValidForName | E::NotValidForNameContext { .. } => Self::NameMismatch,
            E::Expired | E::ExpiredContext { .. } => Self::Expired,
            E::NotValidYet | E::NotValidYetContext { .. } => Self::NotYetValid,
            E::Revoked => Self::Revoked,
            E::Other(other) => Self::of_apple_trust(&other.to_string()),
            _ => Self::Other,
        }
    }

    /// The platform verifier on macOS maps only a few of the Security
    /// framework's trust results to rustls' reasons; any other one
    /// arrives as `Other` with the framework's description and its
    /// OSStatus last ("…: -67818"), which still names an expired or
    /// not-yet-valid certificate.
    fn of_apple_trust(text: &str) -> Self {
        /// `errSecCertificateExpired` and `errSecCertificateNotValidYet`.
        const EXPIRED: &str = "-67818";
        const NOT_VALID_YET: &str = "-67819";
        match text.rsplit(": ").next() {
            Some(EXPIRED) => Self::Expired,
            Some(NOT_VALID_YET) => Self::NotYetValid,
            _ => Self::Other,
        }
    }
}

impl fmt::Display for CertificateProblem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::UnknownIssuer => "no trusted authority issued it",
            Self::NameMismatch => "it was issued for a different server name",
            Self::Expired => "it has expired",
            Self::NotYetValid => "it is not valid yet",
            Self::Revoked => "it has been revoked",
            Self::Other => "it could not be verified",
        })
    }
}

impl ImapError {
    pub fn command(operation: &'static str, message: impl fmt::Display) -> Self {
        Self::Command {
            operation,
            message: message.to_string(),
        }
    }

    pub(crate) fn from_io(err: io::Error) -> Self {
        Self::Io {
            kind: err.kind(),
            message: err.to_string(),
        }
    }
}

impl fmt::Display for ImapError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::PinMismatch { presented_sha256 } => {
                write!(f, "pin mismatch {presented_sha256}")
            }
            Self::CertificateRejected { problem } => {
                write!(f, "the server's certificate was rejected: {problem}")
            }
            Self::NotLoopback => f.write_str("the host policy allows only the literal 127.0.0.1"),
            Self::HostNotFound => f.write_str("the host name resolved to no address"),
            Self::LoginDisabled => f.write_str("the server advertises LOGINDISABLED"),
            Self::LoginRefused => f.write_str("the server refused LOGIN"),
            Self::StartTlsMissing => f.write_str("the server does not advertise STARTTLS"),
            Self::StartTlsRefused => f.write_str("the server refused STARTTLS"),
            Self::StartTlsInjection => {
                f.write_str("plaintext followed the STARTTLS response; refusing the upgrade")
            }
            Self::Malformed => write!(f, "an undecodable response closed the connection"),
            Self::FrameBudgetExceeded => {
                f.write_str("an IMAP response exceeded the metadata frame budget")
            }
            Self::BodyBudgetExceeded { bytes, limit } => {
                write!(
                    f,
                    "an IMAP body of {bytes} bytes exceeded the {limit}-byte message budget"
                )
            }
            Self::ResponseBudgetExceeded { operation } => {
                write!(f, "IMAP {operation} exceeded the metadata response budget")
            }
            Self::UnexpectedCompletion => {
                f.write_str("an unexpected command completion closed the connection")
            }
            Self::FreshConnectionRequired => {
                f.write_str("open a fresh connection before selecting again")
            }
            Self::IdleUnavailable => f.write_str("the server does not advertise IDLE"),
            Self::NotSelected => f.write_str("establish a read-only selection before reading UIDs"),
            Self::SelectionInvalidated => f.write_str("the established mailbox selection changed"),
            Self::Closed => f.write_str("the IMAP connection is closed"),
            Self::TimedOut { operation } => write!(f, "IMAP {operation} timed out"),
            Self::Io { kind, message } => write!(f, "IMAP I/O error ({kind:?}): {message}"),
            Self::Refused { operation, .. } => write!(f, "the server refused {operation}"),
            Self::Command { operation, message } => {
                write!(f, "IMAP {operation} failed: {message}")
            }
        }
    }
}

impl std::error::Error for ImapError {}

impl From<ImapGreetingGetError> for ImapError {
    fn from(_err: ImapGreetingGetError) -> Self {
        Self::command("greeting", "server exchange failed")
    }
}

impl From<ImapCapabilityGetError> for ImapError {
    fn from(_err: ImapCapabilityGetError) -> Self {
        Self::command("CAPABILITY", "server exchange failed")
    }
}

impl From<ImapLoginError> for ImapError {
    fn from(err: ImapLoginError) -> Self {
        match err {
            ImapLoginError::No(_) | ImapLoginError::Bad(_) | ImapLoginError::Bye(_) => {
                Self::LoginRefused
            }
            _ => Self::command("LOGIN", "server exchange failed"),
        }
    }
}

impl From<ImapServerIdError> for ImapError {
    fn from(_err: ImapServerIdError) -> Self {
        Self::command("ID", "server exchange failed")
    }
}

impl From<ImapLogoutError> for ImapError {
    fn from(_err: ImapLogoutError) -> Self {
        Self::command("LOGOUT", "server exchange failed")
    }
}

#[cfg(test)]
mod tests;
