//! What an IMAP account's sync worker connects with, and the account
//! states its connection drives (spec/04 "Account states and health").
//! Connection pauses sit beside the credential pauses (spec/10): each
//! kind is lifted only by its own recovery, so a successful connect
//! never clears a credential pause and a stored secret never clears a
//! connection pause.

use rusqlite::{OptionalExtension, Transaction, params};

use super::EndpointSecurity;
use crate::StoreError;
use crate::schema::classify;

/// Why an IMAP account cannot connect (spec/04's table), shown as
/// `state_reason` on the health surface. The worker keeps retrying a
/// refused connection; the other two wait for the user.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectionPause {
    /// The connection was refused: Bridge is not running, or nothing
    /// answers at a generic server's address.
    ConnectionRefused,
    /// The login was refused.
    LoginRejected,
    /// The certificate Bridge presents is not the pinned one; the
    /// re-trust flow (spec/10) resolves it.
    CertificateChanged,
    /// A generic server presents a certificate the platform verifier
    /// rejects (spec/10): nothing in the app can trust it, so the
    /// account waits for the server to be fixed and a resume.
    CertificateUntrusted,
}

impl ConnectionPause {
    const ALL: [Self; 4] = [
        Self::ConnectionRefused,
        Self::LoginRejected,
        Self::CertificateChanged,
        Self::CertificateUntrusted,
    ];

    /// spec/04's "User sees" text for an account of `provider`. It is
    /// persisted and matched back, so rewording one needs a migration of
    /// the stored rows; the tests pin the exact strings.
    pub fn reason(self, provider: ImapProvider) -> &'static str {
        match (self, provider) {
            (Self::ConnectionRefused, ImapProvider::ProtonBridge) => "Bridge isn't running",
            (Self::ConnectionRefused, ImapProvider::GenericImap) => {
                "The server refused the connection"
            }
            (Self::LoginRejected, ImapProvider::ProtonBridge) => {
                "Bridge password changed or account signed out in Bridge"
            }
            (Self::LoginRejected, ImapProvider::GenericImap) => IMAP_PASSWORD_REFUSED,
            (Self::CertificateChanged, _) => "Bridge's certificate changed",
            (Self::CertificateUntrusted, _) => "The server's certificate isn't trusted",
        }
    }

    fn from_reason(reason: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|pause| {
            [ImapProvider::ProtonBridge, ImapProvider::GenericImap]
                .into_iter()
                .any(|provider| pause.reason(provider) == reason)
        })
    }
}

/// The reason a generic account waits for a new password.
pub const IMAP_PASSWORD_REFUSED: &str = "The server refused the username or password";

/// An IMAP account's provider, which selects its policy (spec/04).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImapProvider {
    ProtonBridge,
    GenericImap,
}

impl ImapProvider {
    /// An IMAP account's stored `accounts.provider`.
    fn parse(provider: &str) -> Result<Self, StoreError> {
        match provider {
            "proton_bridge" => Ok(Self::ProtonBridge),
            "generic_imap" => Ok(Self::GenericImap),
            _ => Err(StoreError::corrupt(
                "an IMAP endpoint of a non-IMAP provider",
            )),
        }
    }
}

/// What a sync worker connects with (spec/02 `imap_endpoints`). The
/// credential itself stays in the secret store, named by
/// `credential_ref` (spec/10).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImapEndpoint {
    pub provider: ImapProvider,
    /// The host to connect to: `127.0.0.1` for Bridge, the server's
    /// own name or address for a generic account.
    pub host: String,
    pub port: u16,
    pub security: EndpointSecurity,
    pub username: String,
    pub credential_ref: String,
    /// The pinned leaf certificate's DER SHA-256 in hex; Bridge always
    /// has one (spec/10).
    pub trusted_cert_sha256: Option<String>,
}

