//! `add_bridge_account` (spec/07 "Commands"): the Proton Bridge
//! preset's setup DTOs and command. Service-owned records, converted
//! field by field (spec/01 rule 3). The password crosses as bytes and
//! moves straight into the core's zeroizing `Secret`; it never appears
//! in a `Debug`, an error or a receipt (spec/10).

use std::fmt;

use crate::{Core, CoreError, Receipt};

/// A role the user can give a folder of their choice (spec/04 "Generic
/// IMAP roles").
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FolderRole {
    Archive,
    Trash,
}

/// `imap_security` / `smtp_security` (spec/02): `Tls` is Bridge's
/// "SSL" (implicit TLS), `StartTls` its default (spec/04).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EndpointSecurity {
    Tls,
    StartTls,
}

impl EndpointSecurity {
    fn into_engine(self) -> sb_engine::EndpointSecurity {
        match self {
            Self::Tls => sb_engine::EndpointSecurity::Tls,
            Self::StartTls => sb_engine::EndpointSecurity::StartTls,
        }
    }
}

/// Bridge's address mode (spec/02 `imap_endpoints.address_mode`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AddressMode {
    Combined,
    Split,
}

impl AddressMode {
    fn into_engine(self) -> sb_engine::AddressMode {
        match self {
            Self::Combined => sb_engine::AddressMode::Combined,
            Self::Split => sb_engine::AddressMode::Split,
        }
    }
}

/// What the From list may offer for an identity (spec/02
/// `identities.sendable`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IdentitySendable {
    Validated,
    Provisional,
    Unavailable,
}

impl IdentitySendable {
    fn into_engine(self) -> sb_engine::IdentitySendable {
        match self {
            Self::Validated => sb_engine::IdentitySendable::Validated,
            Self::Provisional => sb_engine::IdentitySendable::Provisional,
            Self::Unavailable => sb_engine::IdentitySendable::Unavailable,
        }
    }
}

/// Why an added account waits for its credential (spec/10); the
/// account's `state_reason` shows the matching text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CredentialPause {
    NotStored,
    StoreUnavailable,
    StoreRefused,
    StoreFailed,
}

impl CredentialPause {
    fn from_engine(pause: sb_engine::CredentialPause) -> Self {
        match pause {
            sb_engine::CredentialPause::NotStored => Self::NotStored,
            sb_engine::CredentialPause::StoreUnavailable => Self::StoreUnavailable,
            sb_engine::CredentialPause::StoreRefused => Self::StoreRefused,
            sb_engine::CredentialPause::StoreFailed => Self::StoreFailed,
        }
    }
}

/// One from-address offered at setup (spec/02 `identities`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BridgeIdentity {
    pub email: String,
    pub display_name: String,
    pub is_default: bool,
    pub sendable: IdentitySendable,
}

impl BridgeIdentity {
    fn into_engine(self) -> sb_engine::BridgeIdentity {
        sb_engine::BridgeIdentity {
            email: self.email,
            display_name: self.display_name,
            is_default: self.is_default,
            sendable: self.sendable.into_engine(),
        }
    }
}

/// `add_bridge_account`'s parameters for the Proton Bridge preset. The
/// host is always the literal `127.0.0.1` (spec/10), so none is taken.
/// Deliberately not `Clone`: a copy would be an unzeroized password.
pub struct BridgeAccountParams {
    pub display_name: String,
    pub username: String,
    /// The Bridge-generated password (never the Proton password),
    /// moved into the core's zeroizing secret on submission.
    pub password: Vec<u8>,
    pub imap_port: u16,
    pub imap_security: EndpointSecurity,
    pub smtp_port: u16,
    pub smtp_security: EndpointSecurity,
    /// The confirmed leaf certificate's DER SHA-256 as 64 hex digits,
    /// the form `trusted_cert_sha256` stores (spec/10).
    pub certificate_sha256: String,
    /// Proton Bridge only; `None` stays NULL.
    pub address_mode: Option<AddressMode>,
    /// At least one; at most one `is_default` (the first becomes it
    /// when none is marked).
    pub identities: Vec<BridgeIdentity>,
}

