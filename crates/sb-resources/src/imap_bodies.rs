//! IMAP body acquisition composition (spec/04 "Sync loop" step 4): the
//! store's body writes re-exported for the engine (spec/01 rule 3), and
//! one function that checks a fetched body against what the message's
//! headers say, publishes it and commits it in one write.
//!
//! The engine fetches; this module decides whether the bytes belong to
//! the message (the policy's identity check), publishes the original,
//! parses its header block and summary, and commits it.

use sb_mime::Limits;
use sb_store::{ObjectStore, StoreError, Timestamp, WritePriority, await_write};

use crate::proton_bodies::header_block;
use crate::sync::header_columns;
use crate::{Resources, acquire};

pub use sb_store::sync::{
    ImapBody, ImapBodyCommit, ImapCoverage, ImapMailboxCoverage, MAX_PENDING_BODIES,
    PendingImapBody, commit_imap_body, imap_coverage, imap_open_state, pending_imap_bodies,
};

/// What a fetched body must show to belong to its message (spec/04
/// step 4's identity check, by policy).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BodyExpectation {
    /// `proton_bridge`: the fetched header's provider id must equal
    /// this key.
    ProviderKey(String),
    /// `generic_imap`: the fetched message's `Message-ID` and `Date`
    /// must equal the stored `message_headers` values. One the stored
    /// headers lack must be missing from the message too: plenty of mail
    /// has no `Message-ID`.
    Headers {
        message_id: Option<String>,
        /// Epoch milliseconds, as `message_headers.date_header`.
        date: Option<i64>,
    },
}

/// Why a fetched body did not become a commit.
#[derive(Debug, Clone)]
pub enum ImapBodyFailure {
    /// The bytes are not the message's: the caller quarantines the
    /// occurrence's intents and resyncs the mailbox's headers.
    Mismatch,
    /// The object store or the commit failed; the caller retries.
    Store(StoreError),
}

impl From<StoreError> for ImapBodyFailure {
    fn from(error: StoreError) -> Self {
        Self::Store(error)
    }
}

/// One fetched IMAP body, as the transport left it.
#[derive(Debug, Clone)]
pub struct FetchedImapBody {
    pub account_id: String,
    pub message_id: i64,
    /// The occurrence it came from, as `<mailbox>/<epoch>/<uid>`.
    pub source_ref: String,
    pub bytes: Vec<u8>,
}

/// Check one fetched body against `expectation`, publish it and commit
/// it (spec/04 "Sync loop" step 4). A body that fails the check is
/// never published, so nothing of another message's bytes enters the
/// store.
pub fn acquire_imap_body(
    resources: &Resources,
    body: FetchedImapBody,
    expectation: &BodyExpectation,
    now: Timestamp,
) -> Result<ImapBodyCommit, ImapBodyFailure> {
    let raw_header = header_block(&body.bytes);
    if !matches(expectation, raw_header) {
        return Err(ImapBodyFailure::Mismatch);
    }
    let columns = header_columns(raw_header);
    let summary = acquire::summary(&sb_mime::parse(&body.bytes, &Limits::default()));
    let object = resources.store.objects().publish(body.bytes.as_slice())?;
    let imap = ImapBody {
        account_id: body.account_id,
        message_id: body.message_id,
        object,
        source_ref: body.source_ref,
        raw_header: raw_header.to_vec(),
        columns,
        summary,
    };
    let committed = resources.write(WritePriority::Sync, move |tx| {
        commit_imap_body(tx, &imap, now)
    });
    Ok(await_write(committed)?)
}

/// Whether the fetched bytes are the message's, by the policy's rule.
fn matches(expectation: &BodyExpectation, raw_header: &[u8]) -> bool {
    match expectation {
        BodyExpectation::ProviderKey(key) => {
            crate::sync::provider_key_of(raw_header).as_deref() == Some(key.as_str())
        }
        BodyExpectation::Headers { message_id, date } => {
            // Read as the stored ones were, so that a malformed field is
            // the same on both sides.
            let found = header_columns(raw_header);
            found.header_message_id == *message_id && found.date_header == *date
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn headers_match_with_what_they_lack() {
        const ID: &str = "Message-ID: <a@example.test>\r\n";
        const DATE: &str = "Date: Mon, 2 Nov 2026 09:15:02 +0000\r\n";
        let known = |id: bool, date: bool| BodyExpectation::Headers {
            message_id: id.then(|| "a@example.test".to_owned()),
            date: date.then_some(1_793_610_902_000),
        };
        let header = |id: bool, date: bool| {
            let field = |shown: bool, line: &'static str| if shown { line } else { "" };
            format!("Subject: s\r\n{}{}\r\n", field(id, ID), field(date, DATE)).into_bytes()
        };
        let cases = [(true, true), (true, false), (false, true), (false, false)];
        for stored in cases {
            for fetched in cases {
                assert_eq!(
                    matches(&known(stored.0, stored.1), &header(fetched.0, fetched.1)),
                    stored == fetched,
                    "{stored:?} {fetched:?}"
                );
            }
        }
        let other = b"Message-ID: <b@example.test>\r\n\r\n";
        assert!(!matches(&known(true, false), other));
    }
}
