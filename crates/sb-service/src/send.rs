//! `Core`'s sending surface (spec/05 "Outbox state machine", spec/07
//! "Commands"): the `send_draft`, `cancel_send`,
//! `resolve_unknown_send`, `confirm_send_route` and
//! `retry_rejected_recipients` commands as service-owned DTOs. No
//! engine or store type crosses into L1 (spec/01 rule 3).

use crate::{AttemptState, Core, CoreError, Receipt};

/// The `sent_copy` column's words (spec/02 "Sending"): how the
/// account's Sent copy is produced.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SentCopy {
    ServerSaves,
    Pending,
    Filed,
    Failed,
}

impl SentCopy {
    fn from_engine(sent_copy: sb_engine::SentCopy) -> Self {
        match sent_copy {
            sb_engine::SentCopy::ServerSaves => Self::ServerSaves,
            sb_engine::SentCopy::Pending => Self::Pending,
            sb_engine::SentCopy::Filed => Self::Filed,
            sb_engine::SentCopy::Failed => Self::Failed,
        }
    }
}

/// A recipient's address field (spec/02 `send_recipients.kind`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecipientKind {
    To,
    Cc,
    Bcc,
}

impl RecipientKind {
    fn from_engine(kind: sb_engine::RecipientKind) -> Self {
        match kind {
            sb_engine::RecipientKind::To => Self::To,
            sb_engine::RecipientKind::Cc => Self::Cc,
            sb_engine::RecipientKind::Bcc => Self::Bcc,
        }
    }
}

/// A recipient's stored state (spec/02 `send_recipients.state`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecipientState {
    Pending,
    RcptAccepted,
    RejectedPermanent,
    RejectedTransient,
    Sent,
    Unsent,
    Unknown,
}

impl RecipientState {
    fn from_engine(state: sb_engine::RecipientState) -> Self {
        match state {
            sb_engine::RecipientState::Pending => Self::Pending,
            sb_engine::RecipientState::RcptAccepted => Self::RcptAccepted,
            sb_engine::RecipientState::RejectedPermanent => Self::RejectedPermanent,
            sb_engine::RecipientState::RejectedTransient => Self::RejectedTransient,
            sb_engine::RecipientState::Sent => Self::Sent,
            sb_engine::RecipientState::Unsent => Self::Unsent,
            sb_engine::RecipientState::Unknown => Self::Unknown,
        }
    }
}

/// A Proton recipient's package scheme (spec/02 "Sending", spec/05
/// step 4): `internal` encrypted to its Proton keys, `clear` an
/// external address sent without end-to-end encryption. None before
/// the send request commits and for generic attempts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecipientScheme {
    Internal,
    Clear,
}

impl RecipientScheme {
    fn from_engine(scheme: sb_engine::RecipientScheme) -> Self {
        match scheme {
            sb_engine::RecipientScheme::Internal => Self::Internal,
            sb_engine::RecipientScheme::Clear => Self::Clear,
        }
    }
}

/// One recipient on an Out Box row (spec/07): the address as first
/// written, its field, its stored state and, once the send request
/// committed, its Proton scheme.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutBoxRecipient {
    pub address: String,
    pub kind: RecipientKind,
    pub state: RecipientState,
    pub scheme: Option<RecipientScheme>,
}

impl OutBoxRecipient {
    fn from_engine(recipient: sb_engine::OutBoxRecipient) -> Self {
        Self {
            address: recipient.address,
            kind: RecipientKind::from_engine(recipient.kind),
            state: RecipientState::from_engine(recipient.state),
            scheme: recipient.scheme.map(RecipientScheme::from_engine),
        }
    }
}

