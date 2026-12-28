//! Draft command and query tests through the engine's public API
//! (M1.9a2, spec/02 "Drafts", spec/05, spec/07): receipts and replay,
//! the same-base `Conflict`, publication ordering, the NULL route,
//! the live-attempt refusal, a dropped caller's commit, stored
//! corruption and crash cuts that reach inside the write
//! transactions through the draft-write hook (spec/11).

use std::collections::BTreeMap;
use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use sb_resources::{ReaderAddress, ReplySource, StoreError, WritePriority};
use sb_test_support::{CutFs, ScratchDir, block_on, real_fs};

use super::{
    DraftWriteHook, DraftWritePoint, forward_body, forward_subject, reply_body, reply_subject,
};
use crate::{
    AttemptState, ComposeFormat, DraftAttachment, DraftContent, DraftRecipient, DraftSource,
    DraftState, Engine, EngineError, LiveAttempt,
};

/// An engine over a fresh scratch data root, with its scratch dir
/// kept alive for the test.
fn scratch_engine(label: &str) -> (ScratchDir, Engine) {
    let scratch = ScratchDir::new(label);
    let engine = block_on(Engine::open(scratch.path().join("store"))).expect("the engine opens");
    (scratch, engine)
}

/// One save's content: plain flowed text with one recipient, the
/// fields each test overrides.
fn content(subject: &str) -> DraftContent {
    DraftContent {
        identity_id: None,
        format: ComposeFormat::Plain,
        plain_flowed: true,
        subject: subject.to_owned(),
        to: vec![DraftRecipient {
            address: "to@example.test".to_owned(),
            name: Some("To".to_owned()),
        }],
        cc: vec![],
        bcc: vec![],
        body_source: "the source text".to_owned(),
        attachments: vec![],
    }
}

fn create(engine: &Engine, source: DraftSource) -> crate::DraftCreated {
    block_on(engine.create_draft(&engine.new_idempotency_key(), source)).unwrap()
}

fn save(
    engine: &Engine,
    draft_id: &str,
    base: Option<&str>,
    content: DraftContent,
) -> crate::DraftSaved {
    block_on(engine.save_draft(&engine.new_idempotency_key(), draft_id, base, content)).unwrap()
}

