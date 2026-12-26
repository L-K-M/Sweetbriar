//! Whose `Authentication-Results` count for an account (spec/10 "Trust
//! display"): the ones its own mail server wrote.

use sb_mime::{Limits, sender_failed_dmarc};

use crate::{Resources, StoreError};

/// Providers whose receiving servers are named under another domain than
/// their IMAP server.
const RECEIVING_DOMAINS: [(&str, &str); 4] = [
    ("gmail.com", "google.com"),
    ("googlemail.com", "google.com"),
    ("me.com", "icloud.com"),
    ("fastmail.com", "messagingengine.com"),
];

impl Resources {
    /// The domain `message` claims to come from, when the account's own
    /// server says that domain disowns it. Only a generic IMAP account
    /// names its server; every other kind answers `None`.
    pub(crate) fn failed_sender(
        &self,
        message: i64,
        bytes: &[u8],
    ) -> Result<Option<String>, StoreError> {
        let Some(host) = self.read(|tx| crate::generic_imap_host(tx, message))? else {
            return Ok(None);
        };
        if !sender_failed_dmarc(bytes, |server| receives_for(&host, server)) {
            return Ok(None);
        }
        let parsed = sb_mime::parse(bytes, &Limits::default());
        Ok(parsed
            .summary()
            .and_then(|summary| summary.from())
            .and_then(|from| from.address())
            .and_then(|address| address.rsplit_once('@'))
            .map(|(_, domain)| domain.to_lowercase())
            .filter(|domain| !domain.is_empty()))
    }
}

/// Whether `server`, as an `Authentication-Results` field names it,
/// belongs to the provider that runs the IMAP server at `host`.
fn receives_for(host: &str, server: &str) -> bool {
    let domain = organization(host);
    let receiving = RECEIVING_DOMAINS
        .iter()
        .find(|(imap, _)| *imap == domain)
        .map_or(domain.as_str(), |(_, receiving)| *receiving);
    !receiving.is_empty() && organization(server) == receiving
}

/// A host's last two labels, or three where the second level is a public
/// one such as `co.uk`. An address or a bare name has none. A wrong guess
/// costs little: the result only ever adds a warning.
fn organization(host: &str) -> String {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    if host.parse::<std::net::IpAddr>().is_ok() {
        return String::new();
    }
    let labels: Vec<&str> = host.split('.').collect();
    let public_second_level = |label: &str| {
        matches!(
            label,
            "ac" | "co" | "com" | "edu" | "go" | "gob" | "gov" | "gv" | "ne" | "net" | "or" | "org"
        )
    };
    let keep = match labels.as_slice() {
        [.., second, top] if top.len() == 2 && public_second_level(second) => 3,
        [_, .., _] => 2,
        _ => return String::new(),
    };
    labels[labels.len().saturating_sub(keep)..].join(".")
}

#[cfg(test)]
mod tests {
    use super::*;
    use sb_store::WritePriority;
    use sb_test_support::{ScratchDir, block_on};

    /// The account's kind decides, then its own server's word.
    #[test]
    fn only_a_generic_imap_account_s_server_disowns_a_sender() {
        let scratch = ScratchDir::new("resources-sender-check");
        let resources = Resources::open(&scratch.path().join("store")).unwrap();
        block_on(resources.write(WritePriority::User, |tx| {
            tx.execute_batch(
                "INSERT INTO accounts (account_id, kind, provider, display_name, state, sort_order,
                    created_at)
                 VALUES ('imap', 'imap', 'generic_imap', 'I', 'active', 1, 0),
                        ('bridge', 'imap', 'proton_bridge', 'B', 'active', 2, 0);
                 INSERT INTO imap_endpoints (account_id, imap_host, imap_port, imap_security,
                    smtp_host, smtp_port, smtp_security, username, credential_ref, server_saves_sent)
                 VALUES ('imap', 'imap.example.net', 993, 'tls', '', 0, 'tls', 'u', 'c1', 0),
                        ('bridge', 'imap.example.net', 993, 'tls', '', 0, 'tls', 'u', 'c2', 0);
                 INSERT INTO logical_messages (message_id, account_id, created_at)
                 VALUES (1, 'imap', 0), (2, 'bridge', 0);",
            )
            .unwrap();
            Ok(())
        }))
        .unwrap();
        let mail = |server: &str| {
            format!(
                "Authentication-Results: {server}; dmarc=fail (p=REJECT)\r\n\
                 From: The Bank <info@Bank.test>\r\n\r\nHello\r\n"
            )
        };
        let failed = |message, server| {
            resources
                .failed_sender(message, mail(server).as_bytes())
                .unwrap()
        };
        assert_eq!(failed(1, "mx.example.net").as_deref(), Some("bank.test"));
        assert_eq!(failed(1, "mx.elsewhere.test"), None);
        assert_eq!(failed(2, "mx.example.net"), None);
    }

    #[test]
    fn a_provider_s_receiving_servers_are_its_own() {
        for (host, server) in [
            ("imap.example.net", "mx.example.net"),
            ("mail.example.net", "example.net"),
            ("imap.gmail.com", "mx.google.com"),
            ("imap.mail.me.com", "dmarc.icloud.com"),
            ("imap.fastmail.com", "mx3.messagingengine.com"),
            ("mail.example.co.uk", "MX.Example.co.uk."),
        ] {
            assert!(receives_for(host, server), "{host} {server}");
        }
        for (host, server) in [
            ("imap.example.net", "mx.example.org"),
            ("imap.example.or.jp", "mx.elsewhere.or.jp"),
            ("imap.gmail.com", "mx.gmail.com"),
            ("mail.example.co.uk", "mx.other.co.uk"),
            ("127.0.0.1", "127.0.0.1"),
            ("localhost", "localhost"),
            ("imap.example.net", ""),
        ] {
            assert!(!receives_for(host, server), "{host} {server}");
        }
    }
}