/// One Out Box row (spec/07 `out_box()`): the attempt's frozen
/// revision subject, recipients, state and stored times.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutBoxRow {
    pub attempt_id: String,
    pub draft_id: String,
    pub account_id: String,
    pub identity_id: String,
    /// The sending address the attempt froze (`envelope_from`, spec/07).
    pub envelope_from: String,
    pub subject: String,
    pub recipients: Vec<OutBoxRecipient>,
    pub state: AttemptState,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub hold_until_ms: Option<i64>,
    /// The time the user chose for a scheduled send (spec/05 step 1).
    pub send_at_ms: Option<i64>,
    /// A scheduled attempt still `held` too long after its time: nothing
    /// sends it until the user says so (spec/05 step 2).
    pub missed: bool,
    /// A scheduled reply that goes out only if nobody answers first
    /// (spec/05 "Answers").
    pub cancel_if_answered: bool,
    /// When the user is to be reminded that nobody answered (spec/05
    /// "Answers").
    pub remind_at_ms: Option<i64>,
    /// The reminder came due and nobody has answered: the row waits for
    /// the user.
    pub unanswered: bool,
    /// When Sweetbriar found the answer that cancelled the send or ended
    /// the reminder.
    pub answered_at_ms: Option<i64>,
    pub resolved_at_ms: Option<i64>,
    pub send_requested_at_ms: Option<i64>,
    /// The Proton draft the attempt created, which becomes the sent
    /// message (spec/02, 05 "Drafts on the server").
    pub proton_draft_id: Option<String>,
    /// Proton's final reply, code and message (spec/02, 05).
    pub final_reply: Option<String>,
    pub resolution: Option<UnknownResolution>,
    pub sent_copy: SentCopy,
    /// A `queued` attempt whose `config_generation` differs from its
    /// account's current one waits for `confirm_send_route`
    /// (spec/05 step 3).
    pub waits_for_confirmation: bool,
    /// For an accepted attempt whose provider saves the Sent copy:
    /// whether a message with the attempt's `proton_draft_id` has
    /// appeared in the account (spec/05 "The Sent copy").
    pub sent_copy_appeared: bool,
    /// An accepted `server_saves` attempt with no Sent copy 24 h
    /// after acceptance: a soft warning, never a resend (spec/05).
    pub sent_copy_warning: bool,
    /// The Proton evidence observed since launch (spec/05 step 6,
    /// spec/07). Kept in the account worker's memory, so a relaunch
    /// shows none until its next check.
    pub evidence: Vec<String>,
}

impl OutBoxRow {
    fn from_engine(row: sb_engine::OutBoxRow) -> Self {
        Self {
            attempt_id: row.attempt_id,
            draft_id: row.draft_id,
            account_id: row.account_id,
            identity_id: row.identity_id,
            envelope_from: row.envelope_from,
            subject: row.subject,
            recipients: row
                .recipients
                .into_iter()
                .map(OutBoxRecipient::from_engine)
                .collect(),
            state: AttemptState::from_engine(row.state),
            created_at_ms: row.created_at.as_millis(),
            updated_at_ms: row.updated_at.as_millis(),
            hold_until_ms: row.hold_until.map(|time| time.as_millis()),
            send_at_ms: row.send_at.map(|time| time.as_millis()),
            missed: row.missed,
            cancel_if_answered: row.cancel_if_answered,
            remind_at_ms: row.remind_at.map(|time| time.as_millis()),
            unanswered: row.unanswered,
            answered_at_ms: row.answered_at.map(|time| time.as_millis()),
            resolved_at_ms: row.resolved_at.map(|time| time.as_millis()),
            send_requested_at_ms: row.send_requested_at.map(|time| time.as_millis()),
            proton_draft_id: row.proton_draft_id,
            final_reply: row.final_reply,
            resolution: row.resolution.map(UnknownResolution::from_engine),
            sent_copy: SentCopy::from_engine(row.sent_copy),
            waits_for_confirmation: row.waits_for_confirmation,
            sent_copy_appeared: row.sent_copy_appeared,
            sent_copy_warning: row.sent_copy_warning,
            evidence: row.evidence,
        }
    }
}