impl fmt::Debug for BridgeAccountParams {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("BridgeAccountParams")
            .field("display_name", &self.display_name)
            .field("username", &self.username)
            .field("password", &"[redacted]")
            .field("imap_port", &self.imap_port)
            .field("imap_security", &self.imap_security)
            .field("smtp_port", &self.smtp_port)
            .field("smtp_security", &self.smtp_security)
            .field("certificate_sha256", &self.certificate_sha256)
            .field("address_mode", &self.address_mode)
            .field("identities", &self.identities)
            .finish()
    }
}

impl BridgeAccountParams {
    fn into_engine(self) -> Result<sb_engine::BridgeAccountParams, CoreError> {
        // Into the zeroizing secret first, so an early error below
        // never drops the password unwiped.
        let password = sb_engine::Secret::new(self.password);
        let pin = parse_sha256_hex(&self.certificate_sha256)?;
        Ok(sb_engine::BridgeAccountParams {
            display_name: self.display_name,
            username: self.username,
            password,
            imap_port: self.imap_port,
            imap_security: self.imap_security.into_engine(),
            smtp_port: self.smtp_port,
            smtp_security: self.smtp_security.into_engine(),
            pin: sb_engine::CertificatePin::from_bytes(pin),
            address_mode: self.address_mode.map(AddressMode::into_engine),
            identities: self
                .identities
                .into_iter()
                .map(BridgeIdentity::into_engine)
                .collect(),
        })
    }
}

/// A SHA-256 fingerprint as exactly 64 hex digits, either case. Colons
/// or spaces (as some tools print it) are not accepted: the sheet
/// normalizes what it shows and what it submits.
fn parse_sha256_hex(text: &str) -> Result<[u8; 32], CoreError> {
    let invalid = || CoreError::InvalidInput {
        field: "certificate_sha256".to_owned(),
        message: "the certificate fingerprint must be 64 hexadecimal digits".to_owned(),
    };
    let bytes = text.as_bytes();
    if bytes.len() != 64 {
        return Err(invalid());
    }
    let mut pin = [0u8; 32];
    let (pairs, _) = bytes.as_chunks::<2>();
    for (byte, [high, low]) in pin.iter_mut().zip(pairs) {
        let digit = |ascii: u8| {
            char::from(ascii)
                .to_digit(16)
                .and_then(|value| u8::try_from(value).ok())
                .ok_or_else(invalid)
        };
        *byte = digit(*high)? << 4 | digit(*low)?;
    }
    Ok(pin)
}

/// `add_imap_account`'s parameters for a generic IMAP server (plan
/// M2.18). Deliberately not `Clone`: a copy would be an unzeroized
/// password.
pub struct ImapAccountParams {
    pub display_name: String,
    pub host: String,
    pub username: String,
    /// The account's IMAP password, moved into the core's zeroizing
    /// secret on submission.
    pub password: Vec<u8>,
    pub imap_port: u16,
    pub imap_security: EndpointSecurity,
    /// At least one; at most one `is_default` (the first becomes it
    /// when none is marked).
    pub identities: Vec<BridgeIdentity>,
}

impl fmt::Debug for ImapAccountParams {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ImapAccountParams")
            .field("display_name", &self.display_name)
            .field("host", &self.host)
            .field("username", &self.username)
            .field("password", &"[redacted]")
            .field("imap_port", &self.imap_port)
            .field("imap_security", &self.imap_security)
            .field("identities", &self.identities)
            .finish()
    }
}

impl ImapAccountParams {
    fn into_engine(self) -> sb_engine::ImapAccountParams {
        // Into the zeroizing secret first, so nothing else can drop the
        // password unwiped.
        let password = sb_engine::Secret::new(self.password);
        sb_engine::ImapAccountParams {
            display_name: self.display_name,
            host: self.host,
            username: self.username,
            password,
            imap_port: self.imap_port,
            imap_security: self.imap_security.into_engine(),
            identities: self
                .identities
                .into_iter()
                .map(BridgeIdentity::into_engine)
                .collect(),
        }
    }
}