/// The account's endpoint. `NotFound` for an account without one (the
/// local archive, or none); `Corrupt` for a stored value outside its
/// range.
pub fn imap_endpoint(tx: &Transaction, account_id: &str) -> Result<ImapEndpoint, StoreError> {
    #[allow(clippy::type_complexity)]
    let row: Option<(String, String, i64, String, String, String, Option<String>)> = tx
        .query_row(
            "SELECT a.provider, e.imap_host, e.imap_port, e.imap_security, e.username,
                    e.credential_ref, e.trusted_cert_sha256
             FROM imap_endpoints e JOIN accounts a ON a.account_id = e.account_id
             WHERE e.account_id = ?1",
            params![account_id],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                    row.get(5)?,
                    row.get(6)?,
                ))
            },
        )
        .optional()
        .map_err(|e| classify(e, "read an IMAP endpoint"))?;
    let Some((provider, host, port, security, username, credential_ref, pin)) = row else {
        return Err(StoreError::not_found(format!(
            "the IMAP endpoint of account {account_id}"
        )));
    };
    let provider = ImapProvider::parse(&provider)?;
    let port = u16::try_from(port)
        .ok()
        .filter(|port| *port != 0)
        .ok_or_else(|| StoreError::corrupt("a stored IMAP port is out of range"))?;
    let security = match security.as_str() {
        "tls" => EndpointSecurity::Tls,
        "starttls" => EndpointSecurity::StartTls,
        _ => return Err(StoreError::corrupt("a stored IMAP security is unknown")),
    };
    Ok(ImapEndpoint {
        provider,
        host,
        port,
        security,
        username,
        credential_ref,
        trusted_cert_sha256: pin,
    })
}

/// The endpoint of a generic IMAP account; `None` for an account that
/// connects any other way, or not at all.
pub fn generic_imap_endpoint(
    tx: &Transaction,
    account_id: &str,
) -> Result<Option<ImapEndpoint>, StoreError> {
    let generic: Option<bool> = tx
        .query_row(
            "SELECT provider = 'generic_imap' FROM accounts WHERE account_id = ?1",
            params![account_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| classify(e, "read an account's provider"))?;
    match generic {
        Some(true) => imap_endpoint(tx, account_id).map(Some),
        Some(false) => Ok(None),
        None => Err(StoreError::not_found(format!("account {account_id}"))),
    }
}

/// The IMAP accounts a sync worker runs for, in sidebar order: active
/// ones, and ones paused for their connection (the worker keeps
/// retrying, spec/04). A user-paused or disconnected account, one
/// waiting for its credential, and one a restore has not reconciled
/// (`restore_pending`, 03) have no worker: only a resume or a sign-in
/// again revives a restored account.
pub fn syncable_accounts(tx: &Transaction) -> Result<Vec<String>, StoreError> {
    let read = |e| classify(e, "read the syncable accounts");
    let mut statement = tx
        .prepare(
            "SELECT account_id, state, state_reason FROM accounts
             WHERE kind = 'imap' AND state IN ('active', 'needs_attention')
               AND restore_pending = 0
             ORDER BY sort_order",
        )
        .map_err(read)?;
    let rows = statement
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<String>>(2)?,
            ))
        })
        .map_err(read)?;
    let mut accounts = Vec::new();
    for row in rows {
        let (account_id, state, reason) = row.map_err(read)?;
        let connection_paused = reason
            .as_deref()
            .and_then(ConnectionPause::from_reason)
            .is_some();
        if state == "active" || connection_paused {
            accounts.push(account_id);
        }
    }
    Ok(accounts)
}