/// The Out Box (spec/07): live attempts, then history, each newest
/// first.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutBox {
    pub live: Vec<OutBoxRow>,
    pub history: Vec<OutBoxRow>,
}

impl OutBox {
    fn from_engine(out_box: sb_engine::OutBox) -> Self {
        Self {
            live: out_box
                .live
                .into_iter()
                .map(OutBoxRow::from_engine)
                .collect(),
            history: out_box
                .history
                .into_iter()
                .map(OutBoxRow::from_engine)
                .collect(),
        }
    }
}

/// The cross-account warning for one draft revision (spec/05, 07):
/// the receiving occurrence's account, the route identity's account,
/// and the acknowledgement `send_draft` accepts for exactly that
/// revision's identity and recipients. The acknowledgement is not
/// persisted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CrossAccountNotice {
    pub source_account_id: String,
    pub route_account_id: String,
    pub ack: String,
}

/// The recipient check for one draft revision (spec/05 "Recipient
/// check", spec/07): whether the check is ready (spec/02 "Readiness")
/// and each blocked recipient of that revision.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecipientFence {
    pub ready: bool,
    pub blocked: Vec<BlockedRecipient>,
}

/// One blocked recipient (spec/05 "Recipient check"): its address as
/// the draft spells it and the sending accounts it has written to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BlockedRecipient {
    pub address: String,
    pub account_ids: Vec<String>,
}

/// One allowance, for Settings (spec/07): the account, the address as
/// the user allowed it and when it was allowed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecipientAllowance {
    pub account_id: String,
    pub address: String,
    pub created_at_ms: i64,
}

/// What `send_draft` answers: its receipt and the attempt id the
/// receipt names, so a replayed key still names the first attempt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SendQueued {
    pub receipt: Receipt,
    pub attempt_id: String,
}

/// The user's answer to an `outcome_unknown` attempt (spec/05 step 6).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UnknownResolution {
    MarkedSent,
    SendAgain,
    KeptAsDraft,
}

impl UnknownResolution {
    fn into_engine(self) -> sb_engine::UnknownResolution {
        match self {
            Self::MarkedSent => sb_engine::UnknownResolution::MarkedSent,
            Self::SendAgain => sb_engine::UnknownResolution::SendAgain,
            Self::KeptAsDraft => sb_engine::UnknownResolution::KeptAsDraft,
        }
    }

    fn from_engine(resolution: sb_engine::UnknownResolution) -> Self {
        match resolution {
            sb_engine::UnknownResolution::MarkedSent => Self::MarkedSent,
            sb_engine::UnknownResolution::SendAgain => Self::SendAgain,
            sb_engine::UnknownResolution::KeptAsDraft => Self::KeptAsDraft,
        }
    }
}

/// What `resolve_unknown_send` answers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedUnknown {
    pub receipt: Receipt,
    pub resolution: UnknownResolution,
    pub new_attempt_id: Option<String>,
}

impl Core {
    /// `send_draft(draft_id, revision_id, acks)` (spec/07): queue the
    /// draft's current revision as a `held` attempt; a repeated key
    /// returns its receipt. A non-current revision, a `sent` or
    /// `discarded` draft, a live or already-sent attempt, and a
    /// recipient the recipient check blocks are `Conflict`; the last
    /// names `recipient_fence`, whatever the `acks`. `acks` carries the
    /// cross-account acknowledgement.
    pub async fn send_draft(
        &self,
        idempotency_key: &str,
        draft_id: &str,
        revision_id: &str,
        acks: Vec<String>,
    ) -> Result<SendQueued, CoreError> {
        let queued = self
            .engine()
            .send_draft(idempotency_key, draft_id, revision_id, &acks)
            .await?;
        Ok(SendQueued {
            receipt: Receipt::from_engine(queued.receipt()),
            attempt_id: queued.attempt_id().to_owned(),
        })
    }