/// The answer to `add_bridge_account`, first run or replay alike.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BridgeAccountAdded {
    /// The stored receipt: `{"account_id": ...}` (spec/07).
    pub receipt: Receipt,
    pub account_id: String,
    /// `Some` when the account waits for its credential (spec/10): the
    /// secret store could not keep it. A replay reports the account's
    /// current pause.
    pub needs_attention: Option<CredentialPause>,
}

impl Core {
    /// Finish a system-browser Microsoft 365 sign-in and start retrieval.
    pub async fn connect_graph(
        &self,
        key: &str,
        tenant: Option<String>,
        client: String,
        code: Vec<u8>,
        verifier: Vec<u8>,
    ) -> Result<String, CoreError> {
        Ok(self
            .engine()
            .connect_graph(key, tenant, client, code, verifier)
            .await?)
    }

    /// `add_bridge_account(params)` (spec/07 "Commands") under an
    /// idempotency key. A repeated key answers the stored receipt and
    /// does nothing else — once the request decodes: a malformed
    /// `certificate_sha256` is `InvalidInput` even on a replay, since
    /// the engine takes the pin as bytes. The probe runs first: a refused login is
    /// `InvalidInput` on `password`, a certificate that is not the
    /// confirmed one `InvalidInput` on `pin` (its message names the
    /// presented fingerprint), Bridge not answering `Unavailable` — and
    /// none of them stores anything. A secret-store failure still adds
    /// the account, waiting for its credential (`needs_attention`).
    pub async fn add_bridge_account(
        &self,
        idempotency_key: &str,
        params: BridgeAccountParams,
    ) -> Result<BridgeAccountAdded, CoreError> {
        let added = self
            .engine()
            .add_bridge_account(idempotency_key, params.into_engine()?)
            .await?;
        Ok(BridgeAccountAdded {
            receipt: Receipt::from_engine(&added.receipt),
            account_id: added.account_id,
            needs_attention: added.needs_attention.map(CredentialPause::from_engine),
        })
    }

    /// `add_imap_account(params)` (spec/07; plan M2.18) under
    /// `idempotency_key`, for a generic IMAP server. An untrusted
    /// certificate or a refused login stores nothing; the endpoint
    /// keeps no pin (spec/10 "Generic IMAP").
    pub async fn add_imap_account(
        &self,
        idempotency_key: &str,
        params: ImapAccountParams,
    ) -> Result<BridgeAccountAdded, CoreError> {
        let added = self
            .engine()
            .add_imap_account(idempotency_key, params.into_engine())
            .await?;
        Ok(BridgeAccountAdded {
            receipt: Receipt::from_engine(&added.receipt),
            account_id: added.account_id,
            needs_attention: added.needs_attention.map(CredentialPause::from_engine),
        })
    }
}

impl Core {
    /// spec/10's fingerprint fallback: the presented certificate's DER
    /// SHA-256 on Bridge's `port`, as 64 lowercase hex digits — the form
    /// `BridgeAccountParams::certificate_sha256` takes. A query: the
    /// handshake is refused, nothing is sent or stored, and the sheet
    /// shows the value for the user to confirm, never trusting it on its
    /// own. Bridge not answering is `Unavailable`.
    pub async fn bridge_certificate(
        &self,
        port: u16,
        security: EndpointSecurity,
    ) -> Result<String, CoreError> {
        let pin = self
            .engine()
            .bridge_certificate(port, security.into_engine())
            .await?;
        Ok(pin.hex())
    }
}

/// The DER SHA-256 of the one certificate in Bridge's exported
/// `cert.pem` (spec/10's preferred path), as 64 lowercase hex digits —
/// the form `BridgeAccountParams::certificate_sha256` takes. `key.pem`,
/// several certificates or a damaged file is `InvalidInput` on
/// `certificate`. Pure: no core and no I/O, and the bytes are neither
/// kept nor logged.
pub fn certificate_fingerprint_from_pem(pem: &[u8]) -> Result<String, CoreError> {
    Ok(sb_engine::Engine::certificate_pin_from_pem(pem)?.hex())
}

