use super::*;

/// INBOX's occurrence of the shared message (UID 7) and Archive's
/// mailbox id.
fn inbox_occurrence_and_archive(engine: &Engine, account: &str) -> (i64, i64) {
    let account = account.to_owned();
    engine
        .resources()
        .read(move |tx| {
            let occurrence = tx
                .query_row(
                    "SELECT o.occurrence_id FROM occurrences o
                     JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                     WHERE o.account_id = ?1 AND m.remote_name = 'INBOX' AND o.uid = 7
                       AND o.state = 'present'",
                    [account.as_str()],
                    |row| row.get(0),
                )
                .unwrap();
            let archive = tx
                .query_row(
                    "SELECT mailbox_id FROM mailboxes
                     WHERE account_id = ?1 AND remote_name = 'Archive'",
                    [account.as_str()],
                    |row| row.get(0),
                )
                .unwrap();
            Ok((occurrence, archive))
        })
        .unwrap()
}

/// Every session's login drops: the account is offline, and its worker
/// retries without ever reaching a session.
fn unreachable_script() -> Script {
    Script::new(vec![
        Profile::bridge().capability_step(),
        Step::on(Expect::command("LOGIN"), vec![Reply::Drop]),
    ])
    .implicit_tls()
}

/// Startup recovery (spec/04 "Intents and the mutation matrix"): an
/// intent a crash left `in_flight` is `pending` again as the worker
/// starts, before any session, so it can be undone or cancelled while
/// the server can't be reached.
#[test]
fn an_intent_a_crash_left_in_flight_is_pending_again_before_any_session() {
    let scratch = ScratchDir::new("account-worker-startup-recovery");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        unreachable_script(),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    // A flag change the server never sees, left as a crash during its
    // run leaves it: claimed, so `in_flight`.
    let engine = open(&scratch, &secrets);
    let (occurrence, _) = inbox_occurrence_and_archive(&engine, &account);
    block_on(engine.set_flags(
        "startup-recovery-1",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        Vec::new(),
        vec!["\\Seen".to_owned()],
    ))
    .expect("the flag change is planned");
    let id = account.clone();
    block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute(
            "UPDATE intents SET state = 'in_flight', wait_reason = NULL WHERE account_id = ?1",
            [id.as_str()],
        )
        .unwrap();
        Ok(())
    }))
    .unwrap();
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);
    eventually("the worker's start recovers the intent", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, _)| state == "pending" && op == "set_flags")
    });
    // Workers predating phase writes could have sent this flag
    // without leaving any evidence. Treat it as needing a live read.
    let sent: bool = engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .query_row(
                    "SELECT coalesce(json_extract(evidence_json, '$.sent'), 0)
                         FROM intents WHERE account_id = ?1",
                    [account],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    assert!(
        sent,
        "recovery must reconcile a legacy flag before retrying"
    );
    assert_eq!(commands(&server, "UID STORE"), 0, "no session ran it");
    shutdown_promptly(engine);
}

fn unselect() -> Step {
    Step::on(
        Expect::command("UNSELECT"),
        vec![Reply::ok("UNSELECT completed")],
    )
}

fn source_gone() -> Step {
    Step::on(
        Expect::command("UID FETCH 7 UID"),
        vec![Reply::ok("UID FETCH completed")],
    )
}

pub(super) fn archive_identifiers(keys: &[&str]) -> Step {
    let mut replies = Vec::new();
    for (index, key) in keys.iter().enumerate() {
        let uid = 12 + index;
        replies.push(Reply::UntaggedLiteral {
            head: format!(
                "{} FETCH (UID {uid} FLAGS (\\Seen) INTERNALDATE \"02-Nov-2026 09:15:02 +0000\" \
                 RFC822.SIZE 2048 BODY[HEADER.FIELDS (X-PM-INTERNAL-ID)]",
                index + 1
            ),
            bytes: format!("X-Pm-Internal-Id: {key}\r\n\r\n").into_bytes(),
            tail: ")".to_owned(),
        });
    }
    replies.push(Reply::ok("UID FETCH completed"));
    let uids = if keys.len() == 1 { "12" } else { "12:13" };
    Step::on(
        Expect::command(format!(
            "UID FETCH {uids} (UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS (X-PM-INTERNAL-ID)])"
        )),
        replies,
    )
}