    /// `schedule_send(draft_id, revision_id, acks, send_at,
    /// unless_answered)` (spec/07): [`Core::send_draft`] for a time the
    /// user chose, in UTC milliseconds. A time that isn't ahead, or is
    /// more than a year ahead, is `InvalidInput`, and so is
    /// `unless_answered` for a draft that isn't a reply.
    pub async fn schedule_send(
        &self,
        idempotency_key: &str,
        draft_id: &str,
        revision_id: &str,
        acks: Vec<String>,
        send_at_ms: i64,
        unless_answered: bool,
    ) -> Result<SendQueued, CoreError> {
        let schedule = sb_engine::SendSchedule {
            at: sb_engine::Timestamp::from_millis(send_at_ms),
            unless_answered,
        };
        let queued = self
            .engine()
            .schedule_send(idempotency_key, draft_id, revision_id, &acks, schedule)
            .await?;
        Ok(SendQueued {
            receipt: Receipt::from_engine(queued.receipt()),
            attempt_id: queued.attempt_id().to_owned(),
        })
    }

    /// `send_scheduled_now(attempt_id)` (spec/07): a scheduled attempt
    /// still `held`, missed or not, becomes `queued`. Any other attempt
    /// is `Conflict`; an unknown one is `NotFound`.
    pub async fn send_scheduled_now(
        &self,
        idempotency_key: &str,
        attempt_id: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .send_scheduled_now(idempotency_key, attempt_id)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `set_reply_reminder(attempt_id, remind_at)` (spec/07): remind the
    /// user at that time, in UTC milliseconds, if nobody has answered the
    /// attempt by then; without a time, end its reminder.
    pub async fn set_reply_reminder(
        &self,
        idempotency_key: &str,
        attempt_id: &str,
        remind_at_ms: Option<i64>,
    ) -> Result<Receipt, CoreError> {
        let remind_at = remind_at_ms.map(sb_engine::Timestamp::from_millis);
        let receipt = self
            .engine()
            .set_reply_reminder(idempotency_key, attempt_id, remind_at)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `cross_account_notice(draft_id, revision_id)` (spec/07): the
    /// cross-account warning for that revision of a reply or reply-all,
    /// or `None` when none applies (spec/05). A revision that isn't the
    /// draft's current one is `Conflict`; an unknown draft is
    /// `NotFound`. The acknowledgement is the token `send_draft`'s
    /// `acks` takes for the same revision.
    pub async fn cross_account_notice(
        &self,
        draft_id: &str,
        revision_id: &str,
    ) -> Result<Option<CrossAccountNotice>, CoreError> {
        let notice = self
            .engine()
            .cross_account_notice(draft_id, revision_id)
            .await?;
        Ok(notice.map(|notice| CrossAccountNotice {
            source_account_id: notice.source_account_id,
            route_account_id: notice.route_account_id,
            ack: notice.ack,
        }))
    }

    /// `recipient_fence(draft_id, revision_id)` (spec/07 "Other
    /// queries", spec/05 "Recipient check"): which recipients of the
    /// draft's current revision are blocked for its route's account,
    /// each with the sending accounts it has written to. A revision
    /// without a route blocks nothing yet; a revision that isn't the
    /// draft's current one is `Conflict`, an unknown draft `NotFound`.
    pub async fn recipient_fence(
        &self,
        draft_id: &str,
        revision_id: &str,
    ) -> Result<RecipientFence, CoreError> {
        let fence = self.engine().recipient_fence(draft_id, revision_id).await?;
        Ok(RecipientFence {
            ready: fence.ready,
            blocked: fence
                .blocked
                .into_iter()
                .map(|recipient| BlockedRecipient {
                    address: recipient.address,
                    account_ids: recipient.account_ids,
                })
                .collect(),
        })
    }

    /// `recipient_allowances()` (spec/07 "Other queries"): every
    /// allowance, ordered by account then canonical address, for
    /// Settings (spec/05 "Recipient check").
    pub async fn recipient_allowances(&self) -> Result<Vec<RecipientAllowance>, CoreError> {
        let allowances = self.engine().recipient_allowances().await?;
        Ok(allowances
            .into_iter()
            .map(|allowance| RecipientAllowance {
                account_id: allowance.account_id,
                address: allowance.address,
                created_at_ms: allowance.created_at.as_millis(),
            })
            .collect())
    }

    /// `allow_recipient(account_id, address)` (spec/07 "Commands",
    /// spec/05 "Recipient check"): one command under an idempotency
    /// key; a repeated key returns the stored receipt. Allowing an
    /// allowed address writes nothing; the receipt says whether this
    /// call changed anything. The local archive is `InvalidInput`, an
    /// unknown account `NotFound`.
    pub async fn allow_recipient(
        &self,
        idempotency_key: &str,
        account_id: &str,
        address: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .allow_recipient(idempotency_key, account_id, address)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `remove_recipient_allowance(account_id, address)` (spec/07
    /// "Commands", spec/05 "Recipient check"): revoke an allowance,
    /// so the block applies again. An address that isn't allowed is
    /// `NotFound`; the local archive `InvalidInput`.
    pub async fn remove_recipient_allowance(
        &self,
        idempotency_key: &str,
        account_id: &str,
        address: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .remove_recipient_allowance(idempotency_key, account_id, address)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `cancel_send(attempt_id)` (spec/07 "Commands"): a `held` or
    /// `queued` attempt becomes `cancelled` and its draft returns to
    /// `editing` while the attempt's revision is still current. Any
    /// other state is `Conflict`; an unknown attempt is `NotFound`.
    pub async fn cancel_send(
        &self,
        idempotency_key: &str,
        attempt_id: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .cancel_send(idempotency_key, attempt_id)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `resolve_unknown_send(attempt_id, resolution)` (spec/07): record
    /// the user's answer to an unresolved `outcome_unknown` attempt,
    /// exactly once. `marked_sent` moves its `unknown` recipients to
    /// `sent`, counts them and sets the draft `sent`; `kept_as_draft`
    /// returns the draft to `editing`; `send_again` queues a new attempt.
    /// A second resolution is `Conflict`.
    pub async fn resolve_unknown_send(
        &self,
        idempotency_key: &str,
        attempt_id: &str,
        resolution: UnknownResolution,
    ) -> Result<ResolvedUnknown, CoreError> {
        let resolved = self
            .engine()
            .resolve_unknown_send(idempotency_key, attempt_id, resolution.into_engine())
            .await?;
        Ok(ResolvedUnknown {
            receipt: Receipt::from_engine(resolved.receipt()),
            resolution: UnknownResolution::from_engine(resolved.resolution()),
            new_attempt_id: resolved.new_attempt_id().map(str::to_owned),
        })
    }

    /// `confirm_send_route(attempt_id)` (spec/07): a `queued` attempt
    /// adopts the account's current generation. An unsendable identity
    /// or any other state is `Conflict`.
    pub async fn confirm_send_route(
        &self,
        idempotency_key: &str,
        attempt_id: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .confirm_send_route(idempotency_key, attempt_id)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `retry_rejected_recipients(attempt_id)` (spec/07): refused for a
    /// Proton attempt; nothing is sent.
    pub async fn retry_rejected_recipients(
        &self,
        idempotency_key: &str,
        attempt_id: &str,
    ) -> Result<Receipt, CoreError> {
        let receipt = self
            .engine()
            .retry_rejected_recipients(idempotency_key, attempt_id)
            .await?;
        Ok(Receipt::from_engine(&receipt))
    }

    /// `out_box()` (spec/07 "Other queries"): every live attempt, then
    /// the last 30 days' history, each newest first by update time, each
    /// row carrying the latest Proton evidence observed since launch
    /// (spec/05 step 6).
    pub async fn out_box(&self) -> Result<OutBox, CoreError> {
        Ok(OutBox::from_engine(self.engine().out_box().await?))
    }
}

#[cfg(test)]
mod tests;