/// The next state of a Proton sign-in (spec/07).
#[derive(Clone, PartialEq, Eq)]
pub enum SignInState {
    NeedsSecondFactor,
    NeedsMailboxPassword,
    NeedsHumanVerification { url: String, methods: Vec<String> },
    Complete { account_id: String },
}

impl fmt::Debug for SignInState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NeedsSecondFactor => f.write_str("NeedsSecondFactor"),
            Self::NeedsMailboxPassword => f.write_str("NeedsMailboxPassword"),
            Self::NeedsHumanVerification { url: _, methods } => f
                .debug_struct("NeedsHumanVerification")
                .field("url", &"[redacted]")
                .field("methods", methods)
                .finish(),
            Self::Complete { account_id } => f
                .debug_struct("Complete")
                .field("account_id", account_id)
                .finish(),
        }
    }
}

impl SignInState {
    fn from_engine(state: sb_engine::ProtonSignInState) -> Self {
        match state {
            sb_engine::ProtonSignInState::NeedsSecondFactor => Self::NeedsSecondFactor,
            sb_engine::ProtonSignInState::NeedsMailboxPassword => Self::NeedsMailboxPassword,
            sb_engine::ProtonSignInState::NeedsHumanVerification { url, methods } => {
                Self::NeedsHumanVerification { url, methods }
            }
            sb_engine::ProtonSignInState::Complete { account_id } => Self::Complete { account_id },
        }
    }
}

/// The human verification `proton_verification(id)` reports for a
/// sync account paused for human verification (spec/04 "Human
/// verification during sync"). The URL carries Proton's token, so
/// `Debug` redacts it (spec/10).
#[derive(Clone, PartialEq, Eq)]
pub struct ProtonVerificationChallenge {
    pub url: String,
    pub methods: Vec<String>,
}

impl fmt::Debug for ProtonVerificationChallenge {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProtonVerificationChallenge")
            .field("url", &"[redacted]")
            .field("methods", &self.methods)
            .finish()
    }
}

impl ProtonVerificationChallenge {
    fn from_engine(challenge: sb_engine::ProtonVerificationChallenge) -> Self {
        Self {
            url: challenge.url,
            methods: challenge.methods,
        }
    }
}

/// The answer `verify_proton_account(key, id, answer)` takes: the
/// token the verification page returned and its type. The token is a
/// secret, so `Debug` redacts it (spec/10).
#[derive(Clone, PartialEq, Eq)]
pub struct ProtonVerificationAnswer {
    pub token: String,
    pub token_type: String,
}

impl fmt::Debug for ProtonVerificationAnswer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProtonVerificationAnswer")
            .field("token", &"[redacted]")
            .field("token_type", &self.token_type)
            .finish()
    }
}

impl ProtonVerificationAnswer {
    fn into_engine(self) -> sb_engine::ProtonVerificationAnswer {
        sb_engine::ProtonVerificationAnswer {
            token: self.token,
            token_type: self.token_type,
        }
    }
}

/// One step's answer to a challenge (spec/07).
pub enum ProtonSignInStep {
    SecondFactor {
        code: String,
    },
    /// Moved into the core's zeroizing secret on submission.
    MailboxPassword {
        bytes: Vec<u8>,
    },
    HumanVerification {
        token: String,
        token_type: String,
    },
}

impl ProtonSignInStep {
    fn into_engine(self) -> sb_engine::ProtonSignInStep {
        match self {
            Self::SecondFactor { code } => sb_engine::ProtonSignInStep::SecondFactor { code },
            Self::MailboxPassword { bytes } => sb_engine::ProtonSignInStep::MailboxPassword {
                bytes: sb_engine::Secret::new(bytes),
            },
            Self::HumanVerification { token, token_type } => {
                sb_engine::ProtonSignInStep::HumanVerification { token, token_type }
            }
        }
    }
}

/// `begin_proton_sign_in`'s parameters (spec/07).
pub struct ProtonSignInParams {
    pub display_name: String,
    pub username: String,
    pub password: Vec<u8>,
    /// Signs an existing Proton account in again, keeping its UUID and
    /// data (spec/07); `None` starts a new account.
    pub account_id: Option<String>,
}