/// Record a connection pause (spec/04). Only an active or
/// connection-paused IMAP account takes it: a credential pause, a user
/// pause or a disconnect stays, so the account's real blocker is the
/// one shown (`Conflict`). Repeating the current pause writes nothing.
/// `NotFound` for an unknown account.
pub fn pause_for_connection(
    tx: &Transaction,
    account_id: &str,
    pause: ConnectionPause,
) -> Result<(), StoreError> {
    let provider = match current(tx, account_id)? {
        Current::Active(provider) => provider,
        Current::Connection(_, current) if current == pause => return Ok(()),
        Current::Connection(provider, _) => provider,
        Current::Other => {
            return Err(StoreError::conflict(
                "only an active or connection-paused IMAP account takes a connection pause",
            ));
        }
    };
    tx.execute(
        "UPDATE accounts SET state = 'needs_attention', state_reason = ?2,
             revision = revision + 1
         WHERE account_id = ?1",
        params![account_id, pause.reason(provider)],
    )
    .map_err(|e| classify(e, "pause the account's connection"))?;
    Ok(())
}

/// A connection succeeded: lift a connection pause back to `active`.
/// Answers whether the account changed. An active account is left as
/// it is, and any other state (a credential pause, a user pause, a
/// disconnect) too: only its own recovery lifts it. `NotFound` for an
/// unknown account.
pub fn clear_connection_pause(tx: &Transaction, account_id: &str) -> Result<bool, StoreError> {
    let Current::Connection(..) = current(tx, account_id)? else {
        return Ok(false);
    };
    activate(tx, account_id)?;
    Ok(true)
}

/// The account's new password logged in and is stored (spec/07
/// `update_imap_password`): lift what a password can fix, a connection
/// or credential pause. Answers whether the account syncs now; a user's
/// own pause stays.
pub fn accept_imap_password(tx: &Transaction, account_id: &str) -> Result<bool, StoreError> {
    match current(tx, account_id)? {
        Current::Active(_) => Ok(true),
        Current::Connection(..) => activate(tx, account_id).map(|()| true),
        Current::Other if super::credential_pause(tx, account_id)?.is_some() => {
            activate(tx, account_id).map(|()| true)
        }
        Current::Other => Ok(false),
    }
}

/// Make a paused account active.
fn activate(tx: &Transaction, account_id: &str) -> Result<(), StoreError> {
    // A restored account reconciles in whatever transaction makes it
    // active (07): its IMAP cursors are discarded first.
    let restore_pending = tx
        .query_row(
            "SELECT restore_pending FROM accounts WHERE account_id = ?1",
            params![account_id],
            |row| row.get::<_, i64>(0),
        )
        .optional()
        .map_err(|e| classify(e, "read the account's restore flag"))?
        .unwrap_or(0);
    if restore_pending != 0 {
        super::clear_imap_cursors(tx, account_id)?;
    }
    tx.execute(
        "UPDATE accounts
         SET state = 'active', state_reason = NULL, restore_pending = 0,
             revision = revision + 1
         WHERE account_id = ?1",
        params![account_id],
    )
    .map_err(|e| classify(e, "lift the account's pause"))?;
    Ok(())
}

/// The account's state as the connection transitions see it.
enum Current {
    Active(ImapProvider),
    Connection(ImapProvider, ConnectionPause),
    /// A credential pause, a user pause, a disconnect, an unknown
    /// `needs_attention` reason, or an account that is not IMAP (the
    /// local archive), which has no connection to pause.
    Other,
}

fn current(tx: &Transaction, account_id: &str) -> Result<Current, StoreError> {
    let (kind, provider, state, reason): (String, String, String, Option<String>) = tx
        .query_row(
            "SELECT kind, provider, state, state_reason FROM accounts WHERE account_id = ?1",
            params![account_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .optional()
        .map_err(|e| classify(e, "read the account state"))?
        .ok_or_else(|| StoreError::not_found(format!("account {account_id}")))?;
    if kind != "imap" {
        return Ok(Current::Other);
    }
    let provider = ImapProvider::parse(&provider)?;
    if state == "active" {
        return Ok(Current::Active(provider));
    }
    if state != "needs_attention" {
        return Ok(Current::Other);
    }
    // A credential pause is "other" here: only its retry lifts it.
    Ok(reason
        .as_deref()
        .and_then(ConnectionPause::from_reason)
        .map_or(Current::Other, |pause| Current::Connection(provider, pause)))
}

#[cfg(test)]
mod tests;
