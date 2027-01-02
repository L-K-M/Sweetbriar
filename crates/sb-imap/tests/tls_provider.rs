//! A separate test binary keeps the process-wide Rustls default isolated.

use std::net::Ipv4Addr;

use rustls::crypto::CryptoProvider;
use sb_imap::{CertificatePin, Host, HostPolicy, presented_certificate};
use sb_test_support::{FakeImapServer, Script, cert_der};

#[tokio::test]
async fn the_presented_certificate_is_read_without_a_session() {
    assert!(CryptoProvider::get_default().is_none());
    let server =
        FakeImapServer::serve(vec![Script::new(Vec::new()).implicit_tls()]).expect("serve");
    let pin = presented_certificate(
        &Host::Ip(Ipv4Addr::LOCALHOST.into()),
        server.port(),
        HostPolicy::LoopbackOnly,
    )
    .await
    .expect("the presented leaf");

    assert_eq!(pin, CertificatePin::of_der(cert_der().as_ref()));
    assert!(
        server.received().is_empty(),
        "nothing is sent: the handshake is refused"
    );
    assert!(
        CryptoProvider::get_default().is_none(),
        "a probe must leave the host process free to choose its TLS provider"
    );
}