impl ProtonSignInParams {
    fn into_engine(self) -> sb_engine::ProtonSignInParams {
        sb_engine::ProtonSignInParams {
            display_name: self.display_name,
            username: self.username,
            // Into the zeroizing secret before anything can fail below.
            password: sb_engine::Secret::new(self.password),
            account_id: self.account_id,
        }
    }
}

/// The user's choice on a breaker event (spec/07 "Safety").
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BreakerResolution {
    /// Apply the disappearances.
    Accept,
    /// Leave the messages withheld and keep watching.
    Keep,
}

/// `begin_proton_sign_in`'s answer: the open conversation, or a
/// replayed key's stored receipt after completion (spec/07).
#[derive(Clone, PartialEq, Eq)]
pub enum BeginProtonSignIn {
    Open {
        sign_in_id: String,
        state: SignInState,
    },
    Complete {
        receipt: Receipt,
    },
}

impl fmt::Debug for BeginProtonSignIn {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Open { sign_in_id, state } => f
                .debug_struct("Open")
                .field("sign_in_id", sign_in_id)
                .field("state", state)
                .finish(),
            Self::Complete { receipt } => f
                .debug_struct("Complete")
                .field("receipt", receipt)
                .finish(),
        }
    }
}

impl Core {
    /// `begin_proton_sign_in(params)` (spec/07): a repeated key answers
    /// the open conversation, or its receipt, with no contact. A
    /// `Complete` commits the account here.
    pub async fn begin_proton_sign_in(
        &self,
        idempotency_key: &str,
        params: ProtonSignInParams,
    ) -> Result<BeginProtonSignIn, CoreError> {
        let answer = self
            .engine()
            .begin_proton_sign_in(idempotency_key, params.into_engine())
            .await?;
        Ok(match answer {
            sb_engine::BeginProtonSignIn::Open { sign_in_id, state } => BeginProtonSignIn::Open {
                sign_in_id,
                state: SignInState::from_engine(state),
            },
            sb_engine::BeginProtonSignIn::Complete { receipt } => BeginProtonSignIn::Complete {
                receipt: Receipt::from_engine(&receipt),
            },
        })
    }

    /// `continue_proton_sign_in` (spec/07): the next state; a wrong code
    /// or mailbox password keeps the conversation answerable.
    pub async fn continue_proton_sign_in(
        &self,
        sign_in_id: &str,
        step: ProtonSignInStep,
    ) -> Result<SignInState, CoreError> {
        let state = self
            .engine()
            .continue_proton_sign_in(sign_in_id, step.into_engine())
            .await?;
        Ok(SignInState::from_engine(state))
    }

    /// `cancel_proton_sign_in` (spec/07): drop the conversation.
    pub async fn cancel_proton_sign_in(&self, sign_in_id: &str) -> Result<(), CoreError> {
        self.engine().cancel_proton_sign_in(sign_in_id).await?;
        Ok(())
    }