/// The first worker rests under IDLE, then loses the connection. Its
/// replacement runs a pass before draining the interrupted intent.
fn interrupted(
    kind: Kind,
    first: Vec<Step>,
    resumed: Vec<Step>,
    inbox: Inbox,
    operation: &str,
    expected: &str,
    sends: usize,
) -> serde_json::Value {
    let scratch = ScratchDir::new("imap-recovery");
    let secrets = Arc::new(FakeSecrets::new());
    let mut retry = sync_script(inbox);
    retry
        .steps
        .extend([unselect(), Profile::bridge().select_step("INBOX")]);
    retry.steps.extend(resumed);
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        woken_script(kind, first, vec![]),
        sync_script(Inbox::Listed),
        retry,
    ])
    .unwrap();
    let engine = kind.open(&scratch, &secrets);
    let account = kind.add(&engine, server.port());
    rests(&server, 0);
    let (occurrence, archive) = inbox_occurrence_and_archive(&engine, &account);
    let selection = crate::MessageSelection::OccurrenceIds(vec![occurrence]);
    let command = match operation {
        "copy" => {
            block_on(engine.add_label("recover-copy", selection, archive)).unwrap();
            "UID COPY"
        }
        "move" => {
            block_on(engine.move_messages("recover-move", selection, archive)).unwrap();
            "UID MOVE"
        }
        "set_flags" => {
            block_on(engine.set_flags(
                "recover-flag",
                selection,
                vec![],
                vec!["\\Seen".to_owned()],
            ))
            .unwrap();
            "UID STORE"
        }
        _ => unreachable!(),
    };
    eventually("recovery settles the interrupted intent", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, _, _)| matches!(state.as_str(), "done" | "quarantined" | "parked"))
    });
    assert_eq!(
        intents(&engine, &account),
        vec![(expected.into(), operation.into(), 0)]
    );
    assert_eq!(commands(&server, command), sends);
    assert_eq!(commands(&server, "UID EXPUNGE"), 0);
    if operation != "set_flags" {
        assert_eq!(commands(&server, "UID STORE"), 0);
    }
    let evidence: String = engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .query_row(
                    "SELECT evidence_json FROM intents WHERE account_id = ?1",
                    [account],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    shutdown_promptly(engine);
    serde_json::from_str(&evidence).unwrap()
}

#[test]
fn a_missing_destination_cannot_complete_a_recovered_move_with_a_receipt() {
    recovered_receipt(false, false);
}

#[test]
fn a_recovered_move_verifies_the_receipt_even_if_the_pass_saw_the_source_leave() {
    recovered_receipt(true, false);
}

#[test]
fn a_move_receipt_survives_a_drop_before_the_tagged_completion() {
    recovered_receipt(false, true);
}

fn recovered_receipt(present: bool, drop_early: bool) {
    let profile = Profile::bridge();
    let mut destination = vec![];
    if present {
        destination.push(Reply::untagged("1 FETCH (UID 12)"));
    }
    destination.push(Reply::ok("UID FETCH completed"));
    let evidence = interrupted(
        Kind::Generic,
        vec![
            Step::on(
                Expect::command("UID MOVE 7 Archive"),
                vec![
                    Reply::untagged("OK [COPYUID 4100 7 12] Moved UIDs."),
                    if drop_early {
                        Reply::Drop
                    } else {
                        Reply::ok("MOVE completed")
                    },
                ],
            ),
            unselect(),
            Step::on(Expect::command("EXAMINE Archive"), vec![Reply::Drop]),
        ],
        vec![
            unselect(),
            profile.examine_step("Archive"),
            Step::on(Expect::command("UID FETCH 12 UID"), destination),
            unselect(),
            profile.select_step("INBOX"),
            source_gone(),
        ],
        if present { Inbox::Late } else { Inbox::Listed },
        "move",
        if present { "done" } else { "quarantined" },
        1,
    );
    assert_eq!(evidence["copied"]["destination_uid"], 12);
}

#[test]
fn a_bridge_copy_is_found_only_above_the_saved_destination_checkpoint() {
    bridge_recovery("copy", &[PROVIDER_KEY], "done");
}

#[test]
fn a_bridge_move_needs_the_provider_key_even_when_the_source_is_gone() {
    bridge_recovery("move", &["different"], "quarantined");
}

#[test]
fn an_interrupted_bridge_move_finds_its_new_uid_without_a_receipt() {
    bridge_recovery("move", &[PROVIDER_KEY], "done");
}

#[test]
fn a_bridge_copy_with_two_matches_is_ambiguous() {
    bridge_recovery("copy", &[PROVIDER_KEY, PROVIDER_KEY], "quarantined");
}

