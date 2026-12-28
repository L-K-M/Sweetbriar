//! IMAP sync's composition (spec/04 "Sync loop"): the store's sync
//! reads and writes re-exported for the engine (spec/01 rule 3), and
//! the mapping of one fetched header-fields literal onto
//! `message_headers` columns through the MIME leaf, in the shapes the
//! import path gives `d_message_summary` (one encoding for both).

use sb_mime::{Limits, MailboxAddress};
pub use sb_store::sync::{
    ClaimedImapIntent, EpochChangeStats, EpochCheck, FlagSweepStats, HeaderBatch, HeaderBatchStats,
    HeaderColumns, IdentityCheckStats, ImapBody, ImapBodyCommit, ImapCoverage, ImapFilingOp,
    ImapIntentAction, ImapIntentTarget, ImapMailboxCoverage, InventoryStats, MAX_FLAG_SWEEP_ROWS,
    MAX_HEADER_BATCH, MAX_HEADER_BATCH_BYTES, MAX_PENDING_BODIES, MailboxCursor, ObservedMailbox,
    PendingImapBody, Reconciled, SweptFlags, SyncTarget, SyncedFlags, SyncedHeader,
    apply_flag_sweep, apply_identity_check, check_epoch, claim_next_imap_intent,
    commit_header_batch, commit_imap_body, finish_imap_filing, imap_account,
    imap_account_generation, imap_coverage, imap_destination, imap_intent_evidence,
    imap_intent_target, mailbox_cursor, open_epoch_change_event, pending_imap_bodies,
    plan_imap_filing, plan_imap_flag_intents, plan_imap_move_undo, quarantine_imap_occurrence,
    quarantine_occurrence_intents, reconcile_mailboxes, record_imap_evidence, record_inventory,
    recover_imap_intents, resolve_epoch_change, resolve_imap_breaker_event, sync_targets,
};

use crate::acquire::{addresses, strings};

/// The `message_headers` columns of one fetched header-fields literal
/// (spec/04 step 3). The literal is parsed as a message with no body;
/// one the parser cannot read yields no columns, and the caller still
/// stores the literal itself. `Delivered-To` and `X-Original-To` both
/// land in `delivered_to_json` (spec/02).
pub fn header_columns(raw_fields: &[u8]) -> HeaderColumns {
    let outcome = sb_mime::parse(&with_blank_line(raw_fields), &Limits::default());
    let Some(summary) = outcome.summary() else {
        return HeaderColumns::default();
    };
    let owned = |text: Option<&str>| text.map(str::to_owned);
    HeaderColumns {
        header_message_id: owned(summary.message_id()),
        subject: owned(summary.subject()),
        from_json: summary
            .from()
            .and_then(|from| addresses(std::slice::from_ref::<MailboxAddress>(from))),
        reply_to_json: addresses(summary.reply_to()),
        to_json: addresses(summary.to()),
        cc_json: addresses(summary.cc()),
        delivered_to_json: strings(summary.delivered_to()),
        date_header: summary.date().map(|date| date.as_millis()),
        in_reply_to: owned(summary.in_reply_to()),
        references_json: strings(summary.references()),
        list_id: owned(summary.list_id()),
        automatic: Some(summary.automatic()),
    }
}

/// A fetched `HEADER.FIELDS` literal normally ends with the blank line
/// that closes a header section; add one when it does not, so the
/// parser never reads a header as body.
fn with_blank_line(raw_fields: &[u8]) -> Vec<u8> {
    let mut message = raw_fields.to_vec();
    if !(message.ends_with(b"\r\n\r\n") || message.ends_with(b"\n\n")) {
        if !message.is_empty() && !message.ends_with(b"\n") {
            message.extend_from_slice(b"\r\n");
        }
        message.extend_from_slice(b"\r\n");
    }
    message
}

#[cfg(test)]
mod tests;

/// The `X-Pm-Internal-Id` a header literal carries, as the engine's
/// `proton_bridge` policy reads it (spec/04 step 4's identity check).
pub fn provider_key_of(raw_fields: &[u8]) -> Option<String> {
    raw_fields.split(|&byte| byte == b'\n').find_map(|line| {
        let line = line.strip_suffix(b"\r").unwrap_or(line);
        let (name, value) = split_header(line)?;
        if name.eq_ignore_ascii_case(b"x-pm-internal-id") {
            Some(String::from_utf8_lossy(value).trim().to_owned())
        } else {
            None
        }
    })
}

/// One header line as `(name, value)`, with the name lowercased by
/// the caller's comparison and the value's leading space removed.
fn split_header(line: &[u8]) -> Option<(&[u8], &[u8])> {
    let colon = line.iter().position(|&byte| byte == b':')?;
    let (name, value) = line.split_at(colon);
    Some((name, value[1..].strip_prefix(b" ").unwrap_or(&value[1..])))
}