    /// `update_imap_password(id, password)` (spec/07 "Account
    /// management") under an idempotency key: a generic IMAP account's
    /// new password, stored only once the server accepts it. A refusal
    /// changes nothing; an account that waited for it syncs again.
    pub async fn update_imap_password(
        &self,
        idempotency_key: &str,
        account_id: &str,
        password: Vec<u8>,
    ) -> Result<Receipt, CoreError> {
        // Into the zeroizing secret first, as at setup.
        let password = sb_engine::Secret::new(password);
        let receipt = self
            .engine()
            .update_imap_password(idempotency_key, account_id, password)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `update_account(id, params)` (spec/07 "Account management")
    /// under an idempotency key: the display name only, trimmed and
    /// validated, with `revision` bumped and `config_generation`
    /// untouched. A repeated key answers its stored receipt.
    pub async fn update_account(
        &self,
        idempotency_key: &str,
        account_id: &str,
        display_name: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .update_account(idempotency_key, account_id, display_name)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `choose_folder(account_id, role, mailbox_id)` (spec/07 "Account
    /// management") under an idempotency key: a generic IMAP account's
    /// Archive or Trash folder, or `None` to follow the server and the
    /// folder names.
    pub async fn choose_folder(
        &self,
        idempotency_key: &str,
        account_id: &str,
        role: FolderRole,
        mailbox_id: Option<i64>,
    ) -> Result<Receipt, CoreError> {
        let role = match role {
            FolderRole::Archive => sb_engine::FolderRole::Archive,
            FolderRole::Trash => sb_engine::FolderRole::Trash,
        };
        let receipt = self
            .engine()
            .choose_folder(idempotency_key, account_id, role, mailbox_id)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `pause_account(id)` (spec/07 "Account management") under an
    /// idempotency key: an active account pauses and its worker stops
    /// before the command answers. A paused account answers a receipt
    /// and changes nothing; a `needs_attention` or `disconnected` one is
    /// `Conflict`; the local archive is `InvalidInput` on `account`.
    pub async fn pause_account(
        &self,
        idempotency_key: &str,
        account_id: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .pause_account(idempotency_key, account_id)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `resume_account(id)` (spec/07 "Account management") under an
    /// idempotency key: a paused account activates and its worker
    /// starts; one a restore paused reconciles first. An active account
    /// answers a receipt and changes nothing; a `needs_attention` or
    /// `disconnected` one is `Conflict`; the local archive is
    /// `InvalidInput` on `account`.
    pub async fn resume_account(
        &self,
        idempotency_key: &str,
        account_id: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .resume_account(idempotency_key, account_id)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `proton_verification(id)` (spec/07, 04 "Human verification
    /// during sync"): the challenge held for a Proton account that
    /// needs human verification, or none for any other state, reason,
    /// kind or an unknown account (`NotFound`).
    pub async fn proton_verification(
        &self,
        account_id: &str,
    ) -> Result<Option<ProtonVerificationChallenge>, CoreError> {
        let challenge = self.engine().proton_verification(account_id).await?;
        Ok(challenge.map(ProtonVerificationChallenge::from_engine))
    }

    /// `verify_proton_account(key, id, answer)` (spec/07, 04 "Human
    /// verification during sync") under an idempotency key: the
    /// account becomes active and its worker starts, carrying the
    /// answer's token on its first request, once. A repeated key
    /// answers its stored receipt and changes nothing. The token is
    /// never logged or stored (spec/10).
    pub async fn verify_proton_account(
        &self,
        idempotency_key: &str,
        account_id: &str,
        answer: Option<ProtonVerificationAnswer>,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .verify_proton_account(
                idempotency_key,
                account_id,
                answer.map(ProtonVerificationAnswer::into_engine),
            )
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `disconnect_account(key, id)` (spec/07, 04): revoke a Proton
    /// account's session, delete its secret and mark it disconnected,
    /// keeping every row and its data. Only a Proton account; another
    /// kind is `InvalidInput` on `account`. A repeated key answers its
    /// stored receipt and does nothing else.
    pub async fn disconnect_account(
        &self,
        idempotency_key: &str,
        account_id: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .disconnect_account(idempotency_key, account_id)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `resolve_breaker_event(key, id, resolution)` (spec/07 "Safety",
    /// 04-sync-proton "The breaker") under an idempotency key: Accept
    /// applies the event's disappearances and leaves it `accepted`; Keep
    /// leaves its messages withheld and the event `kept`. Either lifts
    /// the account's pause. A repeated key answers its stored receipt
    /// and resolves nothing again. Keep needs an `open` event and
    /// Accept an `open` or `kept` one, else `Conflict`; an unknown id is
    /// `NotFound`.
    pub async fn resolve_breaker_event(
        &self,
        idempotency_key: &str,
        event_id: &str,
        resolution: BreakerResolution,
    ) -> Result<Receipt, CoreError> {
        let resolution = match resolution {
            BreakerResolution::Accept => sb_engine::BreakerResolution::Accept,
            BreakerResolution::Keep => sb_engine::BreakerResolution::Keep,
        };
        let receipt = self
            .engine()
            .resolve_breaker_event(idempotency_key, event_id, resolution)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `retry_connections()` (spec/07 "Account management"): a lifecycle
    /// signal, not a command, for a Mac that woke or whose network
    /// changed. Every worker connects now instead of waiting out its
    /// backoff; a wait the server asked for keeps its time.
    pub fn retry_connections(&self) {
        self.engine().retry_connections();
    }

    /// `report_hang(milliseconds)` (spec/07): the shell's main thread
    /// didn't answer for this long, for the event log.
    pub fn report_hang(&self, milliseconds: u32) {
        self.engine().report_hang(milliseconds);
    }

    /// `set_app_active(active)` (spec/07 "Account management"): a
    /// lifecycle signal, not a command — no key, no receipt, nothing
    /// stored. A Proton worker waits 30 s between event polls while
    /// the app is active and 2 min otherwise (spec/04 "Sync loop" step
    /// 2); it starts inactive.
    pub fn set_app_active(&self, active: bool) {
        self.engine().set_app_active(active);
    }

    /// `check_for_new_mail()` (spec/07 "Account management"): a
    /// lifecycle signal like `set_app_active`. Every account worker
    /// resting between polls syncs now; a call within 5 s of one that
    /// woke them changes nothing.
    pub fn check_for_new_mail(&self) {
        self.engine().check_for_new_mail();
    }
}

#[cfg(test)]
mod proton_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fingerprints_parse_as_exactly_64_hex_digits() {
        let hex = "00ff10AB".repeat(8);
        let pin = parse_sha256_hex(&hex).unwrap();
        assert_eq!(&pin[..4], &[0x00, 0xff, 0x10, 0xab]);

        for bad in [
            String::new(),
            "0".repeat(63),
            "0".repeat(65),
            format!("{}g", "0".repeat(63)),
            "00:ff".repeat(13),
        ] {
            assert!(
                matches!(parse_sha256_hex(&bad), Err(CoreError::InvalidInput { ref field, .. }) if field == "certificate_sha256"),
                "{bad}"
            );
        }
    }

    #[test]
    fn cert_pem_answers_the_lowercase_hex_fingerprint() {
        let fingerprint =
            certificate_fingerprint_from_pem(sb_test_support::CERT_PEM.as_bytes()).unwrap();
        assert_eq!(
            fingerprint,
            "f921c0432dab5a70401266a0216f46e6f6f795de47868447e9fde159771a24d1"
        );
        // The answer round-trips into add_bridge_account's field.
        assert!(parse_sha256_hex(&fingerprint).is_ok());
        assert!(matches!(
            certificate_fingerprint_from_pem(sb_test_support::KEY_PEM.as_bytes()),
            Err(CoreError::InvalidInput { ref field, .. }) if field == "certificate"
        ));
    }

    #[test]
    fn params_debug_redacts_the_password() {
        let params = BridgeAccountParams {
            display_name: "Owner".to_owned(),
            username: "owner@example.org".to_owned(),
            password: b"do-not-print-me".to_vec(),
            imap_port: 1143,
            imap_security: EndpointSecurity::StartTls,
            smtp_port: 1025,
            smtp_security: EndpointSecurity::StartTls,
            certificate_sha256: "0".repeat(64),
            address_mode: None,
            identities: Vec::new(),
        };
        let printed = format!("{params:?}");
        assert!(!printed.contains("do-not-print-me"), "{printed}");
        assert!(printed.contains("[redacted]"), "{printed}");
    }

    #[test]
    fn sign_in_debug_redacts_the_human_verification_url() {
        let token = "proton-secret-token-123";
        let state = SignInState::NeedsHumanVerification {
            url: format!("https://account.proton.me/verify?token={token}"),
            methods: vec!["captcha".to_owned()],
        };
        let printed = format!("{state:?}");
        assert!(!printed.contains(token), "{printed}");
        assert!(printed.contains("[redacted]"), "{printed}");
        assert!(printed.contains("captcha"), "{printed}");

        let outer = format!(
            "{:?}",
            BeginProtonSignIn::Open {
                sign_in_id: "sign-in-1".to_owned(),
                state,
            }
        );
        assert!(!outer.contains(token), "{outer}");
        assert!(outer.contains("[redacted]"), "{outer}");
    }
}