fn bridge_recovery(operation: &str, keys: &[&str], expected: &str) {
    let profile = Profile::bridge();
    let mut checkpoint = profile.status_step("Archive");
    checkpoint.send[0] =
        Reply::untagged("STATUS Archive (MESSAGES 1 UIDNEXT 12 UIDVALIDITY 4100 UNSEEN 0)");
    let mut archive = profile.examine_step("Archive");
    archive.send[1] = Reply::untagged(format!("{} EXISTS", keys.len() + 1));
    archive.send[4] = Reply::untagged("OK [UIDNEXT 14] Predicted next UID");
    let listed = if keys.len() == 1 {
        "SEARCH 3 12"
    } else {
        "SEARCH 3 12 13"
    };
    let evidence = interrupted(
        Kind::Bridge,
        vec![
            checkpoint,
            Step::on(
                Expect::command(format!("UID {operation} 7 Archive")),
                vec![Reply::Drop],
            ),
        ],
        vec![
            unselect(),
            archive,
            Step::on(
                Expect::command("UID SEARCH ALL"),
                vec![Reply::untagged(listed), Reply::ok("searched")],
            ),
            archive_identifiers(keys),
            unselect(),
            profile.select_step("INBOX"),
            source_gone(),
        ],
        Inbox::Listed,
        operation,
        expected,
        1,
    );
    assert_eq!(evidence["bridge"]["uid_next"], 12);
    assert_eq!(evidence["bridge"]["uid_validity"], 4100);
    if expected == "done" {
        assert_eq!(evidence["copied"]["destination_uid"], 12);
    }
}

#[test]
fn an_interrupted_flag_is_retried_only_if_still_needed() {
    let profile = Profile::bridge();
    for applied in [true, false] {
        let mut resumed = Kind::Bridge.target_steps();
        resumed.push(profile.confirm_flags_step("INBOX", if applied { "" } else { "\\Seen" }));
        if !applied {
            resumed.push(profile.store_flag_step("INBOX", "\\Seen", false));
            resumed.push(profile.confirm_flags_step("INBOX", ""));
        }
        interrupted(
            Kind::Bridge,
            vec![Step::on(Expect::command("UID STORE"), vec![Reply::Drop])],
            resumed,
            Inbox::Listed,
            "set_flags",
            "done",
            if applied { 1 } else { 2 },
        );
    }
}

#[test]
fn interrupted_generic_filing_without_a_receipt_never_repeats_the_command() {
    for (operation, expected) in [("move", "done"), ("copy", "quarantined")] {
        interrupted(
            Kind::Generic,
            vec![Step::on(
                Expect::command(format!("UID {operation} 7 Archive")),
                vec![Reply::Drop],
            )],
            vec![source_gone()],
            Inbox::Listed,
            operation,
            expected,
            1,
        );
    }
}

#[test]
fn a_copy_is_not_sent_when_its_evidence_write_fails() {
    let scratch = ScratchDir::new("account-worker-copy-without-evidence");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        woken_script(Kind::Generic, vec![], vec![]),
    ])
    .unwrap();
    let engine = Kind::Generic.open(&scratch, &secrets);
    let account = Kind::Generic.add(&engine, server.port());
    rests(&server, 0);
    block_on(engine.resources().write(WritePriority::Sync, |tx| {
        tx.execute_batch(
            "CREATE TEMP TRIGGER refuse_copy_evidence
             BEFORE UPDATE OF evidence_json ON main.intents
             WHEN NEW.op = 'copy'
             BEGIN SELECT RAISE(ABORT, 'test refuses the evidence write'); END;",
        )
        .unwrap();
        Ok(())
    }))
    .unwrap();
    let (occurrence, archive) = inbox_occurrence_and_archive(&engine, &account);
    block_on(engine.add_label(
        "no-evidence",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        archive,
    ))
    .unwrap();
    eventually("the evidence failure delays the copy", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, attempts)| state == "pending" && op == "copy" && *attempts == 1)
            || commands(&server, "UID COPY") > 0
    });
    assert_eq!(commands(&server, "UID COPY"), 0);
    shutdown_promptly(engine);
}

#[test]
fn a_copy_answered_without_copyuid_is_quarantined_not_sent_again() {
    let scratch = ScratchDir::new("imap-unproven-copy");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        woken_script(
            Kind::Generic,
            vec![Step::on(
                Expect::command("UID COPY"),
                vec![Reply::ok("COPY completed")],
            )],
            vec![],
        ),
    ])
    .unwrap();
    let engine = Kind::Generic.open(&scratch, &secrets);
    let account = Kind::Generic.add(&engine, server.port());
    rests(&server, 0);
    let (occurrence, archive) = inbox_occurrence_and_archive(&engine, &account);
    block_on(engine.add_label(
        "copy-no-uid",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        archive,
    ))
    .unwrap();
    eventually("an unproven copy is quarantined", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, _)| state == "quarantined" && op == "copy")
    });
    assert_eq!(commands(&server, "UID COPY"), 1);
    shutdown_promptly(engine);
}

