//! The generic IMAP probe's refusals (spec/07 "Generic IMAP account
//! setup"): what the user can fix names its field, a server that does
//! not answer is told from one that answers badly, and no message
//! speaks of Bridge.

use std::io::ErrorKind;

use sb_imap::CertificateProblem;

use super::*;

fn field_of(error: ImapError) -> Option<(&'static str, String)> {
    match classify_imap_probe(error) {
        BridgeAccountError::InvalidInput { field, message } => Some((field, message)),
        _ => None,
    }
}

#[test]
fn refusals_the_user_can_fix_name_their_field() {
    let cases = [
        (
            ImapError::LoginRefused,
            "password",
            "refused this username or password",
        ),
        (
            ImapError::StartTlsMissing,
            "imap_security",
            "does not offer STARTTLS",
        ),
        // A mistyped name and a resolver with no network fail alike.
        (
            ImapError::HostNotFound,
            "host",
            "check the name and the network connection",
        ),
        (
            ImapError::CertificateRejected {
                problem: CertificateProblem::NameMismatch,
            },
            "certificate",
            "does not trust the server's certificate: it was issued for a different server name",
        ),
        (
            ImapError::CertificateRejected {
                problem: CertificateProblem::UnknownIssuer,
            },
            "certificate",
            "no trusted authority issued it",
        ),
    ];
    for (error, field, words) in cases {
        let shown = format!("{error:?}");
        let (named, message) = field_of(error).unwrap_or_else(|| panic!("{shown} names a field"));
        assert_eq!(named, field, "{shown}");
        assert!(message.contains(words), "{shown}: {message}");
    }
}

#[test]
fn a_server_that_does_not_answer_is_told_from_one_that_answers_badly() {
    let unreachable = [
        (
            ImapError::Io {
                kind: ErrorKind::ConnectionRefused,
                message: "Connection refused (os error 61)".to_owned(),
            },
            "the server refused the connection on this port",
        ),
        (
            ImapError::TimedOut {
                operation: "connect",
            },
            "the server did not answer in time",
        ),
        (ImapError::Closed, "the server closed the connection"),
    ];
    for (error, text) in unreachable {
        let classified = classify_imap_probe(error);
        assert!(
            matches!(classified, BridgeAccountError::ServerUnreachable(_)),
            "{classified:?}"
        );
        assert_eq!(classified.to_string(), text);
    }

    let answered = classify_imap_probe(ImapError::Malformed);
    assert!(
        matches!(answered, BridgeAccountError::ServerProtocol(_)),
        "{answered:?}"
    );
}

#[test]
fn no_generic_refusal_speaks_of_bridge() {
    let errors = [
        ImapError::LoginRefused,
        ImapError::LoginDisabled,
        ImapError::StartTlsMissing,
        ImapError::StartTlsRefused,
        ImapError::HostNotFound,
        ImapError::CertificateRejected {
            problem: CertificateProblem::Expired,
        },
        ImapError::Closed,
        ImapError::Malformed,
        ImapError::Io {
            kind: ErrorKind::NetworkUnreachable,
            message: "Network is unreachable".to_owned(),
        },
    ];
    for error in errors {
        let text = classify_imap_probe(error).to_string();
        assert!(!text.contains("Bridge"), "{text}");
    }
}

/// A server that refuses LOGIN even over TLS wants a sign-in Sweetbriar
/// doesn't offer: no field the user can change fixes it.
#[test]
fn a_server_without_password_sign_in_is_not_a_field_to_fix() {
    let refused = classify_imap_probe(ImapError::LoginDisabled);
    assert!(
        matches!(refused, BridgeAccountError::ServerProtocol(_)),
        "{refused:?}"
    );
    let text = refused.to_string();
    assert!(text.contains("password sign-in"), "{text}");
    assert!(!text.contains("SSL/TLS"), "{text}");
}