/// A sending account's identity and a source row, so a draft can hold
/// a real route, reply/forward contexts can resolve, and a live send
/// attempt can be planted (the send machinery is M4's).
fn seed(engine: &Engine) {
    block_on(engine.resources().write(WritePriority::User, |tx| {
        tx.execute_batch(
            "INSERT INTO accounts (account_id, kind, provider, display_name, state, sort_order, created_at)
             VALUES ('acct-1', 'imap', 'generic_imap', 'Sender', 'active', 1, 0);
             INSERT INTO identities (identity_id, account_id, email, display_name, is_default, sendable)
             VALUES ('ident-1', 'acct-1', 'me@example.test', 'Me', 1, 'validated');
             INSERT INTO mailboxes (mailbox_id, account_id, remote_name, kind, selectable, sync_state)
             VALUES (7, 'acct-1', 'Inbox', 'folder', 1, 'synced');
             INSERT INTO logical_messages (message_id, account_id, created_at)
             VALUES (9, 'acct-1', 0);
             INSERT INTO occurrences (occurrence_id, account_id, mailbox_id, message_id,
                 first_seen_at, last_seen_at, state)
             VALUES (11, 'acct-1', 7, 9, 0, 0, 'present');",
        )
        .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();
}

/// One `send_attempts` row on a routed revision (spec/02).
fn plant_attempt(
    engine: &Engine,
    attempt_id: &str,
    draft_id: &str,
    revision_id: &str,
    state: &str,
) {
    let sql = format!(
        "INSERT INTO send_attempts (attempt_id, draft_id, revision_id, account_id,
            config_generation, identity_id, mime_sha256, message_id_header,
            envelope_from, state, sent_copy, created_at, updated_at)
         VALUES ('{attempt_id}', '{draft_id}', '{revision_id}', 'acct-1', 1, 'ident-1',
            '401a4499cbe890fe7f85964ac62bb63527c3768036ea79bf32c5e43e7ba24bd2',
            '<{attempt_id}@example.test>', 'me@example.test', '{state}', 'server_saves', 0, 0)"
    );
    block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute_batch(&sql)
            .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();
}

fn set_attempt_state(engine: &Engine, attempt_id: &str, state: &str) {
    let sql =
        format!("UPDATE send_attempts SET state = '{state}' WHERE attempt_id = '{attempt_id}'");
    block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute_batch(&sql)
            .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();
}

/// The stored `idempotency_key → result_json` rows, so a crash-cut
/// check can see exactly which commands committed.
fn stored_receipts(engine: &Engine) -> BTreeMap<String, String> {
    engine
        .resources()
        .read(|tx| {
            tx.prepare("SELECT idempotency_key, result_json FROM command_receipts")
                .map_err(|e| StoreError::internal(e.to_string()))?
                .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
                .map_err(|e| StoreError::internal(e.to_string()))?
                .collect::<Result<_, _>>()
                .map_err(|e| StoreError::internal(e.to_string()))
        })
        .unwrap()
}

/// The draft's revision ids in sequence order.
fn revision_ids(engine: &Engine, draft_id: &str) -> Vec<String> {
    let id = draft_id.to_owned();
    engine
        .resources()
        .read(move |tx| {
            tx.prepare("SELECT revision_id FROM draft_revisions WHERE draft_id = ?1 ORDER BY seq")
                .map_err(|e| StoreError::internal(e.to_string()))?
                .query_map([id], |row| row.get(0))
                .map_err(|e| StoreError::internal(e.to_string()))?
                .collect::<Result<_, _>>()
                .map_err(|e| StoreError::internal(e.to_string()))
        })
        .unwrap()
}

/// A revision id out of a `{"revision_id": ...}` receipt body.
fn receipt_revision_id(result_json: &str) -> String {
    serde_json::from_str::<serde_json::Value>(result_json).unwrap()["revision_id"]
        .as_str()
        .unwrap()
        .to_owned()
}

/// Create, save twice and discard, with each receipt and both queries
/// asserted in between.
#[test]
fn create_save_and_discard_through_the_engine() {
    let (_scratch, engine) = scratch_engine("engine-draft-happy");
    let created = create(&engine, DraftSource::New);
    let draft_id = created.draft_id().to_owned();
    assert_eq!(created.receipt().command(), "create_draft");
    assert_eq!(
        created.receipt().result_json(),
        format!("{{\"draft_id\":\"{draft_id}\"}}")
    );

    // drafts() lists the editing draft; it has no revision yet.
    let listed = block_on(engine.drafts()).unwrap();
    assert_eq!(listed.len(), 1);
    let summary = &listed[0];
    assert_eq!(summary.draft_id, draft_id);
    assert_eq!(summary.state, DraftState::Editing);
    assert!(summary.subject.is_empty());
    assert_eq!(summary.account_id, None);
    assert_eq!(summary.identity_id, None);
    assert_eq!(summary.attempt, None);
    assert!(
        block_on(engine.draft(&draft_id))
            .unwrap()
            .revision
            .is_none()
    );

    // The first save answers the revision's receipt.
    let saved = save(&engine, &draft_id, None, content("first"));
    assert_eq!(saved.receipt().command(), "save_draft");
    assert_eq!(
        saved.receipt().result_json(),
        format!("{{\"revision_id\":\"{}\"}}", saved.revision_id())
    );
    let revision_id = saved.revision_id().to_owned();
    let revision = block_on(engine.draft(&draft_id)).unwrap().revision.unwrap();
    assert_eq!(revision.revision_id, revision_id);
    assert_eq!(revision.seq, 1);
    assert_eq!(revision.base_revision_id, None);
    assert_eq!(revision.subject, "first");
    assert_eq!(revision.format, ComposeFormat::Plain);
    assert!(revision.plain_flowed);
    assert_eq!(
        revision.to,
        [DraftRecipient {
            address: "to@example.test".to_owned(),
            name: Some("To".to_owned()),
        }]
    );
    assert_eq!(block_on(engine.drafts()).unwrap()[0].subject, "first");

    // A second save over the current revision lands seq 2.
    let second = save(&engine, &draft_id, Some(&revision_id), content("second"));
    let revision = block_on(engine.draft(&draft_id)).unwrap().revision.unwrap();
    assert_eq!(revision.revision_id, second.revision_id());
    assert_eq!(revision.seq, 2);
    assert_eq!(
        revision.base_revision_id.as_deref(),
        Some(revision_id.as_str())
    );
    assert_eq!(revision.subject, "second");

    // Discard answers its receipt, unlists the draft and keeps it
    // readable as `discarded`.
    let receipt = block_on(engine.discard_draft(&engine.new_idempotency_key(), &draft_id)).unwrap();
    assert_eq!(receipt.command(), "discard_draft");
    assert_eq!(
        receipt.result_json(),
        format!("{{\"draft_id\":\"{draft_id}\"}}")
    );
    assert!(block_on(engine.drafts()).unwrap().is_empty());
    assert_eq!(
        block_on(engine.draft(&draft_id)).unwrap().state,
        DraftState::Discarded
    );
    block_on(engine.shutdown()).unwrap();
}

/// Reply, reply-all and forward contexts resolve through the command;
/// an unknown source occurrence is `NotFound`.
#[test]
fn a_reply_or_forward_context_resolves_through_the_engine() {
    let (_scratch, engine) = scratch_engine("engine-draft-context");
    seed(&engine);
    // A forward needs its original's body.
    seed_source(
        &engine,
        Some(b"From: sender@example.test\nSubject: hello\n\noriginal\n"),
    );

    for (source, draft_id, reply, forward) in [
        (
            DraftSource::Reply { occurrence_id: 11 },
            "r",
            Some(11),
            None,
        ),
        (
            DraftSource::ReplyAll { occurrence_id: 11 },
            "ra",
            Some(11),
            None,
        ),
        (
            DraftSource::Forward { occurrence_id: 11 },
            "f",
            None,
            Some(9),
        ),
    ] {
        let created = create(&engine, source);
        let draft = block_on(engine.draft(created.draft_id())).unwrap();
        assert_eq!(
            (draft.reply_to_occurrence_id, draft.forward_of_message_id),
            (reply, forward),
            "{draft_id}"
        );
        // The reply line's account (spec/07 `reply_account_id`): the
        // answered occurrence's, for replies only.
        let expected_account = reply.map(|_| "acct-1".to_owned());
        assert_eq!(draft.reply_account_id, expected_account, "{draft_id}");
    }
    let fresh = create(&engine, DraftSource::New);
    let fresh = block_on(engine.draft(fresh.draft_id())).unwrap();
    assert_eq!(fresh.reply_account_id, None);
    for source in [
        DraftSource::Reply { occurrence_id: 404 },
        DraftSource::ReplyAll { occurrence_id: 404 },
        DraftSource::Forward { occurrence_id: 404 },
    ] {
        match block_on(engine.create_draft(&engine.new_idempotency_key(), source)) {
            Err(EngineError::NotFound { what }) => assert_eq!(what, "occurrence 404"),
            other => panic!("an unknown source must be NotFound, got {other:?}"),
        }
    }
    block_on(engine.shutdown()).unwrap();
}

/// A draft saves and reopens with no sending account: the revision's
/// route stays NULL (spec/02).
#[test]
fn a_draft_saves_and_reopens_with_no_sending_identity() {
    let (scratch, engine) = scratch_engine("engine-draft-null-route");
    let root = scratch.path().join("store");
    let created = create(&engine, DraftSource::New);
    let draft_id = created.draft_id().to_owned();
    let mut unrouted = content("hello there");
    unrouted.format = ComposeFormat::Markdown;
    unrouted.plain_flowed = false;
    unrouted.cc = vec![DraftRecipient {
        address: "cc@example.test".to_owned(),
        name: None,
    }];
    save(&engine, &draft_id, None, unrouted);
    block_on(engine.shutdown()).unwrap();

    let engine = block_on(Engine::open(&root)).unwrap();
    let draft = block_on(engine.draft(&draft_id)).unwrap();
    assert_eq!(draft.state, DraftState::Editing);
    assert_eq!(draft.attempt, None);
    let revision = draft.revision.unwrap();
    assert_eq!(revision.seq, 1);
    assert_eq!(revision.account_id, None);
    assert_eq!(revision.identity_id, None);
    assert_eq!(revision.format, ComposeFormat::Markdown);
    assert!(!revision.plain_flowed);
    assert_eq!(revision.subject, "hello there");

    // The sidebar row shows the same NULL route.
    let listed = block_on(engine.drafts()).unwrap();
    assert_eq!(listed.len(), 1);
    let summary = &listed[0];
    assert_eq!(summary.draft_id, draft_id);
    assert_eq!(summary.subject, "hello there");
    assert_eq!(summary.account_id, None);
    assert_eq!(summary.identity_id, None);
    block_on(engine.shutdown()).unwrap();
}

/// Two saves over one base racing on the writer: exactly one wins and
/// the loser is `Conflict` (spec/02, 05).
#[test]
fn concurrent_saves_on_the_same_base_conflict() {
    let (_scratch, engine) = scratch_engine("engine-draft-race");
    let created = create(&engine, DraftSource::New);
    let draft_id = created.draft_id().to_owned();
    let first = save(&engine, &draft_id, None, content("base"));
    let base = first.revision_id().to_owned();

    let (key_a, key_b) = (engine.new_idempotency_key(), engine.new_idempotency_key());
    let (id, base) = (draft_id.as_str(), base.as_str());
    let (one, two) = std::thread::scope(|scope| {
        let a = scope.spawn(|| block_on(engine.save_draft(&key_a, id, Some(base), content("one"))));
        let b = scope.spawn(|| block_on(engine.save_draft(&key_b, id, Some(base), content("two"))));
        (a.join().unwrap(), b.join().unwrap())
    });
    let (saved, conflicts): (Vec<_>, Vec<_>) = [one, two].into_iter().partition(|r| r.is_ok());
    assert_eq!(saved.len(), 1, "both saves landed: {conflicts:?}");
    for result in &conflicts {
        assert!(
            matches!(result, Err(EngineError::Conflict { .. })),
            "the loser must be Conflict: {result:?}"
        );
    }

    // The winner's revision is current, at seq 2 over the shared base.
    let revision = block_on(engine.draft(&draft_id)).unwrap().revision.unwrap();
    assert_eq!(
        revision.revision_id,
        saved[0].as_ref().unwrap().revision_id()
    );
    assert_eq!(revision.seq, 2);
    assert_eq!(revision.base_revision_id.as_deref(), Some(base));
    assert!(["one", "two"].contains(&revision.subject.as_str()));
    block_on(engine.shutdown()).unwrap();
}

/// An attachment's object exists and is referenced only after
/// publication: the save's transaction spends its reservation, so a
/// `PublishedObject` this store never reserved conflicts before any
/// reference lands (spec/02, spec/03).
#[test]
fn an_attachment_is_published_before_the_revision_references_it() {
    let (scratch, engine) = scratch_engine("engine-draft-attachments");
    let root = scratch.path().join("store");
    let created = create(&engine, DraftSource::New);
    let draft_id = created.draft_id().to_owned();

    let bytes = b"attachment one".as_slice();
    let object = block_on(engine.publish_draft_attachment(Cursor::new(bytes))).unwrap();
    let mut with_file = content("with file");
    with_file.attachments = vec![DraftAttachment::New {
        object: std::sync::Arc::new(object),
        filename: "one.txt".to_owned(),
        media_type: "text/plain".to_owned(),
        content_id: None,
    }];
    let saved = save(&engine, &draft_id, None, with_file);

    let revision = block_on(engine.draft(&draft_id)).unwrap().revision.unwrap();
    assert_eq!(revision.attachments.len(), 1);
    let reference = &revision.attachments[0];
    assert_eq!(reference.filename, "one.txt");
    assert_eq!(reference.media_type, "text/plain");
    assert_eq!(reference.size, bytes.len() as u64);

    // The referenced object is a published file whose bytes round-trip.
    let sha = &reference.object_sha256;
    let path = root
        .join("objects/sha256")
        .join(&sha[..2])
        .join(&sha[2..4])
        .join(sha);
    assert!(path.is_file(), "{sha} has no published object");
    assert_eq!(std::fs::read(&path).unwrap(), bytes);

    // An object published on another store carries a reservation this
    // store never made: referencing it is `Conflict`, and no revision
    // records it.
    let (_other_scratch, other) = scratch_engine("engine-draft-foreign");
    let foreign = block_on(other.publish_draft_attachment(Cursor::new(bytes))).unwrap();
    let mut bad = content("foreign");
    bad.attachments = vec![DraftAttachment::New {
        object: std::sync::Arc::new(foreign),
        filename: "foreign.txt".to_owned(),
        media_type: "text/plain".to_owned(),
        content_id: None,
    }];
    let key = engine.new_idempotency_key();
    match block_on(engine.save_draft(&key, &draft_id, Some(saved.revision_id()), bad)) {
        Err(EngineError::Conflict { .. }) => {}
        other_result => panic!("a foreign reservation must conflict: {other_result:?}"),
    }
    let revision = block_on(engine.draft(&draft_id)).unwrap().revision.unwrap();
    assert_eq!(revision.revision_id, saved.revision_id());
    assert_eq!(revision_ids(&engine, &draft_id).len(), 1);
    block_on(other.shutdown()).unwrap();
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn shared_publication_replays_but_cannot_fund_a_fresh_save() {
    let (_scratch, engine) = scratch_engine("engine-shared-draft-publication");
    let draft = create(&engine, DraftSource::New);
    let object = Arc::new(block_on(engine.publish_draft_attachment(Cursor::new(b"file"))).unwrap());
    let request = || {
        let mut request = content("file");
        request.attachments.push(DraftAttachment::New {
            object: Arc::clone(&object),
            filename: "file.txt".into(),
            media_type: "text/plain".into(),
            content_id: None,
        });
        request
    };
    let key = engine.new_idempotency_key();
    let first = block_on(engine.save_draft(&key, draft.draft_id(), None, request())).unwrap();
    let replay = block_on(engine.save_draft(&key, draft.draft_id(), None, request())).unwrap();
    assert_eq!(first.receipt(), replay.receipt());
    assert_eq!(first.revision_id(), replay.revision_id());
    assert!(matches!(
        block_on(engine.save_draft(
            &engine.new_idempotency_key(),
            draft.draft_id(),
            Some(first.revision_id()),
            request()
        )),
        Err(EngineError::Conflict { .. })
    ));
    assert_eq!(revision_ids(&engine, draft.draft_id()).len(), 1);
    block_on(engine.shutdown()).unwrap();
}

/// `republish_draft_attachment` (spec/07): a stored reference from an
/// older, noncurrent revision republishes through the counted
/// blocking path as a fresh publication whose own reservation a fresh
/// draft's save spends once. Wrong metadata denies typed: a revision
/// the draft does not have is `NotFound`, a reference that is not a
/// member is `Conflict`.
#[test]
fn an_old_revision_republishes_into_a_fresh_draft() {
    let (_scratch, engine) = scratch_engine("engine-draft-republish");
    let source = create(&engine, DraftSource::New);
    let object = block_on(engine.publish_draft_attachment(Cursor::new(b"file"))).unwrap();
    let sha = object.id().sha256_hex();
    let mut first = content("first");
    first.attachments = vec![DraftAttachment::New {
        object: Arc::new(object),
        filename: "file.txt".to_owned(),
        media_type: "text/plain".to_owned(),
        content_id: None,
    }];
    let saved = save(&engine, source.draft_id(), None, first);
    let reference = block_on(engine.draft(source.draft_id()))
        .unwrap()
        .revision
        .unwrap()
        .attachments[0]
        .clone();

    // The head advances; the saved revision is immutable history but
    // still authorizes a copy.
    save(
        &engine,
        source.draft_id(),
        Some(saved.revision_id()),
        content("second"),
    );
    let copy = block_on(engine.republish_draft_attachment(
        source.draft_id(),
        saved.revision_id(),
        reference.clone(),
    ))
    .unwrap();
    assert_eq!(copy.id().sha256_hex(), sha);
    assert_eq!(copy.id().byte_length(), 4);

    // The fresh publication's own reservation spends once into a new draft.
    let target = create(&engine, DraftSource::New);
    let mut with_copy = content("copy");
    with_copy.attachments = vec![DraftAttachment::New {
        object: Arc::new(copy),
        filename: "file.txt".to_owned(),
        media_type: "text/plain".to_owned(),
        content_id: None,
    }];
    let copied = save(&engine, target.draft_id(), None, with_copy);
    let stored = block_on(engine.draft(target.draft_id()))
        .unwrap()
        .revision
        .unwrap()
        .attachments;
    assert_eq!(stored.len(), 1);
    assert_eq!(stored[0], reference);

    match block_on(engine.republish_draft_attachment(
        source.draft_id(),
        copied.revision_id(),
        reference.clone(),
    )) {
        Err(EngineError::NotFound { .. }) => {}
        other => panic!("a foreign revision must be NotFound: {other:?}"),
    }
    let mut wrong = reference.clone();
    wrong.filename = "other.txt".to_owned();
    match block_on(engine.republish_draft_attachment(source.draft_id(), saved.revision_id(), wrong))
    {
        Err(EngineError::Conflict { .. }) => {}
        other => panic!("a non-member reference must be Conflict: {other:?}"),
    }
    block_on(engine.shutdown()).unwrap();
}

/// `discard_draft` is `Conflict` while an attempt is live (spec/05):
/// `held`, `queued`, `submitting` and unresolved `outcome_unknown`
/// count; a cancelled attempt is history.
#[test]
fn discard_is_refused_while_an_attempt_is_live() {
    let (_scratch, engine) = scratch_engine("engine-draft-live-attempt");
    seed(&engine);
    let created = create(&engine, DraftSource::New);
    let draft_id = created.draft_id().to_owned();
    let mut routed = content("routed");
    routed.identity_id = Some("ident-1".to_owned());
    let saved = save(&engine, &draft_id, None, routed);
    let revision_id = saved.revision_id().to_owned();

    // The route snapshot is the identity's account at save (spec/02).
    let revision = block_on(engine.draft(&draft_id)).unwrap().revision.unwrap();
    assert_eq!(revision.account_id.as_deref(), Some("acct-1"));
    assert_eq!(revision.identity_id.as_deref(), Some("ident-1"));

    // A live attempt reports on both queries and refuses the discard.
    plant_attempt(&engine, "attempt-1", &draft_id, &revision_id, "held");
    let held = LiveAttempt {
        attempt_id: "attempt-1".to_owned(),
        state: AttemptState::Held,
    };
    assert_eq!(
        block_on(engine.draft(&draft_id)).unwrap().attempt,
        Some(held.clone())
    );
    assert_eq!(
        block_on(engine.drafts()).unwrap()[0].attempt,
        Some(held.clone())
    );
    match block_on(engine.discard_draft(&engine.new_idempotency_key(), &draft_id)) {
        Err(EngineError::Conflict { detail }) => assert!(detail.contains("held"), "{detail}"),
        other => panic!("a live attempt must refuse the discard: {other:?}"),
    }

    // A live attempt never blocks a save (spec/02): the newer
    // revision is current while the older attempt stays live.
    let second = save(&engine, &draft_id, Some(&revision_id), routed_again());
    plant_attempt(
        &engine,
        "attempt-2",
        &draft_id,
        second.revision_id(),
        "submitting",
    );
    match block_on(engine.discard_draft(&engine.new_idempotency_key(), &draft_id)) {
        Err(EngineError::Conflict { detail }) => {
            assert!(detail.contains("submitting"), "{detail}")
        }
        other => panic!("a live attempt must refuse the discard: {other:?}"),
    }

    // Unresolved `outcome_unknown` is live as well (spec/05): the
    // attempt's `resolution` stays NULL, so the refusal names it.
    set_attempt_state(&engine, "attempt-2", "outcome_unknown");
    match block_on(engine.discard_draft(&engine.new_idempotency_key(), &draft_id)) {
        Err(EngineError::Conflict { detail }) => {
            assert!(detail.contains("outcome_unknown"), "{detail}")
        }
        other => panic!("a live attempt must refuse the discard: {other:?}"),
    }

    // Cancelling the newer attempt still leaves the older live one.
    set_attempt_state(&engine, "attempt-2", "cancelled");
    match block_on(engine.discard_draft(&engine.new_idempotency_key(), &draft_id)) {
        Err(EngineError::Conflict { detail }) => assert!(detail.contains("held"), "{detail}"),
        other => panic!("a live attempt must refuse the discard: {other:?}"),
    }

    // Cancel the last live attempt; the discard now lands.
    set_attempt_state(&engine, "attempt-1", "cancelled");
    block_on(engine.discard_draft(&engine.new_idempotency_key(), &draft_id)).unwrap();
    assert_eq!(
        block_on(engine.draft(&draft_id)).unwrap().state,
        DraftState::Discarded
    );
    assert!(block_on(engine.drafts()).unwrap().is_empty());

    // Terminal states refuse a fresh discard and a fresh save alike.
    match block_on(engine.discard_draft(&engine.new_idempotency_key(), &draft_id)) {
        Err(EngineError::Conflict { .. }) => {}
        other => panic!("a discarded draft must refuse: {other:?}"),
    }
    let key = engine.new_idempotency_key();
    match block_on(engine.save_draft(&key, &draft_id, Some(second.revision_id()), content("late")))
    {
        Err(EngineError::Conflict { .. }) => {}
        other => panic!("a discarded draft must refuse a save: {other:?}"),
    }
    block_on(engine.shutdown()).unwrap();
}

fn routed_again() -> DraftContent {
    let mut again = content("newer");
    again.identity_id = Some("ident-1".to_owned());
    again
}

/// A repeated key answers the stored receipt and runs nothing; a key
/// spent on one command can't run another (spec/07).
#[test]
fn repeated_keys_return_the_stored_receipts() {
    let (_scratch, engine) = scratch_engine("engine-draft-replay");
    let create_key = engine.new_idempotency_key();
    let first = block_on(engine.create_draft(&create_key, DraftSource::New)).unwrap();
    let replayed = block_on(engine.create_draft(&create_key, DraftSource::New)).unwrap();
    assert_eq!(replayed.draft_id(), first.draft_id());
    assert_eq!(replayed.receipt(), first.receipt());
    assert_eq!(block_on(engine.drafts()).unwrap().len(), 1);
    let draft_id = first.draft_id().to_owned();

    // A replayed save answers the stored revision and writes none.
    let save_key = engine.new_idempotency_key();
    let saved = block_on(engine.save_draft(&save_key, &draft_id, None, content("one"))).unwrap();
    let replayed =
        block_on(engine.save_draft(&save_key, &draft_id, None, content("different"))).unwrap();
    assert_eq!(replayed.revision_id(), saved.revision_id());
    assert_eq!(replayed.receipt(), saved.receipt());
    let draft = block_on(engine.draft(&draft_id)).unwrap().revision.unwrap();
    assert_eq!(draft.subject, "one", "the replay re-ran the save");
    assert_eq!(revision_ids(&engine, &draft_id).len(), 1);

    // A replayed discard answers even though the draft is already
    // `discarded`, a state a fresh key could not pass.
    let discard_key = engine.new_idempotency_key();
    let first = block_on(engine.discard_draft(&discard_key, &draft_id)).unwrap();
    let replayed = block_on(engine.discard_draft(&discard_key, &draft_id)).unwrap();
    assert_eq!(replayed, first);

    // A key spent on one command can't run another.
    let another = create(&engine, DraftSource::New);
    match block_on(engine.save_draft(&create_key, another.draft_id(), None, content("x"))) {
        Err(EngineError::Conflict { detail }) => {
            assert!(detail.contains("create_draft"), "{detail}")
        }
        other => panic!("a spent key must conflict: {other:?}"),
    }
    block_on(engine.shutdown()).unwrap();
}

/// Unknown and empty ids fail before or inside the write with the
/// right error and field.
#[test]
fn unknown_and_empty_ids_fail_precisely() {
    let (_scratch, engine) = scratch_engine("engine-draft-ids");
    let created = create(&engine, DraftSource::New);
    let draft_id = created.draft_id().to_owned();
    let key = engine.new_idempotency_key();

    match block_on(engine.draft("no-such-draft")) {
        Err(EngineError::NotFound { what }) => assert_eq!(what, "draft no-such-draft"),
        other => panic!("an unknown draft must be NotFound: {other:?}"),
    }
    match block_on(engine.save_draft(&key, "no-such-draft", None, content("x"))) {
        Err(EngineError::NotFound { what }) => assert_eq!(what, "draft no-such-draft"),
        other => panic!("a save on an unknown draft must be NotFound: {other:?}"),
    }
    match block_on(engine.discard_draft(&key, "no-such-draft")) {
        Err(EngineError::NotFound { what }) => assert_eq!(what, "draft no-such-draft"),
        other => panic!("a discard of an unknown draft must be NotFound: {other:?}"),
    }
    match block_on(engine.save_draft(&key, "", None, content("x"))) {
        Err(EngineError::InvalidInput { field, .. }) => assert_eq!(field, "draft_id"),
        other => panic!("an empty draft id must be InvalidInput: {other:?}"),
    }
    match block_on(engine.save_draft(&key, &draft_id, Some(""), content("x"))) {
        Err(EngineError::InvalidInput { field, .. }) => assert_eq!(field, "base_revision_id"),
        other => panic!("an empty base id must be InvalidInput: {other:?}"),
    }
    block_on(engine.shutdown()).unwrap();
}

/// `save_draft`'s fresh-command validation names the caller's field:
/// the store would otherwise report them under `data_root`.
#[test]
fn invalid_content_names_its_field() {
    let (_scratch, engine) = scratch_engine("engine-draft-validation");
    let created = create(&engine, DraftSource::New);
    let draft_id = created.draft_id().to_owned();
    let key = engine.new_idempotency_key();

    let mut bad = content("x");
    bad.to[0].address.clear();
    match block_on(engine.save_draft(&key, &draft_id, None, bad)) {
        Err(EngineError::InvalidInput { field, .. }) => assert_eq!(field, "to"),
        other => panic!("an empty recipient must be InvalidInput: {other:?}"),
    }
    let mut bad = content("x");
    bad.bcc.push(DraftRecipient {
        address: String::new(),
        name: None,
    });
    match block_on(engine.save_draft(&key, &draft_id, None, bad)) {
        Err(EngineError::InvalidInput { field, .. }) => assert_eq!(field, "bcc"),
        other => panic!("an empty recipient must be InvalidInput: {other:?}"),
    }
    let mut bad = content("x");
    bad.identity_id = Some(String::new());
    match block_on(engine.save_draft(&key, &draft_id, None, bad)) {
        Err(EngineError::InvalidInput { field, .. }) => assert_eq!(field, "identity_id"),
        other => panic!("an empty identity must be InvalidInput: {other:?}"),
    }

    // Attachment metadata comes from the caller; an empty filename or
    // media type is invalid before any domain mutation.
    let object = block_on(engine.publish_draft_attachment(Cursor::new(b"x".as_slice()))).unwrap();
    let mut bad = content("x");
    bad.attachments = vec![DraftAttachment::New {
        object: std::sync::Arc::new(object),
        filename: String::new(),
        media_type: "text/plain".to_owned(),
        content_id: None,
    }];
    match block_on(engine.save_draft(&key, &draft_id, None, bad)) {
        Err(EngineError::InvalidInput { field, .. }) => assert_eq!(field, "attachments"),
        other => panic!("an empty filename must be InvalidInput: {other:?}"),
    }
    assert!(
        block_on(engine.draft(&draft_id))
            .unwrap()
            .revision
            .is_none()
    );
    block_on(engine.shutdown()).unwrap();
}

/// A stored revision whose recipients aren't JSON reads `Corrupt`
/// through both queries — never coerced, never dropped (spec/02).
#[test]
fn malformed_stored_data_is_corrupt() {
    let (_scratch, engine) = scratch_engine("engine-draft-corrupt");
    block_on(engine.resources().write(WritePriority::User, |tx| {
        tx.execute_batch(
            "INSERT INTO drafts (draft_id, state, current_revision_id, created_at, updated_at)
             VALUES ('d-bad', 'editing', NULL, 0, 0);
             INSERT INTO draft_revisions (revision_id, draft_id, seq, compose_format,
                 subject, to_json, cc_json, bcc_json, body_source, attachments_json, created_at)
             VALUES ('r-bad', 'd-bad', 1, 'plain', 's', 'oops', '[]', '[]', 'b', '[]', 0);
             INSERT INTO command_receipts (idempotency_key, command, result_json, created_at)
                 VALUES ('receipt-not-json', 'discard_draft', 'oops', 0),
                     ('receipt-no-field', 'discard_draft', '{}', 0),
                     ('receipt-nonstring', 'discard_draft', '{\"draft_id\":42}', 0),
                     ('receipt-empty-id', 'discard_draft', '{\"draft_id\":\"\"}', 0);
             UPDATE drafts SET current_revision_id = 'r-bad' WHERE draft_id = 'd-bad';",
        )
        .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();

    match block_on(engine.draft("d-bad")) {
        Err(EngineError::Corrupt { detail }) => {
            assert!(detail.contains("recipients"), "{detail}")
        }
        other => panic!("malformed recipients must be Corrupt: {other:?}"),
    }
    match block_on(engine.drafts()) {
        Err(EngineError::Corrupt { detail }) => {
            assert!(detail.contains("recipients"), "{detail}")
        }
        other => panic!("malformed recipients must be Corrupt: {other:?}"),
    }

    // A replayed command validates its stored receipt the same way:
    // every malformed body is `Corrupt`, never answered as success.
    for key in [
        "receipt-not-json",
        "receipt-no-field",
        "receipt-nonstring",
        "receipt-empty-id",
    ] {
        // The empty id is invalid, but replay precedence returns the stored
        // receipt first, so its malformed result remains visible as Corrupt.
        match block_on(engine.discard_draft(key, "")) {
            Err(EngineError::Corrupt { .. }) => {}
            other => panic!("a malformed stored receipt must be Corrupt: {other:?}"),
        }
    }
    block_on(engine.shutdown()).unwrap();
}

/// Poll a future once with a waker that does nothing.
fn poll_once<F: std::future::Future>(future: std::pin::Pin<&mut F>) -> std::task::Poll<F::Output> {
    future.poll(&mut std::task::Context::from_waker(std::task::Waker::noop()))
}

/// A caller that drops an accepted command future cannot strand its
/// write: the counted worker commits it anyway (spec/07 "Engine
/// command boundary").
#[test]
fn a_dropped_callers_write_still_commits() {
    let (_scratch, engine) = scratch_engine("engine-draft-drop");
    let created = create(&engine, DraftSource::New);
    let draft_id = created.draft_id().to_owned();
    let before = engine.accepted_commands();

    {
        let save_key = engine.new_idempotency_key();
        let mut pending = std::pin::pin!(engine.save_draft(
            &save_key,
            &draft_id,
            None,
            content("dropped caller"),
        ));
        let _ = poll_once(pending.as_mut());
        assert_eq!(
            engine.accepted_commands(),
            before + 1,
            "the save was not accepted on its first poll"
        );
        // Dropped here, still counted: the worker finishes it.
    }

    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let draft = block_on(engine.draft(&draft_id)).unwrap();
        if let Some(revision) = draft.revision {
            assert_eq!(revision.subject, "dropped caller");
            break;
        }
        assert!(
            Instant::now() < deadline,
            "the dropped caller's save never committed"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
    block_on(engine.shutdown()).unwrap();
}

/// The env vars naming the crash-cut child's cut point and root.
const DRAFT_CUT_N: &str = "SB_DRAFT_CUT_N";
const DRAFT_CUT_ROOT: &str = "SB_DRAFT_CUT_ROOT";

/// The child's command keys, fixed so the parent can match receipts.
const CHILD_CREATE_KEY: &str = "cut-create";
const CHILD_SAVE_ONE_KEY: &str = "cut-save-one";
const CHILD_SAVE_TWO_KEY: &str = "cut-save-two";
const CHILD_ATTACHMENT: &[u8] = b"cut attachment";

/// The child's command sequence, shared with the parent's measuring
/// run so both perform identical operations: create, save, publish an
/// attachment, save again.
fn drive_cut_sequence(engine: &Engine) {
    let created = block_on(engine.create_draft(CHILD_CREATE_KEY, DraftSource::New)).unwrap();
    let first = block_on(engine.save_draft(
        CHILD_SAVE_ONE_KEY,
        created.draft_id(),
        None,
        content("first"),
    ))
    .unwrap();
    let object = block_on(engine.publish_draft_attachment(Cursor::new(CHILD_ATTACHMENT))).unwrap();
    let mut second = content("second");
    second.attachments = vec![DraftAttachment::New {
        object: std::sync::Arc::new(object),
        filename: "note.txt".to_owned(),
        media_type: "text/plain".to_owned(),
        content_id: None,
    }];
    block_on(engine.save_draft(
        CHILD_SAVE_TWO_KEY,
        created.draft_id(),
        Some(first.revision_id()),
        second,
    ))
    .unwrap();
}

/// Install `body` as the engine's draft-write hook: it runs once per
/// [`DraftWritePoint`].
fn draft_write_hook(engine: &Engine, body: impl Fn(DraftWritePoint) + Send + Sync + 'static) {
    let hook: DraftWriteHook = Arc::new(body);
    *engine.drafts_hook.lock().unwrap() = Some(hook);
}

/// Not a test: `crash_cuts_during_saves_keep_the_last_acknowledged`
/// runs it as a child. The hook makes every draft-write point one
/// counted filesystem operation — a draft write performs none of its
/// own, SQLite does its own I/O — so the sweep's cuts land inside the
/// save transactions too, killed at the `DRAFT_CUT_N`th operation.
#[test]
#[ignore = "run by the crash-cut suite as its child"]
fn draft_crash_child() {
    use sb_resources::Fs;
    let n: u64 = std::env::var(DRAFT_CUT_N).unwrap().parse().unwrap();
    let root = PathBuf::from(std::env::var(DRAFT_CUT_ROOT).unwrap());
    let cuts = Arc::new(CutFs::new(real_fs(), n));
    let engine = block_on(Engine::open_with_fs(&root, cuts.clone())).unwrap();
    draft_write_hook(&engine, move |_| {
        cuts.metadata(&root).unwrap();
    });
    drive_cut_sequence(&engine);
    block_on(engine.shutdown()).unwrap();
}

/// Every [`DraftWritePoint`]'s filesystem-operation index on an uncut
/// run of the child's sequence, plus the run's total operation count:
/// the deterministic cut points the sweep must land (spec/11), and
/// the count that ties the child's operations to this run.
fn measure_draft_write_points(root: &Path) -> (Vec<(DraftWritePoint, u64)>, u64) {
    use sb_resources::Fs;
    let cuts = Arc::new(CutFs::new(real_fs(), u64::MAX));
    let store = root.join("store");
    let engine = block_on(Engine::open_with_fs(&store, cuts.clone())).unwrap();
    let points = Arc::new(Mutex::new(Vec::new()));
    let recording = Arc::clone(&points);
    let observed = Arc::clone(&cuts);
    draft_write_hook(&engine, move |point| {
        observed.metadata(&store).unwrap();
        recording
            .lock()
            .unwrap()
            .push((point, observed.operations()));
    });
    drive_cut_sequence(&engine);
    block_on(engine.shutdown()).unwrap();
    (points.lock().unwrap().clone(), cuts.operations())
}

/// Every draft-write point of one command's write, in firing order
/// (spec/11 "before, inside and after each write transaction").
const WRITE_POINTS: [DraftWritePoint; 5] = [
    DraftWritePoint::BeforeWrite,
    DraftWritePoint::InsideBeforeEffect,
    DraftWritePoint::InsideBeforeReceipt,
    DraftWritePoint::InsideBeforeCommit,
    DraftWritePoint::AfterWrite,
];

/// Crash cuts during the saves: every killed run leaves a consistent
/// prefix — the last acknowledged revision is always current, its
/// attachment published first (spec/11, the M1.9 acceptance). The
/// sweep is measured, not assumed: an uncut run records where each
/// write's points fall, and the assertions prove cuts landed before,
/// inside and after each save's transaction.
#[test]
fn crash_cuts_during_saves_keep_the_last_acknowledged() {
    let scratch = ScratchDir::new("engine-draft-crash-cuts");
    let (points, operations) = measure_draft_write_points(&scratch.path().join("measure"));
    let mut saw_second_save = false;
    let killed = sb_test_support::run_crash_cuts(
        DRAFT_CUT_N,
        DRAFT_CUT_ROOT,
        "drafts::tests::draft_crash_child",
        &mut |n| scratch.path().join(format!("cut-{n}")).join("store"),
        &mut |root| saw_second_save |= assert_consistent_after_cut(root),
    );
    assert_eq!(killed, operations, "the child's operations drifted");
    let fired: Vec<DraftWritePoint> = points.iter().map(|(point, _)| *point).collect();
    assert_eq!(
        fired,
        WRITE_POINTS.repeat(3),
        "create and the two saves each fired every write point, in order"
    );
    assert!(
        saw_second_save,
        "no killed run left the second save's receipt committed"
    );
}

/// After a killed run the store holds a consistent prefix of the
/// child's three commands — the stored receipts name the committed
/// saves and the last one's revision is current. Returns whether the
/// second save committed, so the suite knows its recovery assertions
/// ran on at least one cut.
fn assert_consistent_after_cut(root: &Path) -> bool {
    const ORDER: [&str; 3] = [CHILD_CREATE_KEY, CHILD_SAVE_ONE_KEY, CHILD_SAVE_TWO_KEY];
    let engine = block_on(Engine::open(root)).expect("the cut store reopens");
    let stored = stored_receipts(&engine);
    let committed = ORDER
        .iter()
        .take_while(|key| stored.contains_key(**key))
        .count();
    assert_eq!(
        stored.len(),
        committed,
        "a receipt outran its command's prefix in {}: {stored:?}",
        root.display()
    );

    // The reopened database is intact (spec/11's crash-cut invariant):
    // no failing integrity rows, no foreign-key violations.
    let bad_rows: i64 = engine
        .resources()
        .read(|tx| {
            tx.query_row(
                "SELECT (SELECT count(*) FROM pragma_integrity_check
                         WHERE integrity_check <> 'ok')
                      + (SELECT count(*) FROM pragma_foreign_key_check)",
                [],
                |row| row.get(0),
            )
            .map_err(|e| StoreError::internal(e.to_string()))
        })
        .unwrap();
    assert_eq!(bad_rows, 0, "a pragma check failed in {}", root.display());

    let listed = block_on(engine.drafts()).unwrap();
    if committed == 0 {
        assert!(listed.is_empty(), "an uncreated draft is listed");
        block_on(engine.shutdown()).unwrap();
        return false;
    }
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].state, DraftState::Editing);
    let draft = block_on(engine.draft(&listed[0].draft_id)).unwrap();
    assert_eq!(draft.state, DraftState::Editing);

    // One revision per acknowledged save, none otherwise.
    assert_eq!(
        revision_ids(&engine, &listed[0].draft_id).len(),
        committed - 1,
        "a revision survived without its receipt (or vice versa)"
    );
    if committed == 1 {
        assert!(draft.revision.is_none());
    } else {
        // The last acknowledged save is current: its receipt names the
        // revision, and the revision names its base.
        let revision = draft.revision.as_ref().expect("a save's revision");
        let last = receipt_revision_id(&stored[ORDER[committed - 1]]);
        assert_eq!(revision.revision_id, last);
        assert_eq!(revision.seq as usize, committed - 1);
        if committed == 3 {
            assert_eq!(
                revision.base_revision_id.as_deref(),
                Some(receipt_revision_id(&stored[CHILD_SAVE_ONE_KEY]).as_str())
            );
            // The referenced object was published before its revision.
            let attachment = &revision.attachments[0];
            let sha = &attachment.object_sha256;
            let path = root
                .join("objects/sha256")
                .join(&sha[..2])
                .join(&sha[2..4])
                .join(sha);
            assert!(path.is_file(), "a referenced object was never published");
        }
    }
    block_on(engine.shutdown()).unwrap();
    committed == ORDER.len()
}

fn draft_counts(engine: &Engine) -> (i64, i64, i64, i64) {
    engine
        .resources()
        .read(|tx| {
            tx.query_row(
                "SELECT (SELECT count(*) FROM drafts), (SELECT count(*) FROM draft_revisions), \
             (SELECT count(*) FROM object_pins WHERE pin_kind = 'reservation'), \
             (SELECT count(*) FROM command_receipts)",
                [],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .map_err(|e| StoreError::internal(e.to_string()))
        })
        .unwrap()
}

#[test]
fn draft_receipts_precede_replacement_validation() {
    let (_scratch, engine) = scratch_engine("draft-receipt-precedence");
    let draft_id = create(&engine, DraftSource::New).draft_id().to_owned();
    let key = engine.new_idempotency_key();
    let saved = block_on(engine.save_draft(&key, &draft_id, None, content("original"))).unwrap();
    for field in [
        "draft_id",
        "base_revision_id",
        "identity_id",
        "to",
        "cc",
        "bcc",
        "filename",
        "media_type",
    ] {
        let mut replacement = content("replacement");
        let mut id = draft_id.as_str();
        let mut base = None;
        match field {
            "draft_id" => id = "",
            "base_revision_id" => base = Some(""),
            "identity_id" => replacement.identity_id = Some(String::new()),
            "to" | "cc" | "bcc" => {
                let recipient = DraftRecipient {
                    address: String::new(),
                    name: None,
                };
                match field {
                    "to" => replacement.to = vec![recipient],
                    "cc" => replacement.cc.push(recipient),
                    _ => replacement.bcc.push(recipient),
                }
            }
            _ => {
                let object =
                    block_on(engine.publish_draft_attachment(Cursor::new(b"replay".as_slice())))
                        .unwrap();
                replacement.attachments.push(DraftAttachment::New {
                    object: Arc::new(object),
                    filename: if field == "filename" { "" } else { "a" }.into(),
                    media_type: if field == "media_type" {
                        ""
                    } else {
                        "text/plain"
                    }
                    .into(),
                    content_id: None,
                });
            }
        }
        let before = draft_counts(&engine);
        let replay = block_on(engine.save_draft(&key, id, base, replacement)).unwrap();
        assert_eq!(replay.receipt(), saved.receipt(), "{field}");
        assert_eq!(replay.revision_id(), saved.revision_id(), "{field}");
        assert_eq!(draft_counts(&engine), before, "{field}");
    }
    assert!(matches!(
        block_on(engine.discard_draft(&key, "")),
        Err(EngineError::Conflict { .. })
    ));
    let discard_key = engine.new_idempotency_key();
    let discarded = block_on(engine.discard_draft(&discard_key, &draft_id)).unwrap();
    let before = draft_counts(&engine);
    assert_eq!(
        block_on(engine.discard_draft(&discard_key, "")).unwrap(),
        discarded
    );
    assert!(matches!(
        block_on(engine.save_draft(&discard_key, "", Some(""), content("bad"))),
        Err(EngineError::Conflict { .. })
    ));
    assert_eq!(draft_counts(&engine), before);
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn fresh_draft_validation_preserves_fields_and_retry() {
    let (_scratch, engine) = scratch_engine("draft-fresh-validation");
    let id = create(&engine, DraftSource::New).draft_id().to_owned();
    let key = engine.new_idempotency_key();
    for field in [
        "draft_id",
        "base_revision_id",
        "identity_id",
        "to",
        "cc",
        "bcc",
        "filename",
        "media_type",
    ] {
        let mut bad = content("bad");
        let mut draft_id = id.as_str();
        let mut base = None;
        match field {
            "draft_id" => draft_id = "",
            "base_revision_id" => base = Some(""),
            "identity_id" => bad.identity_id = Some(String::new()),
            "to" | "cc" | "bcc" => {
                let recipient = DraftRecipient {
                    address: String::new(),
                    name: None,
                };
                match field {
                    "to" => bad.to = vec![recipient],
                    "cc" => bad.cc.push(recipient),
                    _ => bad.bcc.push(recipient),
                }
            }
            _ => {
                let object =
                    block_on(engine.publish_draft_attachment(Cursor::new(b"fresh".as_slice())))
                        .unwrap();
                bad.attachments.push(DraftAttachment::New {
                    object: Arc::new(object),
                    filename: if field == "filename" { "" } else { "a" }.into(),
                    media_type: if field == "media_type" {
                        ""
                    } else {
                        "text/plain"
                    }
                    .into(),
                    content_id: None,
                });
            }
        }
        let before = draft_counts(&engine);
        match block_on(engine.save_draft(&key, draft_id, base, bad)) {
            Err(EngineError::InvalidInput { field: actual, .. }) => assert_eq!(
                actual,
                if field == "filename" || field == "media_type" {
                    "attachments"
                } else {
                    field
                }
            ),
            other => panic!("{field}: {other:?}"),
        }
        assert_eq!(draft_counts(&engine), before, "{field}");
    }
    block_on(engine.save_draft(&key, &id, None, content("corrected"))).unwrap();
    let discard_key = engine.new_idempotency_key();
    let before = draft_counts(&engine);
    assert!(
        matches!(block_on(engine.discard_draft(&discard_key, "")), Err(EngineError::InvalidInput { field, .. }) if field == "draft_id")
    );
    assert_eq!(draft_counts(&engine), before);
    block_on(engine.discard_draft(&discard_key, &id)).unwrap();
    block_on(engine.shutdown()).unwrap();
}

/// The source message's stored headers, plus an acquired plain body
/// when `body` is `Some`, so a reply or forward draft has something to
/// quote (spec/05).
fn seed_source(engine: &Engine, body: Option<&[u8]>) {
    let acquisition = body.map(|body| {
        let object = engine.resources().publish_object(body.to_vec()).unwrap();
        (object.id().sha256_hex(), object.id().byte_length())
    });
    let mut batch = String::from(
        "INSERT INTO message_headers (message_id, raw_fields, header_message_id, subject, from_json, reply_to_json, to_json, cc_json, delivered_to_json, date_header, in_reply_to, references_json, fetched_at) VALUES (9, x'', '<9@example.test>', 'hello', \
            '[{\"address\":\"sender@example.test\",\"name\":\"Sender\"}]', NULL, \
            '[{\"address\":\"other@example.test\",\"name\":null},{\"address\":\"me@example.test\",\"name\":null}]', \
            '[{\"address\":\"third@example.test\",\"name\":\"Third\"},{\"address\":\"other@example.test\",\"name\":null}]', NULL, 1700000000000, NULL, NULL, 0);",
    );
    if let Some((hash, size)) = acquisition {
        batch.push_str(&format!(
            "INSERT INTO acquisitions (acquisition_id, content_sha256, byte_length, object_state, first_acquired_at) VALUES (1, '{hash}', {size}, 'published', 0); \
             UPDATE logical_messages SET acquisition_id = 1 WHERE message_id = 9;"
        ));
    }
    block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute_batch(&batch)
            .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();
}

/// An imported source (spec/09): its header values exist only in its
/// acquisition's `d_message_summary`, because nothing but sync writes
/// `message_headers` (spec/02 "Headers before bodies"). The summary
/// carries the same values `seed_source` stores as headers.
fn seed_imported_source(engine: &Engine, body: &[u8]) {
    let object = engine.resources().publish_object(body.to_vec()).unwrap();
    let (hash, size) = (object.id().sha256_hex(), object.id().byte_length());
    let batch = format!(
        "INSERT INTO acquisitions (acquisition_id, content_sha256, byte_length, object_state, first_acquired_at) VALUES (1, '{hash}', {size}, 'published', 0); \
         UPDATE logical_messages SET acquisition_id = 1 WHERE message_id = 9;"
    );
    block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute_batch(&batch)
            .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();
    insert_summary(
        engine,
        "hello",
        "[{\"address\":\"other@example.test\",\"name\":null},{\"address\":\"me@example.test\",\"name\":null}]",
    );
}

/// Acquisition 1's summary: `subject`, a From of Sender, `to_json`, a
/// Cc of Third and other, and the Date `seed_source` stores. Version 2
/// is the current summary parser's; a reply reads any version.
fn insert_summary(engine: &Engine, subject: &str, to_json: &str) {
    let sql = format!(
        "INSERT INTO d_message_summary (acquisition_id, parser_version, parse_state,
             header_message_id, subject, from_addr, from_name, reply_to_json, to_json, cc_json,
             date_header, delivered_to_json, has_attachments, snippet)
         VALUES (1, 2, 'ok', '<9@example.test>', '{subject}', 'sender@example.test', 'Sender', NULL,
             '{to_json}',
             '[{{\"address\":\"third@example.test\",\"name\":\"Third\"}},{{\"address\":\"other@example.test\",\"name\":null}}]',
             1700000000000, NULL, 0, 'original line one')"
    );
    block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute_batch(&sql)
            .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();
}

const IMPORTED_BODY: &[u8] = b"From: Sender <sender@example.test>\nSubject: hello\nContent-Type: text/plain; charset=utf-8\n\noriginal line one\n";

/// A reply to an imported message takes its subject, Date and From
/// from the summary when the message has no `message_headers` row, as
/// list rows do (spec/02 "field by field"), instead of opening with no
/// recipient, a bare `Re:` and `On ,  wrote:`.
#[test]
fn a_reply_to_an_imported_message_reads_its_summary() {
    let (_scratch, engine) = scratch_engine("engine-draft-reply-imported");
    seed(&engine);
    seed_imported_source(&engine, IMPORTED_BODY);
    let created = create(&engine, DraftSource::Reply { occurrence_id: 11 });
    let revision = block_on(engine.draft(created.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(revision.subject, "Re: hello");
    assert_eq!(
        revision.to,
        vec![DraftRecipient {
            address: "sender@example.test".to_owned(),
            name: Some("Sender".to_owned()),
        }]
    );
    assert!(revision.cc.is_empty());
    assert_eq!(
        revision.body_source,
        "\n\nOn Tue, 14 Nov 2023 22:13:20 +0000, Sender <sender@example.test> wrote:\n\
         > original line one"
    );
    block_on(engine.shutdown()).unwrap();
}

/// Reply All and Forward read the imported message's To and Cc from
/// the summary too.
#[test]
fn reply_all_and_forward_to_an_imported_message_read_its_summary() {
    let (_scratch, engine) = scratch_engine("engine-draft-reply-all-imported");
    seed(&engine);
    seed_imported_source(&engine, IMPORTED_BODY);
    let all = create(&engine, DraftSource::ReplyAll { occurrence_id: 11 });
    let revision = block_on(engine.draft(all.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(revision.subject, "Re: hello");
    assert_eq!(
        revision.to,
        vec![
            DraftRecipient {
                address: "sender@example.test".to_owned(),
                name: Some("Sender".to_owned()),
            },
            DraftRecipient {
                address: "other@example.test".to_owned(),
                name: None,
            },
        ]
    );
    assert_eq!(
        revision.cc,
        vec![DraftRecipient {
            address: "third@example.test".to_owned(),
            name: Some("Third".to_owned()),
        }]
    );
    let forward = create(&engine, DraftSource::Forward { occurrence_id: 11 });
    let revision = block_on(engine.draft(forward.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(revision.subject, "Fwd: hello");
    assert_eq!(
        revision.body_source,
        "\n\n---------- Forwarded message ----------\n\
         From: Sender <sender@example.test>\n\
         Date: Tue, 14 Nov 2023 22:13:20 +0000\n\
         Subject: hello\n\
         To: other@example.test, me@example.test\n\
         Cc: Third <third@example.test>, other@example.test\n\
         \n\
         original line one"
    );
    block_on(engine.shutdown()).unwrap();
}

/// The reply identity is the one the imported message was addressed
/// to, found in the summary's To, not the account's default (spec/05
/// "Default identity for a new draft", 3).
#[test]
fn a_reply_to_an_imported_message_answers_from_the_identity_it_reached() {
    let (_scratch, engine) = scratch_engine("engine-draft-reply-imported-identity");
    seed(&engine);
    block_on(engine.resources().write(WritePriority::User, |tx| {
        tx.execute_batch(
            "INSERT INTO identities (identity_id, account_id, email, display_name, is_default, sendable)
             VALUES ('ident-2', 'acct-1', 'alias@example.test', 'Alias', 0, 'validated');",
        )
        .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();
    let object = engine
        .resources()
        .publish_object(IMPORTED_BODY.to_vec())
        .unwrap();
    let (hash, size) = (object.id().sha256_hex(), object.id().byte_length());
    let batch = format!(
        "INSERT INTO acquisitions (acquisition_id, content_sha256, byte_length, object_state, first_acquired_at) VALUES (1, '{hash}', {size}, 'published', 0); \
         UPDATE logical_messages SET acquisition_id = 1 WHERE message_id = 9;"
    );
    block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute_batch(&batch)
            .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();
    insert_summary(
        &engine,
        "hello",
        "[{\"address\":\"alias@example.test\",\"name\":null}]",
    );
    let created = create(&engine, DraftSource::ReplyAll { occurrence_id: 11 });
    let revision = block_on(engine.draft(created.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(revision.identity_id.as_deref(), Some("ident-2"));
    // The chosen identity's own address is left out of Reply All.
    assert_eq!(
        revision.to,
        vec![DraftRecipient {
            address: "sender@example.test".to_owned(),
            name: Some("Sender".to_owned()),
        }]
    );
    block_on(engine.shutdown()).unwrap();
}

/// Where both exist, the synced `message_headers` values win over the
/// summary's, field by field, as in list rows (spec/02).
#[test]
fn stored_headers_win_over_the_summary_in_a_reply() {
    let (_scratch, engine) = scratch_engine("engine-draft-reply-headers-win");
    seed(&engine);
    seed_source(&engine, Some(IMPORTED_BODY));
    insert_summary(
        &engine,
        "summary subject",
        "[{\"address\":\"summary@example.test\",\"name\":null}]",
    );
    let created = create(&engine, DraftSource::ReplyAll { occurrence_id: 11 });
    let revision = block_on(engine.draft(created.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(revision.subject, "Re: hello");
    assert!(
        revision
            .to
            .iter()
            .all(|recipient| recipient.address != "summary@example.test"),
        "{:?}",
        revision.to
    );
    block_on(engine.shutdown()).unwrap();
}

/// A reply draft opens on its first revision: the resolved identity,
/// the From recipient, the prefixed subject and the quoted body
/// (spec/05 "Reply and forward drafts").
#[test]
fn a_reply_draft_writes_its_first_revision_and_quotes_the_body() {
    let (_scratch, engine) = scratch_engine("engine-draft-reply");
    seed(&engine);
    seed_source(
        &engine,
        Some(
            b"From: sender@example.test\nSubject: hello\nContent-Type: text/plain; charset=utf-8\n\noriginal line one\n\noriginal line two\n",
        ),
    );
    let created = create(&engine, DraftSource::Reply { occurrence_id: 11 });
    let draft = block_on(engine.draft(created.draft_id())).unwrap();
    let revision = draft
        .revision
        .as_ref()
        .expect("a reply draft opens on its first revision");
    assert_eq!(revision.seq, 1);
    assert_eq!(revision.base_revision_id, None);
    assert_eq!(revision.account_id.as_deref(), Some("acct-1"));
    assert_eq!(revision.identity_id.as_deref(), Some("ident-1"));
    assert_eq!(revision.format, ComposeFormat::Plain);
    assert!(revision.plain_flowed);
    assert_eq!(revision.subject, "Re: hello");
    assert_eq!(
        revision.to,
        vec![DraftRecipient {
            address: "sender@example.test".to_owned(),
            name: Some("Sender".to_owned()),
        }]
    );
    assert!(revision.cc.is_empty());
    assert_eq!(
        revision.body_source,
        "\n\nOn Tue, 14 Nov 2023 22:13:20 +0000, Sender <sender@example.test> wrote:\n\
         > original line one\n>\n> original line two"
    );
    block_on(engine.shutdown()).unwrap();
}

/// The identity's signature stands above the quote, below the empty line
/// the reply is written on (spec/05).
#[test]
fn replies_and_forwards_are_signed_above_the_quote() {
    let (_scratch, engine) = scratch_engine("engine-draft-signed");
    seed(&engine);
    seed_source(
        &engine,
        Some(b"From: sender@example.test\nSubject: hello\nContent-Type: text/plain\n\noriginal\n"),
    );
    let sign = |signature: &'static str| {
        block_on(engine.resources().write(WritePriority::User, move |tx| {
            tx.execute(
                "UPDATE identities SET signature_source = ?1 WHERE identity_id = 'ident-1'",
                [signature],
            )
            .unwrap();
            Ok(())
        }))
        .unwrap();
    };
    let body = |source| {
        let created = create(&engine, source);
        block_on(engine.draft(created.draft_id()))
            .unwrap()
            .revision
            .unwrap()
            .body_source
    };

    sign("Mira\nParcel Desk");
    assert_eq!(
        body(DraftSource::Reply { occurrence_id: 11 }),
        "\n\nMira\nParcel Desk\n\nOn Tue, 14 Nov 2023 22:13:20 +0000, \
         Sender <sender@example.test> wrote:\n> original"
    );
    assert!(
        body(DraftSource::Forward { occurrence_id: 11 })
            .starts_with("\n\nMira\nParcel Desk\n\n---------- Forwarded message ----------\n")
    );
    sign("");
    assert!(body(DraftSource::Reply { occurrence_id: 11 }).starts_with("\n\nOn Tue, 14 Nov"));
    block_on(engine.shutdown()).unwrap();
}

/// Reply All puts the reply list and the original's To in To, the
/// original's Cc in Cc, minus the identity's address and repeats
/// (spec/05).
#[test]
fn reply_all_splits_to_and_cc_excludes_the_identity_and_deduplicates() {
    let (_scratch, engine) = scratch_engine("engine-draft-reply-all");
    seed(&engine);
    seed_source(&engine, None);
    let created = create(&engine, DraftSource::ReplyAll { occurrence_id: 11 });
    let revision = block_on(engine.draft(created.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(revision.subject, "Re: hello");
    assert_eq!(
        revision.to,
        vec![
            DraftRecipient {
                address: "sender@example.test".to_owned(),
                name: Some("Sender".to_owned()),
            },
            DraftRecipient {
                address: "other@example.test".to_owned(),
                name: None,
            },
        ]
    );
    assert_eq!(
        revision.cc,
        vec![DraftRecipient {
            address: "third@example.test".to_owned(),
            name: Some("Third".to_owned()),
        }]
    );
    block_on(engine.shutdown()).unwrap();
}

/// A forward has no recipients and quotes the original under the
/// forwarded-message block (spec/05).
#[test]
fn a_forward_draft_has_no_recipients_and_writes_the_forward_block() {
    let (_scratch, engine) = scratch_engine("engine-draft-forward");
    seed(&engine);
    seed_source(
        &engine,
        Some(
            b"From: sender@example.test\nSubject: hello\nContent-Type: text/plain; charset=utf-8\n\nforwarded text\n",
        ),
    );
    let created = create(&engine, DraftSource::Forward { occurrence_id: 11 });
    let revision = block_on(engine.draft(created.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(revision.identity_id.as_deref(), Some("ident-1"));
    assert!(revision.to.is_empty());
    assert!(revision.cc.is_empty());
    assert_eq!(revision.subject, "Fwd: hello");
    assert_eq!(
        revision.body_source,
        "\n\n---------- Forwarded message ----------\n\
         From: Sender <sender@example.test>\n\
         Date: Tue, 14 Nov 2023 22:13:20 +0000\n\
         Subject: hello\n\
         To: other@example.test, me@example.test\n\
         Cc: Third <third@example.test>, other@example.test\n\
         \n\
         forwarded text"
    );
    block_on(engine.shutdown()).unwrap();
}

/// A forward takes the original's attachments along; one it can't decode
/// is named in the body (spec/05).
#[test]
fn a_forward_draft_carries_the_original_s_attachments() {
    let (_scratch, engine) = scratch_engine("engine-draft-forward-attachments");
    seed(&engine);
    seed_source(
        &engine,
        Some(
            b"From: sender@example.test\nSubject: hello\nMIME-Version: 1.0\n\
              Content-Type: multipart/mixed; boundary=b\n\n\
              --b\nContent-Type: text/plain; charset=utf-8\n\nsee attached\n\
              --b\nContent-Type: application/pdf\nContent-Transfer-Encoding: base64\n\
              Content-Disposition: attachment; filename=\"report.pdf\"\n\nJVBERi0=\n\
              --b\nContent-Type: image/png\nContent-Transfer-Encoding: base64\n\
              Content-Disposition: attachment; filename=\"broken.png\"\n\n@@@@\n\
              --b--\n",
        ),
    );

    let created = create(&engine, DraftSource::Forward { occurrence_id: 11 });
    let revision = block_on(engine.draft(created.draft_id()))
        .unwrap()
        .revision
        .unwrap();

    let attached: Vec<(&str, &str, u64)> = revision
        .attachments
        .iter()
        .map(|a| (a.filename.as_str(), a.media_type.as_str(), a.size))
        .collect();
    assert_eq!(attached, [("report.pdf", "application/pdf", 5)]);
    assert!(
        revision
            .body_source
            .ends_with("see attached\n\n[Attachment not included, it is damaged: broken.png]"),
        "{}",
        revision.body_source
    );
    block_on(engine.shutdown()).unwrap();
}

/// A forward of a message that isn't downloaded would send an empty
/// block, so it is refused and leaves no draft (spec/05).
#[test]
fn a_forward_without_an_acquired_body_is_refused() {
    let (_scratch, engine) = scratch_engine("engine-draft-forward-no-body");
    seed(&engine);
    seed_source(&engine, None);

    let refused = block_on(engine.create_draft(
        &engine.new_idempotency_key(),
        DraftSource::Forward { occurrence_id: 11 },
    ));

    assert!(
        matches!(&refused, Err(EngineError::Unavailable { reason })
            if reason.contains("isn't downloaded yet")),
        "{refused:?}"
    );
    assert!(block_on(engine.drafts()).unwrap().is_empty());
    block_on(engine.shutdown()).unwrap();
}

/// Without an acquired body the attribution stands alone; no
/// acquisition is requested (spec/05).
#[test]
fn a_reply_draft_without_an_acquired_body_gets_the_attribution_alone() {
    let (_scratch, engine) = scratch_engine("engine-draft-reply-no-body");
    seed(&engine);
    seed_source(&engine, None);
    let created = create(&engine, DraftSource::Reply { occurrence_id: 11 });
    let revision = block_on(engine.draft(created.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(
        revision.body_source,
        "\n\nOn Tue, 14 Nov 2023 22:13:20 +0000, Sender <sender@example.test> wrote:"
    );
    block_on(engine.shutdown()).unwrap();
}

/// No valid identity leaves the first revision unrouted (spec/05).
#[test]
fn an_unresolved_identity_leaves_the_reply_revision_unrouted() {
    let (_scratch, engine) = scratch_engine("engine-draft-reply-unrouted");
    seed(&engine);
    seed_source(&engine, None);
    block_on(engine.resources().write(WritePriority::User, |tx| {
        tx.execute_batch(
            "UPDATE identities SET sendable = 'unavailable', is_default = 0
             WHERE identity_id = 'ident-1'",
        )
        .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    }))
    .unwrap();
    let created = create(&engine, DraftSource::Reply { occurrence_id: 11 });
    let revision = block_on(engine.draft(created.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(revision.identity_id, None);
    assert_eq!(revision.account_id, None);
    block_on(engine.shutdown()).unwrap();
}

/// A replayed create answers the stored draft and writes no second
/// revision (spec/07).
#[test]
fn replaying_a_reply_create_writes_one_revision() {
    let (_scratch, engine) = scratch_engine("engine-draft-reply-replay");
    seed(&engine);
    seed_source(&engine, None);
    let key = engine.new_idempotency_key();
    let first =
        block_on(engine.create_draft(&key, DraftSource::Reply { occurrence_id: 11 })).unwrap();
    let replayed =
        block_on(engine.create_draft(&key, DraftSource::Reply { occurrence_id: 11 })).unwrap();
    assert_eq!(replayed.draft_id(), first.draft_id());
    assert_eq!(replayed.receipt(), first.receipt());
    assert_eq!(revision_ids(&engine, first.draft_id()).len(), 1);
    assert_eq!(block_on(engine.drafts()).unwrap().len(), 1);
    block_on(engine.shutdown()).unwrap();
}

/// A new draft still has no revision (spec/05: only a reply or forward
/// writes its first one).
#[test]
fn a_new_draft_still_has_no_revision() {
    let (_scratch, engine) = scratch_engine("engine-draft-new-no-revision");
    let created = create(&engine, DraftSource::New);
    let draft = block_on(engine.draft(created.draft_id())).unwrap();
    assert!(draft.revision.is_none());
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn reply_and_forward_subjects_follow_the_prefix_rule() {
    for (subject, expected) in [
        (Some("hello"), "Re: hello"),
        (Some("  hello  "), "Re: hello"),
        (Some("RE: hello"), "RE: hello"),
        (Some("re: hello"), "re: hello"),
        (Some(""), "Re:"),
        (Some("   "), "Re:"),
        (None, "Re:"),
    ] {
        assert_eq!(reply_subject(subject), expected);
    }
    for (subject, expected) in [
        (Some("hello"), "Fwd: hello"),
        (Some("FWD: hello"), "FWD: hello"),
        (Some(""), "Fwd:"),
        (Some("   "), "Fwd:"),
        (None, "Fwd:"),
    ] {
        assert_eq!(forward_subject(subject), expected);
    }
}

fn address(address: &str, name: Option<&str>) -> ReaderAddress {
    ReaderAddress {
        address: Some(address.to_owned()),
        name: name.map(str::to_owned),
    }
}

fn source() -> ReplySource {
    ReplySource {
        message_id: 9,
        subject: Some("hello".to_owned()),
        date_text: Some("Tue, 14 Nov 2023 22:13:20 +0000".to_owned()),
        from: vec![address("sender@example.test", Some("Sender"))],
        to: vec![
            address("other@example.test", None),
            address("me@example.test", None),
        ],
        cc: vec![
            address("third@example.test", Some("Third")),
            address("other@example.test", None),
        ],
    }
}

#[test]
fn a_reply_body_quotes_every_line_and_trims_the_rendition() {
    assert_eq!(
        reply_body(&source(), Some("one\n\ntwo\n\n")),
        "\n\nOn Tue, 14 Nov 2023 22:13:20 +0000, Sender <sender@example.test> wrote:\n\
         > one\n>\n> two"
    );
    // A CRLF or a lone CR ends a line like LF does.
    assert_eq!(
        reply_body(&source(), Some("one\r\ntwo\rthree\r")),
        "\n\nOn Tue, 14 Nov 2023 22:13:20 +0000, Sender <sender@example.test> wrote:\n\
         > one\n> two\n> three"
    );
    assert_eq!(
        reply_body(&source(), Some("\n\n")),
        "\n\nOn Tue, 14 Nov 2023 22:13:20 +0000, Sender <sender@example.test> wrote:"
    );
    assert_eq!(
        reply_body(&source(), None),
        "\n\nOn Tue, 14 Nov 2023 22:13:20 +0000, Sender <sender@example.test> wrote:"
    );
}

#[test]
fn a_forward_body_omits_empty_header_lines_and_leaves_text_unquoted() {
    assert_eq!(
        forward_body(&source(), Some("text\n"), &[]),
        "\n\n---------- Forwarded message ----------\n\
         From: Sender <sender@example.test>\n\
         Date: Tue, 14 Nov 2023 22:13:20 +0000\n\
         Subject: hello\n\
         To: other@example.test, me@example.test\n\
         Cc: Third <third@example.test>, other@example.test\n\
         \n\
         text"
    );
    let mut bare = source();
    bare.from = Vec::new();
    bare.date_text = None;
    bare.subject = None;
    bare.to = Vec::new();
    bare.cc = Vec::new();
    assert_eq!(
        forward_body(&bare, None, &[]),
        "\n\n---------- Forwarded message ----------"
    );
}

/// The M4.4e2 inline Content-ID: a valid one saves and `draft()`
/// returns it (spec/05).
#[test]
fn an_inline_content_id_saves_and_reads_back() {
    let (_scratch, engine) = scratch_engine("engine-draft-content-id");
    let draft = create(&engine, DraftSource::New);
    let object = block_on(engine.publish_draft_attachment(Cursor::new(b"image"))).unwrap();
    let content_id = "0f8fad5b-d9cb-469f-a165-70867728950e@sweetbriar.invalid";
    let mut with_image = content("inline");
    with_image.format = ComposeFormat::Markdown;
    with_image.attachments = vec![DraftAttachment::New {
        object: std::sync::Arc::new(object),
        filename: "chart.png".to_owned(),
        media_type: "image/png".to_owned(),
        content_id: Some(content_id.to_owned()),
    }];
    // Media types compare without regard to case.
    with_image.attachments.push(DraftAttachment::New {
        object: std::sync::Arc::new(
            block_on(engine.publish_draft_attachment(Cursor::new(b"photo"))).unwrap(),
        ),
        filename: "photo.jpg".to_owned(),
        media_type: "Image/JPEG".to_owned(),
        content_id: Some("photo@sweetbriar.invalid".to_owned()),
    });
    save(&engine, draft.draft_id(), None, with_image);

    let revision = block_on(engine.draft(draft.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(
        revision.attachments[0].content_id.as_deref(),
        Some(content_id)
    );
    block_on(engine.shutdown()).unwrap();
}

/// Each refused Content-ID shape is `InvalidInput` naming the
/// attachment, and leaves the draft without a revision (spec/05).
#[test]
fn an_invalid_content_id_is_invalid_input_naming_the_attachment() {
    let (_scratch, engine) = scratch_engine("engine-draft-content-id-invalid");
    let draft = create(&engine, DraftSource::New);
    let object =
        Arc::new(block_on(engine.publish_draft_attachment(Cursor::new(b"image"))).unwrap());
    let too_long = format!("{}@b", "a".repeat(249));
    assert_eq!(too_long.len(), 251);

    let cases: Vec<(&str, String, &str, &str)> = vec![
        (
            "no-at.png",
            "plain".to_owned(),
            "image/png",
            "not dot-atom@dot-atom",
        ),
        (
            "two-at.png",
            "a@b@c".to_owned(),
            "image/png",
            "not dot-atom@dot-atom",
        ),
        (
            "empty-atom.png",
            "a..b@c".to_owned(),
            "image/png",
            "not dot-atom@dot-atom",
        ),
        (
            "space.png",
            "a b@c".to_owned(),
            "image/png",
            "not dot-atom@dot-atom",
        ),
        (
            "angles.png",
            "<a@b>".to_owned(),
            "image/png",
            "not dot-atom@dot-atom",
        ),
        (
            "non-ascii.png",
            "a@b\u{e9}".to_owned(),
            "image/png",
            "not dot-atom@dot-atom",
        ),
        (
            "too-long.png",
            too_long,
            "image/png",
            "longer than 250 bytes",
        ),
        (
            "wrong-type.txt",
            "a@b".to_owned(),
            "text/plain",
            "image/png",
        ),
    ];
    for (filename, content_id, media_type, expected) in cases {
        let mut bad = content("bad");
        bad.attachments = vec![DraftAttachment::New {
            object: Arc::clone(&object),
            filename: filename.to_owned(),
            media_type: media_type.to_owned(),
            content_id: Some(content_id.clone()),
        }];
        let key = engine.new_idempotency_key();
        match block_on(engine.save_draft(&key, draft.draft_id(), None, bad)) {
            Err(EngineError::InvalidInput { field, message }) => {
                assert_eq!(field, "attachments");
                assert!(message.contains(filename), "{message}");
                assert!(message.contains(expected), "{message}");
            }
            other => panic!("{content_id:?} must be InvalidInput: {other:?}"),
        }
    }

    // The same Content-ID twice in one revision is refused on the
    // second entry, named by its filename.
    let mut duplicate = content("duplicate");
    duplicate.attachments = vec![
        DraftAttachment::New {
            object: Arc::clone(&object),
            filename: "one.png".to_owned(),
            media_type: "image/png".to_owned(),
            content_id: Some("a@b".to_owned()),
        },
        DraftAttachment::New {
            object: Arc::clone(&object),
            filename: "two.png".to_owned(),
            media_type: "image/png".to_owned(),
            content_id: Some("a@b".to_owned()),
        },
    ];
    match block_on(engine.save_draft(
        &engine.new_idempotency_key(),
        draft.draft_id(),
        None,
        duplicate,
    )) {
        Err(EngineError::InvalidInput { field, message }) => {
            assert_eq!(field, "attachments");
            assert!(message.contains("two.png"), "{message}");
            assert!(message.contains("already used"), "{message}");
        }
        other => panic!("a duplicate Content-ID must be InvalidInput: {other:?}"),
    }

    assert!(
        block_on(engine.draft(draft.draft_id()))
            .unwrap()
            .revision
            .is_none()
    );
    block_on(engine.shutdown()).unwrap();
}

/// A retained attachment may gain a Content-ID the base revision did
/// not store; the new revision reports it (spec/07).
#[test]
fn a_retained_attachment_may_gain_a_content_id() {
    let (_scratch, engine) = scratch_engine("engine-draft-content-id-retained");
    let draft = create(&engine, DraftSource::New);
    let object = block_on(engine.publish_draft_attachment(Cursor::new(b"image"))).unwrap();
    let mut first = content("first");
    first.attachments = vec![DraftAttachment::New {
        object: std::sync::Arc::new(object),
        filename: "chart.png".to_owned(),
        media_type: "image/png".to_owned(),
        content_id: None,
    }];
    let saved = save(&engine, draft.draft_id(), None, first);
    let reference = block_on(engine.draft(draft.draft_id()))
        .unwrap()
        .revision
        .unwrap()
        .attachments[0]
        .clone();
    assert_eq!(reference.content_id, None);

    let mut retained = reference.clone();
    retained.content_id =
        Some("0f8fad5b-d9cb-469f-a165-70867728950e@sweetbriar.invalid".to_owned());
    let mut second = content("second");
    second.attachments = vec![DraftAttachment::Retained(retained)];
    save(&engine, draft.draft_id(), Some(saved.revision_id()), second);

    let revision = block_on(engine.draft(draft.draft_id()))
        .unwrap()
        .revision
        .unwrap();
    assert_eq!(
        revision.attachments[0].content_id.as_deref(),
        Some("0f8fad5b-d9cb-469f-a165-70867728950e@sweetbriar.invalid")
    );
    block_on(engine.shutdown()).unwrap();
}