/// The fallback's STORE reached the server, but its OK did not. The
/// resumed session advertises MOVE. Neither command should be replayed.
#[test]
fn a_fallback_verifies_the_copy_and_the_deleted_flag_before_resuming() {
    let profile = Profile::bridge();
    let mut archive = profile.examine_step("Archive");
    archive.send[1] = Reply::untagged("1 EXISTS");
    archive.send[4] = Reply::untagged("OK [UIDNEXT 13] Predicted next UID");
    let verify = vec![
        unselect(),
        archive,
        Step::on(
            Expect::command("UID FETCH 12 UID"),
            vec![
                Reply::untagged("1 FETCH (UID 12)"),
                Reply::ok("UID FETCH completed"),
            ],
        ),
        unselect(),
        profile.select_step("INBOX"),
        profile.uid_exists_step("INBOX"),
    ];
    let mut first = vec![Step::on(
        Expect::command("UID COPY 7 Archive"),
        vec![Reply::ok("[COPYUID 4100 7 12] COPY completed")],
    )];
    first.extend(verify.clone());
    first.push(Step::on(
        Expect::command("UID STORE 7 +FLAGS.SILENT (\\Deleted)"),
        vec![Reply::Drop],
    ));
    let mut initial = woken_script(Kind::Generic, first, vec![]);
    for step in &mut initial.steps {
        for reply in &mut step.send {
            if let Reply::Untagged(text) = reply
                && text.starts_with("CAPABILITY")
            {
                *text = text.replace(" MOVE", "");
            }
        }
    }
    let mut retry = sync_script(Inbox::Listed);
    retry
        .steps
        .extend([unselect(), profile.select_step("INBOX")]);
    retry.steps.extend(verify);
    retry.steps.extend([
        profile.confirm_flags_step("INBOX", "\\Deleted"),
        Step::on(
            Expect::command("UID EXPUNGE 7"),
            vec![Reply::ok("expunged")],
        ),
        source_gone(),
    ]);
    let scratch = ScratchDir::new("imap-interrupted-fallback");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        initial,
        sync_script(Inbox::Listed),
        retry,
    ])
    .unwrap();
    let engine = Kind::Generic.open(&scratch, &secrets);
    let account = Kind::Generic.add(&engine, server.port());
    rests(&server, 0);
    file_to_archive(&engine, &account);
    eventually("fallback resumes after the STORE", || {
        commands(&server, "UID STORE") > 1
            || intents(&engine, &account)
                .iter()
                .any(|(state, _, _)| state == "done")
    });
    assert_eq!(commands(&server, "UID STORE"), 1);
    assert_eq!(commands(&server, "UID MOVE"), 0);
    assert_eq!(commands(&server, "UID COPY"), 1);
    assert_eq!(commands(&server, "UID FETCH 12 UID"), 2);
    assert_eq!(commands(&server, "UID EXPUNGE 7"), 1);
    shutdown_promptly(engine);
}

#[test]
fn a_move_receipt_is_durable_before_the_final_reply() {
    let scratch = ScratchDir::new("imap-early-receipt");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        woken_script(
            Kind::Generic,
            vec![Step::on(
                Expect::command("UID MOVE"),
                vec![Reply::untagged("OK [COPYUID 4100 7 12] Moved UIDs.")],
            )],
            vec![],
        ),
    ])
    .unwrap();
    let engine = Kind::Generic.open(&scratch, &secrets);
    let account = Kind::Generic.add(&engine, server.port());
    rests(&server, 0);
    file_to_archive(&engine, &account);
    eventually("the server receives the move", || {
        commands(&server, "UID MOVE") == 1
    });
    let disconnected = server.disconnected_count();
    eventually(
        "the untagged receipt commits while the reply is outstanding",
        || {
            let id = account.clone();
            engine
                .resources()
                .read(move |tx| {
                    let query = "SELECT EXISTS(SELECT 1 FROM intents WHERE account_id = ?1
                         AND state = 'in_flight'
                         AND json_extract(evidence_json, '$.copied.destination_uid') = 12)";
                    Ok(tx.query_row(query, [id], |row| row.get(0)).unwrap())
                })
                .unwrap()
        },
    );
    // Waiting for the command timeout and only then recording the
    // receipt would leave the whole wait vulnerable to interruption.
    assert_eq!(server.disconnected_count(), disconnected);
    shutdown_promptly(engine);
}
