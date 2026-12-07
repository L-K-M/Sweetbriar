//! How a certificate refusal is named (spec/07 "Generic IMAP account
//! setup").

use std::sync::Arc;

use rustls::{CertificateError, OtherError};

use super::CertificateProblem;

fn other(text: &str) -> CertificateError {
    let error: Box<dyn std::error::Error + Send + Sync> = Box::from(text.to_owned());
    CertificateError::Other(OtherError(Arc::from(error)))
}

#[test]
fn rustls_reasons_name_their_problem() {
    assert_eq!(
        CertificateProblem::of(&CertificateError::UnknownIssuer),
        CertificateProblem::UnknownIssuer
    );
    assert_eq!(
        CertificateProblem::of(&CertificateError::Expired),
        CertificateProblem::Expired
    );
    assert_eq!(
        CertificateProblem::of(&CertificateError::Revoked),
        CertificateProblem::Revoked
    );
}

/// The platform verifier names only a few of Apple's trust results; an
/// expired or not-yet-valid certificate reaches rustls as `Other` with
/// the Security framework's text and OSStatus, which still say which.
#[test]
fn apple_trust_codes_name_an_expired_or_early_certificate() {
    assert_eq!(
        CertificateProblem::of(&other("“mail.example.test” certificate is expired: -67818")),
        CertificateProblem::Expired
    );
    assert_eq!(
        CertificateProblem::of(&other(
            "“mail.example.test” certificate is not yet valid: -67819"
        )),
        CertificateProblem::NotYetValid
    );
    assert_eq!(
        CertificateProblem::of(&other("some other refusal: -67843")),
        CertificateProblem::Other
    );
    assert_eq!(
        CertificateProblem::of(&other("no code at all")),
        CertificateProblem::Other
    );
}
