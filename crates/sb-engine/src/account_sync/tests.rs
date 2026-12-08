//! Account workers over the fake Bridge server and the fake secret
//! store (spec/04 "Account states and health"): a connect keeps the
//! account healthy; a refused connection shows "Bridge isn't running"
//! while retries continue; a refused login, a changed certificate or a
//! missing credential pauses the account and ends the worker; shutdown
//! stops a worker even while it waits to retry. A live session's pass
//! syncs every selectable mailbox's headers (spec/04 steps 1-3).

use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};

use sb_resources::{IntegrityCheck, SecretStore, WritePriority};
use sb_test_support::{
    Expect, FakeImapServer, FakeSecrets, Profile, Reply, ScratchDir, Script, Step, block_on,
    cert_der, damage_an_index,
};

use crate::{
    AccountState, AddressMode, BridgeAccountParams, BridgeIdentity, CertificatePin,
    EndpointSecurity, Engine, EngineError, IdentitySendable, Secret,
};

const PASSWORD: &str = "bridge-worker-secret-5E1B";
const DEADLINE: Duration = Duration::from_secs(20);

/// The Bridge profile's selectable mailboxes in the order a pass
/// visits them: INBOX, then by name.
const SYNC_ORDER: [&str; 10] = [
    "INBOX",
    "All Mail",
    "Archive",
    "Drafts",
    "Folders/Travel",
    "Labels/Receipts",
    "Sent",
    "Spam",
    "Starred",
    "Trash",
];

/// Where the profile's one shared message appears: `(mailbox, uid,
/// seen, flagged)`.
const MEMBERS: [(&str, i64, bool, bool); 5] = [
    ("All Mail", 9, true, true),
    ("Folders/Travel", 3, false, false),
    ("INBOX", 7, true, false),
    ("Labels/Receipts", 5, true, true),
    ("Starred", 2, false, true),
];

/// The shared message's `X-Pm-Internal-Id`.
const PROVIDER_KEY: &str = "pm-7f3a9c21";

/// Greeting to authenticated session; `login_ok` false refuses LOGIN.
fn login_steps(profile: &Profile, login_ok: bool) -> Vec<Step> {
    let login = Step::on(
        Expect::command("LOGIN"),
        vec![if login_ok {
            Reply::ok("LOGIN completed")
        } else {
            Reply::TaggedNo("LOGIN failed".to_owned())
        }],
    );
    let mut steps = vec![profile.capability_step(), login];
    if login_ok {
        steps.extend([
            profile.capability_step(),
            Step::on(
                Expect::command("ID"),
                vec![
                    Reply::untagged("ID (\"name\" \"Proton Mail Bridge\")"),
                    Reply::ok("ID completed"),
                ],
            ),
            profile.capability_step(),
        ]);
    }
    steps
}

/// The setup probe's conversation; `login_ok` false refuses LOGIN.
fn bridge_script(login_ok: bool) -> Script {
    let mut steps = login_steps(&Profile::bridge(), login_ok);
    if login_ok {
        steps.extend([
            Step::on(
                Expect::command("LIST"),
                vec![
                    Reply::untagged("LIST () \"/\" INBOX"),
                    Reply::ok("LIST completed"),
                ],
            ),
            Step::on(
                Expect::command("LOGOUT"),
                vec![Reply::untagged("BYE"), Reply::ok("LOGOUT completed")],
            ),
        ]);
    }
    Script::new(steps).implicit_tls()
}

/// What INBOX shows a worker's session.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Inbox {
    /// The shared message at UID 7.
    Listed,
    /// Bridge has not materialized it yet: no UIDs, UIDNEXT 8 all
    /// the same.
    Late,
    /// Its header fetch stalls for `STALL` before answering.
    Stalled,
    /// A second message at UID 8 whose header section alone exceeds a
    /// batch's write budget.
    Oversized,
}

/// The header fields as the client sends them: uppercased and sorted.
fn requested_fields() -> String {
    let mut fields: Vec<String> = HEADER_FIELDS
        .split_whitespace()
        .map(|field| field.to_ascii_uppercase())
        .collect();
    fields.sort();
    fields.join(" ")
}

/// The header fields the sync loop asks for, as the server echoes them.
const HEADER_FIELDS: &str = "DATE FROM REPLY-TO TO CC SUBJECT MESSAGE-ID IN-REPLY-TO \
     REFERENCES LIST-ID DELIVERED-TO X-ORIGINAL-TO X-PM-INTERNAL-ID";

/// INBOX's answers when it also holds the oversized message.
fn oversized_inbox(profile: &Profile) -> Vec<Step> {
    let mut references = String::from("References:");
    while references.len() < 3 * 1024 * 1024 {
        references.push_str(" <ref-0123456789abcdef@lists.example.org>\r\n");
    }
    let literal = format!(
        "Subject: a very long thread\r\nMessage-ID: <long@example.org>\r\n{references}\
         X-Pm-Internal-Id: pm-oversized\r\n\r\n"
    );
    let mut rows = profile.header_rows_step("INBOX");
    rows.expect = Expect::command(format!(
        "UID FETCH 7,8 (UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS ({})])",
        requested_fields()
    ));
    let ok = rows.send.pop().expect("the tagged OK");
    rows.send.push(Reply::UntaggedLiteral {
        head: format!(
            "2 FETCH (UID 8 FLAGS () INTERNALDATE \"02-Nov-2026 10:00:00 +0000\" \
             RFC822.SIZE 4096 BODY[HEADER.FIELDS ({HEADER_FIELDS})]"
        ),
        bytes: literal.into_bytes(),
        tail: ")".to_owned(),
    });
    rows.send.push(ok);
    vec![
        Step::on(
            Expect::command("EXAMINE INBOX"),
            vec![
                Reply::untagged("FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)"),
                Reply::untagged("2 EXISTS"),
                Reply::untagged("0 RECENT"),
                Reply::untagged("OK [UIDVALIDITY 4100] UIDs valid"),
                Reply::untagged("OK [UIDNEXT 9] Predicted next UID"),
                Reply::ok("[READ-ONLY] EXAMINE completed"),
            ],
        ),
        Step::on(
            Expect::command("UID SEARCH ALL"),
            vec![
                Reply::untagged("SEARCH 7 8"),
                Reply::ok("UID SEARCH completed"),
            ],
        ),
        Step::on(
            Expect::command("UID FETCH 1:* (UID FLAGS)"),
            vec![
                Reply::untagged("1 FETCH (UID 7 FLAGS (\\Seen))"),
                Reply::untagged("2 FETCH (UID 8 FLAGS ())"),
                Reply::ok("UID FETCH completed"),
            ],
        ),
        Step::on(
            Expect::command(
                "UID FETCH 7,8 (UID FLAGS INTERNALDATE RFC822.SIZE \
                 BODY.PEEK[HEADER.FIELDS (X-PM-INTERNAL-ID)])",
            ),
            vec![
                Reply::UntaggedLiteral {
                    head:
                        "1 FETCH (UID 7 FLAGS (\\Seen) INTERNALDATE \"02-Nov-2026 09:15:02 +0000\" \
                           RFC822.SIZE 2048 BODY[HEADER.FIELDS (X-PM-INTERNAL-ID)]"
                            .to_owned(),
                    bytes: b"X-Pm-Internal-Id: pm-7f3a9c21\r\n\r\n".to_vec(),
                    tail: ")".to_owned(),
                },
                Reply::UntaggedLiteral {
                    head: "2 FETCH (UID 8 FLAGS () INTERNALDATE \"02-Nov-2026 10:00:00 +0000\" \
                           RFC822.SIZE 4096 BODY[HEADER.FIELDS (X-PM-INTERNAL-ID)]"
                        .to_owned(),
                    bytes: b"X-Pm-Internal-Id: pm-oversized\r\n\r\n".to_vec(),
                    tail: ")".to_owned(),
                },
                Reply::ok("UID FETCH completed"),
            ],
        ),
        rows,
    ]
}

const STALL: Duration = Duration::from_secs(8);

/// The body queue's conversation after a pass (spec/04 step 4): it
/// examines the mailbox holding the message's lowest occurrence and
/// fetches the body once. Steps a session does not reach stay in the
/// script: the fake matches the first step that fits.
fn body_steps(profile: &Profile, mailbox: &str) -> Vec<Step> {
    let mut steps = vec![
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        ),
        profile.examine_step(mailbox),
    ];
    steps.extend(profile.body_steps(mailbox));
    steps
}

/// A worker's session: login, then one pass over the Bridge profile
/// (LIST, then EXAMINE, UID SEARCH and the header rows per mailbox in
/// pass order, UNSELECT between selections), then the body queue's
/// fetch of the shared message.
fn sync_script(inbox: Inbox) -> Script {
    refusing_script(inbox, None)
}

/// `sync_script`, but Bridge answers EXAMINE of `refused` with a tagged
/// NO (a mailbox it cannot serve right now).
fn refusing_script(inbox: Inbox, refused: Option<&str>) -> Script {
    let profile = Profile::bridge();
    let mut steps = login_steps(&profile, true);
    steps.push(profile.list_step());
    for (index, mailbox) in SYNC_ORDER.into_iter().enumerate() {
        if index > 0 {
            steps.push(Step::on(
                Expect::command("UNSELECT"),
                vec![Reply::ok("UNSELECT completed")],
            ));
        }
        if refused == Some(mailbox) {
            steps.push(Step::on(
                Expect::command(format!("EXAMINE {mailbox}")),
                vec![Reply::TaggedNo("mailbox unavailable".to_owned())],
            ));
            continue;
        }
        if mailbox == "INBOX" && inbox == Inbox::Oversized {
            steps.extend(oversized_inbox(&profile));
            continue;
        }
        steps.push(profile.examine_step(mailbox));
        if mailbox == "INBOX" && inbox == Inbox::Late {
            steps.push(Step::on(
                Expect::command("UID SEARCH ALL"),
                vec![Reply::untagged("SEARCH"), Reply::ok("UID SEARCH completed")],
            ));
            steps.push(Step::on(
                Expect::command("UID FETCH"),
                vec![Reply::ok("UID FETCH completed")],
            ));
            continue;
        }
        steps.push(profile.uid_search_step(mailbox));
        steps.push(profile.fetch_flags_step(mailbox));
        if MEMBERS.iter().any(|member| member.0 == mailbox) {
            // The session's first pass re-checks identities (step 7).
            steps.extend(profile.identity_steps(mailbox));
            let mut rows = profile.header_rows_step(mailbox);
            if mailbox == "INBOX" && inbox == Inbox::Stalled {
                rows.send.insert(0, Reply::Delay(STALL));
            }
            steps.push(rows);
        }
    }
    // The body queue fetches the shared message once, from whichever
    // mailbox holds its lowest occurrence.
    steps.extend(body_steps(&profile, "INBOX"));
    steps.extend(body_steps(&profile, "All Mail"));
    // The IDLE watcher's session, started after the pass, idles on
    // INBOX without a hint.
    steps.push(Step::on(
        Expect::command("IDLE"),
        vec![Reply::Continuation("idling".to_owned())],
    ));
    Script::new(steps).implicit_tls()
}

/// How long the watcher's IDLE runs before Bridge reports news.
const HINT_DELAY: Duration = Duration::from_millis(500);

/// A session for either of the account's connections, as their order
/// is not fixed: the pass, an IDLE that reports a second INBOX message
/// after `HINT_DELAY`, and the INBOX pass that hint wakes.
fn hinting_script() -> Script {
    let mut script = sync_script(Inbox::Listed);
    let idle = script.steps.pop().expect("the quiet IDLE");
    assert_eq!(idle.send.len(), 1);
    let literal = "Subject: gate change\r\nMessage-ID: <msg-8@example.org>\r\n\
                   X-Pm-Internal-Id: pm-8b2d4e60\r\n\r\n";
    script.steps.extend([
        Step::on(
            Expect::command("IDLE"),
            vec![
                Reply::Continuation("idling".to_owned()),
                Reply::Delay(HINT_DELAY),
                Reply::untagged("2 EXISTS"),
            ],
        ),
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        ),
        Step::on(
            Expect::command("EXAMINE INBOX"),
            vec![
                Reply::untagged("FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)"),
                Reply::untagged("2 EXISTS"),
                Reply::untagged("0 RECENT"),
                Reply::untagged("OK [UIDVALIDITY 4100] UIDs valid"),
                Reply::untagged("OK [UIDNEXT 9] Predicted next UID"),
                Reply::ok("[READ-ONLY] EXAMINE completed"),
            ],
        ),
        Step::on(
            Expect::command("UID SEARCH ALL"),
            vec![
                Reply::untagged("SEARCH 7 8"),
                Reply::ok("UID SEARCH completed"),
            ],
        ),
        Step::on(
            Expect::command("UID FETCH"),
            vec![
                Reply::untagged("1 FETCH (UID 7 FLAGS (\\Seen))"),
                Reply::untagged("2 FETCH (UID 8 FLAGS ())"),
                Reply::ok("UID FETCH completed"),
            ],
        ),
        Step::on(
            Expect::command("UID FETCH"),
            vec![
                Reply::UntaggedLiteral {
                    head: format!(
                        "2 FETCH (UID 8 FLAGS () INTERNALDATE \"02-Nov-2026 10:00:00 +0000\" \
                         RFC822.SIZE 1024 BODY[HEADER.FIELDS ({HEADER_FIELDS})]"
                    ),
                    bytes: literal.as_bytes().to_vec(),
                    tail: ")".to_owned(),
                },
                Reply::ok("UID FETCH completed"),
            ],
        ),
        // The queue then fetches the new message's body.
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        ),
        Profile::bridge().examine_step("INBOX"),
        Step::on(
            Expect::command("UID FETCH 8 (UID BODY.PEEK[])"),
            vec![
                Reply::UntaggedLiteral {
                    head: "2 FETCH (UID 8 BODY[]".to_owned(),
                    bytes: b"Message-ID: <msg-8@example.org>\r\n\
                             X-Pm-Internal-Id: pm-8b2d4e60\r\n\r\nGate change.\r\n"
                        .to_vec(),
                    tail: ")".to_owned(),
                },
                Reply::ok("UID FETCH completed"),
            ],
        ),
    ]);
    script
}

/// `(remote_name, sync_state, uidnext)` of the account's mailboxes, by
/// name.
fn mailboxes(engine: &Engine, account: &str) -> Vec<(String, String, Option<i64>)> {
    let account = account.to_owned();
    engine
        .resources()
        .read(move |tx| {
            let mut statement = tx
                .prepare(
                    "SELECT remote_name, sync_state, uidnext FROM mailboxes
                     WHERE account_id = ?1 ORDER BY remote_name",
                )
                .unwrap();
            let rows = statement
                .query_map([account], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
                .unwrap()
                .map(Result::unwrap)
                .collect();
            Ok(rows)
        })
        .unwrap()
}

/// `(mailbox, uid, seen, flagged, provider_key)` of the account's
/// current occurrences, by mailbox name.
fn occurrences(engine: &Engine, account: &str) -> Vec<(String, i64, bool, bool, String)> {
    let account = account.to_owned();
    engine
        .resources()
        .read(move |tx| {
            let mut statement = tx
                .prepare(
                    "SELECT m.remote_name, o.uid, o.f_seen, o.f_flagged, l.provider_key
                     FROM occurrences o
                     JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                     JOIN logical_messages l ON l.message_id = o.message_id
                     WHERE o.account_id = ?1 AND o.state = 'present'
                     ORDER BY m.remote_name",
                )
                .unwrap();
            let rows = statement
                .query_map([account], |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                    ))
                })
                .unwrap()
                .map(Result::unwrap)
                .collect();
            Ok(rows)
        })
        .unwrap()
}

/// The account's logical messages and stored header literals.
fn messages(engine: &Engine, account: &str) -> (i64, i64) {
    let account = account.to_owned();
    engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .query_row(
                    "SELECT (SELECT count(*) FROM logical_messages WHERE account_id = ?1),
                            (SELECT count(*) FROM message_headers h
                             JOIN logical_messages l ON l.message_id = h.message_id
                             WHERE l.account_id = ?1 AND h.subject = 'Re: boarding pass')",
                    [account],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .unwrap())
        })
        .unwrap()
}

/// Whether every selectable mailbox finished its pass.
fn all_synced(engine: &Engine, account: &str) -> bool {
    mailboxes(engine, account)
        .iter()
        .filter(|(_, state, _)| state == "synced")
        .count()
        == SYNC_ORDER.len()
}

fn commands(server: &FakeImapServer, prefix: &str) -> usize {
    server
        .received()
        .iter()
        .filter(|command| {
            command
                .line
                .split_once(' ')
                .is_some_and(|(_, rest)| rest.starts_with(prefix))
        })
        .count()
}

/// The header-rows fetches (spec/04 step 3), as opposed to the flag
/// sweeps (step 5) and the identity re-check (step 7), which fetch
/// `X-PM-INTERNAL-ID` alone.
fn header_fetches(server: &FakeImapServer) -> usize {
    server
        .received()
        .iter()
        .filter(|command| command.line.contains("IN-REPLY-TO"))
        .count()
}

fn params(port: u16) -> BridgeAccountParams {
    BridgeAccountParams {
        display_name: "Owner Proton".to_owned(),
        username: "owner@example.org".to_owned(),
        password: Secret::new(PASSWORD.as_bytes().to_vec()),
        imap_port: port,
        imap_security: EndpointSecurity::Tls,
        smtp_port: 1025,
        smtp_security: EndpointSecurity::StartTls,
        pin: CertificatePin::of_der(&cert_der()),
        address_mode: Some(AddressMode::Combined),
        identities: vec![BridgeIdentity {
            email: "owner@example.org".to_owned(),
            display_name: "Owner".to_owned(),
            is_default: true,
            sendable: IdentitySendable::Provisional,
        }],
    }
}

fn open(scratch: &ScratchDir, secrets: &Arc<FakeSecrets>) -> Engine {
    let store: Arc<dyn SecretStore> = secrets.clone();
    block_on(Engine::open_with_secrets(
        &scratch.path().join("store"),
        store,
    ))
    .expect("the engine opens")
}

/// Add the account through setup (whose probe uses the first script)
/// and answer its id.
fn add(engine: &Engine, port: u16) -> String {
    block_on(engine.add_bridge_account("setup", params(port)))
        .expect("setup")
        .account_id
}

/// `(state, reason)` of the account.
fn state(engine: &Engine, account_id: &str) -> (AccountState, Option<String>) {
    let accounts = block_on(engine.accounts()).unwrap();
    let account = accounts
        .into_iter()
        .find(|account| account.account_id == account_id)
        .expect("the account is listed");
    (account.state, account.state_reason)
}

/// Poll until `done` holds or the deadline passes.
fn eventually(what: &str, mut done: impl FnMut() -> bool) {
    let start = Instant::now();
    while !done() {
        assert!(start.elapsed() < DEADLINE, "timed out waiting: {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn shutdown_promptly(engine: Engine) {
    let start = Instant::now();
    block_on(engine.shutdown()).unwrap();
    assert!(
        start.elapsed() < Duration::from_secs(5),
        "shutdown waited {:?} for the account worker",
        start.elapsed()
    );
}

fn logins(server: &FakeImapServer) -> usize {
    server
        .received()
        .iter()
        .filter(|command| command.line.contains("LOGIN"))
        .count()
}

/// How many logical messages have a thread.
fn threaded(engine: &Engine) -> i64 {
    engine
        .resources()
        .read(|tx| {
            Ok(tx
                .query_row("SELECT count(*) FROM d_thread_members", [], |row| {
                    row.get(0)
                })
                .unwrap())
        })
        .unwrap()
}

/// A pass that stored messages leaves them threaded within the
/// session: the worker asks for a rebuild when its pass ends (spec/02
/// "Threads"), where an import asks at the end of its turn.
#[test]
fn a_pass_that_stores_messages_rebuilds_the_threads() {
    let scratch = ScratchDir::new("account-worker-threads");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = open(&scratch, &secrets);
    assert_eq!(threaded(&engine), 0);

    let account = add(&engine, server.port());

    eventually("the first pass", || all_synced(&engine, &account));
    eventually("the thread rebuild", || {
        !engine
            .resources()
            .read(sb_resources::thread_revisions)
            .unwrap()
            .stale()
    });
    assert_eq!(messages(&engine, &account), (1, 1));
    assert_eq!(threaded(&engine), 1, "the synced message has its thread");
    shutdown_promptly(engine);
}

#[test]
fn an_added_account_s_pass_syncs_every_mailbox_into_one_logical_message() {
    let scratch = ScratchDir::new("account-worker-pass");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = open(&scratch, &secrets);

    let account = add(&engine, server.port());

    eventually("the first pass", || all_synced(&engine, &account));
    assert!(engine.account_jobs().running(&account));
    assert_eq!(state(&engine, &account), (AccountState::Active, None));
    // Every selectable mailbox checkpoints at the server's UIDNEXT; the
    // `\Noselect` parents are listed but never examined.
    let expected: Vec<(String, String, Option<i64>)> = [
        ("All Mail", "synced", Some(10)),
        ("Archive", "synced", Some(1)),
        ("Drafts", "synced", Some(1)),
        ("Folders", "new", None),
        ("Folders/Travel", "synced", Some(4)),
        ("INBOX", "synced", Some(8)),
        ("Labels", "new", None),
        ("Labels/Receipts", "synced", Some(6)),
        ("Sent", "synced", Some(1)),
        ("Spam", "synced", Some(1)),
        ("Starred", "synced", Some(3)),
        ("Trash", "synced", Some(1)),
    ]
    .map(|(name, state, uidnext)| (name.to_owned(), state.to_owned(), uidnext))
    .into();
    assert_eq!(mailboxes(&engine, &account), expected);
    // Five memberships, one logical message by X-Pm-Internal-Id, its
    // headers stored once.
    let expected: Vec<(String, i64, bool, bool, String)> = MEMBERS
        .map(|(mailbox, uid, seen, flagged)| {
            (
                mailbox.to_owned(),
                uid,
                seen,
                flagged,
                PROVIDER_KEY.to_owned(),
            )
        })
        .into();
    assert_eq!(occurrences(&engine, &account), expected);
    assert_eq!(messages(&engine, &account), (1, 1));
    assert_eq!(server.unexpected_count(), 0);
    shutdown_promptly(engine);
}

#[test]
fn a_restarted_worker_resumes_from_its_checkpoints_without_duplicates() {
    let scratch = ScratchDir::new("account-worker-resume");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);

    eventually("the second pass", || {
        commands(&server, "UID SEARCH") >= 2 * SYNC_ORDER.len()
    });
    // Nothing new: no second copy of anything, and (counted once the
    // worker is gone, so no later pass races the count) no header
    // fetch: the second pass only swept flags.
    assert_eq!(occurrences(&engine, &account).len(), MEMBERS.len());
    assert_eq!(messages(&engine, &account), (1, 1));
    assert!(all_synced(&engine, &account));
    shutdown_promptly(engine);
    assert_eq!(header_fetches(&server), MEMBERS.len());
}

/// A resumed session whose INBOX flags changed: UID 7 is unread
/// again, every other mailbox as the profile has it.
fn flags_changed_script() -> Script {
    let profile = Profile::bridge();
    let mut steps = login_steps(&profile, true);
    steps.push(profile.list_step());
    for (index, mailbox) in SYNC_ORDER.into_iter().enumerate() {
        if index > 0 {
            steps.push(Step::on(
                Expect::command("UNSELECT"),
                vec![Reply::ok("UNSELECT completed")],
            ));
        }
        steps.push(profile.examine_step(mailbox));
        steps.push(profile.uid_search_step(mailbox));
        if mailbox == "INBOX" {
            steps.push(Step::on(
                Expect::command("UID FETCH"),
                vec![
                    Reply::untagged("1 FETCH (UID 7 FLAGS ())"),
                    Reply::ok("UID FETCH completed"),
                ],
            ));
        } else {
            steps.push(profile.fetch_flags_step(mailbox));
        }
        if MEMBERS.iter().any(|member| member.0 == mailbox) {
            steps.extend(profile.identity_steps(mailbox));
        }
    }
    steps.push(Step::on(
        Expect::command("IDLE"),
        vec![Reply::Continuation("idling".to_owned())],
    ));
    Script::new(steps).implicit_tls()
}

#[test]
fn a_later_pass_converges_the_flags_the_server_changed() {
    let scratch = ScratchDir::new("account-worker-flags");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        flags_changed_script(),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);
    eventually("the sweep applies INBOX's flags", || {
        occurrences(&engine, &account)
            .into_iter()
            .any(|(mailbox, uid, seen, _, _)| mailbox == "INBOX" && uid == 7 && !seen)
    });
    // The sweep reads flags only: the other occurrences keep theirs,
    // and nothing was fetched twice.
    let others: Vec<(String, bool, bool)> = occurrences(&engine, &account)
        .into_iter()
        .filter(|(mailbox, ..)| mailbox != "INBOX")
        .map(|(mailbox, _, seen, flagged, _)| (mailbox, seen, flagged))
        .collect();
    let expected: Vec<(String, bool, bool)> = MEMBERS
        .iter()
        .filter(|(mailbox, ..)| *mailbox != "INBOX")
        .map(|(mailbox, _, seen, flagged)| (mailbox.to_string(), *seen, *flagged))
        .collect();
    assert_eq!(others, expected);
    assert_eq!(messages(&engine, &account), (1, 1));
    shutdown_promptly(engine);
}

/// A resumed session whose INBOX lists no UID any more: another
/// client expunged the shared message there.
fn inbox_emptied_script() -> Script {
    let profile = Profile::bridge();
    let mut steps = login_steps(&profile, true);
    steps.push(profile.list_step());
    for (index, mailbox) in SYNC_ORDER.into_iter().enumerate() {
        if index > 0 {
            steps.push(Step::on(
                Expect::command("UNSELECT"),
                vec![Reply::ok("UNSELECT completed")],
            ));
        }
        if mailbox == "INBOX" {
            steps.extend([
                Step::on(
                    Expect::command("EXAMINE INBOX"),
                    vec![
                        Reply::untagged("FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)"),
                        Reply::untagged("0 EXISTS"),
                        Reply::untagged("0 RECENT"),
                        Reply::untagged("OK [UIDVALIDITY 4100] UIDs valid"),
                        Reply::untagged("OK [UIDNEXT 8] Predicted next UID"),
                        Reply::ok("[READ-ONLY] EXAMINE completed"),
                    ],
                ),
                Step::on(
                    Expect::command("UID SEARCH ALL"),
                    vec![Reply::untagged("SEARCH"), Reply::ok("UID SEARCH completed")],
                ),
                Step::on(
                    Expect::command("UID FETCH"),
                    vec![Reply::ok("UID FETCH completed")],
                ),
            ]);
            continue;
        }
        steps.push(profile.examine_step(mailbox));
        steps.push(profile.uid_search_step(mailbox));
        steps.push(profile.fetch_flags_step(mailbox));
        if MEMBERS.iter().any(|member| member.0 == mailbox) {
            steps.extend(profile.identity_steps(mailbox));
        }
    }
    steps.push(Step::on(
        Expect::command("IDLE"),
        vec![Reply::Continuation("idling".to_owned())],
    ));
    Script::new(steps).implicit_tls()
}

/// A resumed session whose INBOX search is empty and whose flag rows
/// carry no UID: an incomplete observation (spec/04 "The breaker").
fn inbox_partial_sweep_script() -> Script {
    let profile = Profile::bridge();
    let mut steps = login_steps(&profile, true);
    steps.push(profile.list_step());
    for (index, mailbox) in SYNC_ORDER.into_iter().enumerate() {
        if index > 0 {
            steps.push(Step::on(
                Expect::command("UNSELECT"),
                vec![Reply::ok("UNSELECT completed")],
            ));
        }
        if mailbox == "INBOX" {
            steps.extend([
                Step::on(
                    Expect::command("EXAMINE INBOX"),
                    vec![
                        Reply::untagged("FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)"),
                        Reply::untagged("1 EXISTS"),
                        Reply::untagged("0 RECENT"),
                        Reply::untagged("OK [UIDVALIDITY 4100] UIDs valid"),
                        Reply::untagged("OK [UIDNEXT 8] Predicted next UID"),
                        Reply::ok("[READ-ONLY] EXAMINE completed"),
                    ],
                ),
                Step::on(
                    Expect::command("UID SEARCH ALL"),
                    vec![Reply::untagged("SEARCH"), Reply::ok("UID SEARCH completed")],
                ),
                // A row without its UID: no row, and the sweep's
                // coverage stays incomplete.
                Step::on(
                    Expect::command("UID FETCH"),
                    vec![
                        Reply::untagged("1 FETCH (FLAGS (\\Seen))"),
                        Reply::ok("UID FETCH completed"),
                    ],
                ),
            ]);
            continue;
        }
        steps.push(profile.examine_step(mailbox));
        steps.push(profile.uid_search_step(mailbox));
        steps.push(profile.fetch_flags_step(mailbox));
        if MEMBERS.iter().any(|member| member.0 == mailbox) {
            steps.extend(profile.identity_steps(mailbox));
        }
    }
    steps.push(Step::on(
        Expect::command("IDLE"),
        vec![Reply::Continuation("idling".to_owned())],
    ));
    Script::new(steps).implicit_tls()
}

/// `(event_id, state)` of the account's breaker events.
fn breaker_events(engine: &Engine, account: &str) -> Vec<(String, String)> {
    let account = account.to_owned();
    engine
        .resources()
        .read(move |tx| {
            let mut statement = tx
                .prepare(
                    "SELECT event_id, state FROM breaker_events
                     WHERE account_id = ?1 ORDER BY event_id",
                )
                .unwrap();
            let rows = statement
                .query_map([account], |row| Ok((row.get(0)?, row.get(1)?)))
                .unwrap()
                .map(Result::unwrap)
                .collect();
            Ok(rows)
        })
        .unwrap()
}

#[test]
fn a_message_that_left_inbox_is_withheld_then_applied_as_a_move() {
    let scratch = ScratchDir::new("account-worker-inventory");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        inbox_emptied_script(),
        inbox_emptied_script(),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    // One complete inventory without the UID only withholds it.
    let engine = open(&scratch, &secrets);
    eventually("INBOX's occurrence is withheld", || {
        occurrences(&engine, &account)
            .iter()
            .all(|(mailbox, ..)| mailbox != "INBOX")
    });
    assert!(breaker_events(&engine, &account).is_empty());
    shutdown_promptly(engine);

    // The second one decides it: the message is still present in the
    // other mailboxes, so it left INBOX rather than disappeared
    // (spec/04's single-folder move), and no event opens.
    let engine = open(&scratch, &secrets);
    eventually("INBOX's occurrence is gone for good", || {
        !engine
            .resources()
            .read(|tx| {
                Ok(tx
                    .query_row(
                        "SELECT COUNT(*) FROM occurrences o
                         JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                         WHERE o.account_id = ?1 AND m.remote_name = 'INBOX'
                           AND o.state <> 'vanished'",
                        [account.as_str()],
                        |row| row.get::<_, i64>(0),
                    )
                    .unwrap_or(1))
            })
            .unwrap()
            .eq(&0)
    });
    assert!(breaker_events(&engine, &account).is_empty());
    assert_eq!(occurrences(&engine, &account).len(), MEMBERS.len() - 1);
    assert_eq!(messages(&engine, &account), (1, 1));
    shutdown_promptly(engine);
}

#[test]
fn an_incomplete_sweep_never_decides_that_a_message_is_gone() {
    let scratch = ScratchDir::new("account-worker-partial-sweep");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        inbox_partial_sweep_script(),
        inbox_partial_sweep_script(),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    for round in 1..=2 {
        let engine = open(&scratch, &secrets);
        eventually("the pass runs", || {
            commands(&server, "UID SEARCH") >= (round + 1) * SYNC_ORDER.len()
        });
        assert_eq!(
            occurrences(&engine, &account).len(),
            MEMBERS.len(),
            "round {round}: nothing was decided"
        );
        assert!(breaker_events(&engine, &account).is_empty());
        shutdown_promptly(engine);
    }
}

/// A session whose server rebuilt every mailbox: EXAMINE reports a new
/// UIDVALIDITY and the shared message sits at the same UIDs.
fn rebuilt_script() -> Script {
    let profile = Profile::bridge();
    let mut steps = login_steps(&profile, true);
    steps.push(profile.list_step());
    for (index, mailbox) in SYNC_ORDER.into_iter().enumerate() {
        if index > 0 {
            steps.push(Step::on(
                Expect::command("UNSELECT"),
                vec![Reply::ok("UNSELECT completed")],
            ));
        }
        let members: Vec<&(&str, i64, bool, bool)> = MEMBERS
            .iter()
            .filter(|(name, ..)| *name == mailbox)
            .collect();
        let uidnext = members
            .iter()
            .map(|(_, uid, ..)| uid + 1)
            .max()
            .unwrap_or(1);
        steps.push(Step::on(
            Expect::command(format!("EXAMINE {mailbox}")),
            vec![
                Reply::untagged("FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)"),
                Reply::untagged(format!("{} EXISTS", members.len())),
                Reply::untagged("0 RECENT"),
                Reply::untagged("OK [UIDVALIDITY 4200] UIDs valid"),
                Reply::untagged(format!("OK [UIDNEXT {uidnext}] Predicted next UID")),
                Reply::ok("[READ-ONLY] EXAMINE completed"),
            ],
        ));
        steps.push(profile.uid_search_step(mailbox));
        steps.push(profile.fetch_flags_step(mailbox));
        if !members.is_empty() {
            steps.extend(profile.identity_steps(mailbox));
            steps.push(profile.header_rows_step(mailbox));
        }
    }
    steps.push(Step::on(
        Expect::command("IDLE"),
        vec![Reply::Continuation("idling".to_owned())],
    ));
    Script::new(steps).implicit_tls()
}

/// A session whose pass is followed by the body queue (spec/04 step
/// 4): the shared message's body is fetched once, from INBOX.
fn body_script() -> Script {
    sync_script(Inbox::Listed)
}

/// The account's logical messages that have a body.
fn acquired(engine: &Engine, account: &str) -> i64 {
    let account = account.to_owned();
    engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .query_row(
                    "SELECT COUNT(*) FROM logical_messages
                     WHERE account_id = ?1 AND acquisition_id IS NOT NULL",
                    [account],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap()
}

/// The body fetches the session made.
fn body_fetches(server: &FakeImapServer) -> usize {
    server
        .received()
        .iter()
        .filter(|command| command.line.contains("BODY.PEEK[]"))
        .count()
}

#[test]
fn a_message_in_several_mailboxes_is_fetched_once_and_never_marks_it_seen() {
    let scratch = ScratchDir::new("account-worker-bodies");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![bridge_script(true), body_script()]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());

    eventually("the body is acquired", || acquired(&engine, &account) == 1);

    assert_eq!(body_fetches(&server), 1, "one fetch per logical message");
    assert_eq!(
        commands(&server, "UID STORE"),
        0,
        "reading never sets \\Seen"
    );
    // The message is one logical message with its five occurrences.
    assert_eq!(occurrences(&engine, &account).len(), MEMBERS.len());
    assert_eq!(messages(&engine, &account), (1, 1));
    shutdown_promptly(engine);
}

/// A session that runs a pass and then the account's intents: the
/// shared message is marked unread (spec/04 "Intents and the mutation
/// matrix").
fn flag_intent_script() -> Script {
    let mut script = sync_script(Inbox::Listed);
    let profile = Profile::bridge();
    script.steps.push(profile.select_step("INBOX"));
    script.steps.extend(profile.identity_steps("INBOX"));
    script
        .steps
        .push(profile.store_flag_step("INBOX", "\\Seen", false));
    script.steps.push(profile.confirm_flags_step("INBOX", ""));
    script
}

/// The account's intents as `(state, op, attempts)`.
fn intents(engine: &Engine, account: &str) -> Vec<(String, String, i64)> {
    let account = account.to_owned();
    engine
        .resources()
        .read(move |tx| {
            let mut statement = tx
                .prepare(
                    "SELECT state, op, attempts FROM intents WHERE account_id = ?1
                     ORDER BY intent_id",
                )
                .unwrap();
            let rows = statement
                .query_map([account], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
                .unwrap()
                .map(Result::unwrap)
                .collect();
            Ok(rows)
        })
        .unwrap()
}

#[test]
fn a_planned_flag_change_reaches_the_server_once_and_is_confirmed() {
    let scratch = ScratchDir::new("account-worker-flag-intent");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        flag_intent_script(),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);
    // INBOX's occurrence (UID 7) is read; mark it unread.
    let occurrence: i64 = engine
        .resources()
        .read({
            let account = account.clone();
            move |tx| {
                Ok(tx
                    .query_row(
                        "SELECT o.occurrence_id FROM occurrences o
                         JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                         WHERE o.account_id = ?1 AND m.remote_name = 'INBOX' AND o.uid = 7",
                        [account],
                        |row| row.get(0),
                    )
                    .unwrap())
            }
        })
        .unwrap();
    let token = block_on(engine.set_flags(
        "flag-intent-1",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        Vec::new(),
        vec!["\\Seen".to_owned()],
    ))
    .expect("the flag change is planned");
    assert!(token.is_none(), "a flag change is its own inverse");

    eventually("the intent is done", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, _)| state == "done" && op == "set_flags")
    });
    // One store, and the local effect stands: INBOX's occurrence is
    // unread, while the other mailboxes' occurrences are untouched.
    assert_eq!(commands(&server, "UID STORE"), 1);
    let inbox_unread = occurrences(&engine, &account)
        .into_iter()
        .find(|(mailbox, uid, ..)| mailbox == "INBOX" && *uid == 7)
        .map(|(_, _, seen, _, _)| seen);
    assert_eq!(inbox_unread, Some(false));
    assert_eq!(intents(&engine, &account).len(), 1);
    shutdown_promptly(engine);
}

/// A session that runs a pass, rests under an IDLE that never hints
/// (until the next full pass, a quarter of an hour away), and is then
/// woken by a local flag change: an INBOX pass, then the change.
fn woken_flag_script() -> Script {
    let mut script = sync_script(Inbox::Listed);
    let profile = Profile::bridge();
    let unselect = || {
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        )
    };
    script.steps.extend([
        unselect(),
        profile.examine_step("INBOX"),
        profile.uid_search_step("INBOX"),
        profile.fetch_flags_step("INBOX"),
        unselect(),
        profile.select_step("INBOX"),
    ]);
    script.steps.extend(profile.identity_steps("INBOX"));
    script
        .steps
        .push(profile.store_flag_step("INBOX", "\\Seen", false));
    script.steps.push(profile.confirm_flags_step("INBOX", ""));
    script
}

/// spec/04-sync-imap "Pace": a local change wakes a worker that rests
/// while IDLE runs, as it wakes a Proton worker, rather than reaching
/// the server at the next full pass. Opening an unfetched body takes
/// the same wake.
#[test]
fn a_local_change_wakes_a_worker_resting_under_idle() {
    let scratch = ScratchDir::new("account-worker-wake");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![bridge_script(true), woken_flag_script()]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    // The pass ends with the body queue; the watcher then idles without
    // a hint, so the worker rests until its next full pass.
    eventually("the body and the idle", || {
        acquired(&engine, &account) == 1 && commands(&server, "IDLE") >= 1
    });
    std::thread::sleep(Duration::from_millis(300));
    let occurrence: i64 = engine
        .resources()
        .read({
            let account = account.clone();
            move |tx| {
                Ok(tx
                    .query_row(
                        "SELECT o.occurrence_id FROM occurrences o
                         JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                         WHERE o.account_id = ?1 AND m.remote_name = 'INBOX' AND o.uid = 7",
                        [account],
                        |row| row.get(0),
                    )
                    .unwrap())
            }
        })
        .unwrap();
    block_on(engine.set_flags(
        "wake-flag-1",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        Vec::new(),
        vec!["\\Seen".to_owned()],
    ))
    .expect("the flag change is planned");

    eventually("the woken worker runs the change", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, _)| state == "done" && op == "set_flags")
    });
    assert_eq!(commands(&server, "UID STORE"), 1);
    assert_eq!(server.unexpected_count(), 0);
    shutdown_promptly(engine);
}

/// `woken_flag_script`, but the connection drops as the flag change is
/// stored, leaving its intent `in_flight`.
fn dropped_flag_script() -> Script {
    let mut script = woken_flag_script();
    script.steps.truncate(script.steps.len() - 2);
    script
        .steps
        .push(Step::on(Expect::command("UID STORE"), vec![Reply::Drop]));
    script
}

/// An intent a dropped session interrupted returns to `pending` when
/// the next session starts (spec/04 "Intents and the mutation matrix"):
/// only this worker runs the account's intents, so nothing else has it
/// in flight. Left `in_flight`, it would never be claimed again, and it
/// would hold back every later intent on its message.
#[test]
fn an_intent_a_dropped_session_interrupted_runs_in_the_next_session() {
    let scratch = ScratchDir::new("account-worker-recover");
    let secrets = Arc::new(FakeSecrets::new());
    // The probe; the first worker session; its IDLE watcher; then every
    // later session runs a pass and stores the change.
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        dropped_flag_script(),
        dropped_flag_script(),
        flag_intent_script(),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    eventually("the body and the idle", || {
        acquired(&engine, &account) == 1 && commands(&server, "IDLE") >= 1
    });
    std::thread::sleep(Duration::from_millis(300));
    let occurrence: i64 = engine
        .resources()
        .read({
            let account = account.clone();
            move |tx| {
                Ok(tx
                    .query_row(
                        "SELECT o.occurrence_id FROM occurrences o
                         JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                         WHERE o.account_id = ?1 AND m.remote_name = 'INBOX' AND o.uid = 7",
                        [account],
                        |row| row.get(0),
                    )
                    .unwrap())
            }
        })
        .unwrap();
    block_on(engine.set_flags(
        "recover-flag-1",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        Vec::new(),
        vec!["\\Seen".to_owned()],
    ))
    .expect("the flag change is planned");

    eventually("the next session runs the interrupted change", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, _)| state == "done" && op == "set_flags")
    });
    assert_eq!(
        commands(&server, "UID STORE"),
        2,
        "the dropped one and the rerun"
    );
    assert_eq!(intents(&engine, &account).len(), 1);
    shutdown_promptly(engine);
}

/// A session that runs a pass and then files the shared message into
/// Archive with `UID MOVE` (spec/04 "Generic IMAP policy").
fn move_intent_script() -> Script {
    let mut script = sync_script(Inbox::Listed);
    let profile = Profile::bridge();
    script.steps.push(profile.select_step("INBOX"));
    script.steps.extend(profile.identity_steps("INBOX"));
    script.steps.push(Step::on(
        Expect::command("UID MOVE 7 Archive"),
        vec![Reply::ok("[COPYUID 4100 7 12] MOVE completed")],
    ));
    // The source UID is gone: no FETCH row answers.
    script.steps.push(Step::on(
        Expect::command("UID FETCH 7 UID"),
        vec![Reply::ok("UID FETCH completed")],
    ));
    script
}

#[test]
fn a_planned_move_reaches_the_server_once_and_the_source_uid_is_gone() {
    let scratch = ScratchDir::new("account-worker-move-intent");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        move_intent_script(),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);
    let (inbox_occurrence, inbox, archive) = {
        let account = account.clone();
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
                        |row| row.get::<_, i64>(0),
                    )
                    .unwrap();
                let mailbox = |name: &str| {
                    tx.query_row(
                        "SELECT mailbox_id FROM mailboxes
                         WHERE account_id = ?1 AND remote_name = ?2",
                        [account.as_str(), name],
                        |row| row.get::<_, i64>(0),
                    )
                    .unwrap()
                };
                Ok((occurrence, mailbox("INBOX"), mailbox("Archive")))
            })
            .unwrap()
    };

    let token = block_on(engine.move_messages(
        "move-intent-1",
        crate::MessageSelection::OccurrenceIds(vec![inbox_occurrence]),
        archive,
    ))
    .expect("the move is planned")
    .expect("a move is undoable");

    eventually("the move is done", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, _)| state == "done" && op == "move")
    });
    assert_eq!(commands(&server, "UID MOVE"), 1, "one move");
    // No delete phase: the server moved the message itself.
    assert_eq!(commands(&server, "UID STORE"), 0);
    assert_eq!(commands(&server, "UID EXPUNGE"), 0);
    // The command was marked sent before it went out, so no undo can
    // cancel a move the server may have run.
    let id = account.clone();
    let evidence: String = engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .query_row(
                    "SELECT evidence_json FROM intents WHERE account_id = ?1 AND op = 'move'",
                    [id.as_str()],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    let evidence: serde_json::Value = serde_json::from_str(&evidence).unwrap();
    assert_eq!(evidence["sent"], true, "{evidence}");
    assert_eq!(evidence["copied"]["destination_uid"], 12, "{evidence}");

    // Undo (spec/04-sync-imap "Undo"): the server named the copy UID 12
    // in Archive, which no sync has seen yet, so nothing proves where
    // the message is.
    let early = block_on(engine.undo(&engine.new_idempotency_key(), &token));
    assert!(
        matches!(&early, Err(EngineError::Conflict { detail }) if detail.contains("not been seen")),
        "{early:?}"
    );

    // The next sync finds UID 12. A generic server's copy has no
    // provider key, so it is filed under a new logical message; the
    // undo still finds it through the move's recorded receipt.
    let id = account.clone();
    let copy = block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute(
            "INSERT INTO logical_messages (account_id, created_at) VALUES (?1, 0)",
            [id.as_str()],
        )
        .unwrap();
        let message = tx.last_insert_rowid();
        tx.execute(
            "INSERT INTO occurrences (account_id, mailbox_id, uidvalidity, uid, message_id,
             state, first_seen_at, last_seen_at)
             VALUES (?1, ?2, 4100, 12, ?3, 'present', 0, 0)",
            (id.as_str(), archive, message),
        )
        .unwrap();
        Ok(tx.last_insert_rowid())
    }))
    .unwrap();
    block_on(engine.undo(&engine.new_idempotency_key(), &token)).expect("the undo is planned");
    let id = account.clone();
    let (target, args): (String, String) = engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .query_row(
                    "SELECT target_json, args_json FROM intents
                     WHERE account_id = ?1 AND origin = 'undo' AND op = 'move'",
                    [id.as_str()],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .unwrap())
        })
        .unwrap();
    assert_eq!(target, format!("{{\"v\":1,\"occurrence_ids\":[{copy}]}}"));
    let args: serde_json::Value = serde_json::from_str(&args).unwrap();
    assert_eq!(args["source_mailbox_id"], archive);
    assert_eq!(args["destination_mailbox_id"], inbox);
    shutdown_promptly(engine);
}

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

/// `move_intent_script`, but the connection drops as `command` files
/// the shared message into Archive: no `COPYUID` comes back, and the
/// next session finds the intent interrupted. That session's `UID
/// FETCH 7 UID` finds the source UID when `source_kept`.
fn interrupted_filing_script(command: &str, source_kept: bool) -> Script {
    let mut script = sync_script(Inbox::Listed);
    let profile = Profile::bridge();
    script.steps.push(profile.select_step("INBOX"));
    script.steps.extend(profile.identity_steps("INBOX"));
    script
        .steps
        .push(Step::on(Expect::command(command), vec![Reply::Drop]));
    let mut source = Vec::new();
    if source_kept {
        source.push(Reply::untagged("1 FETCH (UID 7)"));
    }
    source.push(Reply::ok("UID FETCH completed"));
    script
        .steps
        .push(Step::on(Expect::command("UID FETCH 7 UID"), source));
    script
}

/// Reconcile before retry (spec/04 step 4): a copy a dropped session
/// interrupted may have reached the server, and without its `COPYUID`
/// nothing proves where it went. The next session quarantines it
/// rather than copy the message a second time.
#[test]
fn an_interrupted_copy_without_its_receipt_is_quarantined_not_sent_again() {
    let scratch = ScratchDir::new("account-worker-copy-interrupted");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        interrupted_filing_script("UID COPY 7 Archive", true),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);
    let (occurrence, archive) = inbox_occurrence_and_archive(&engine, &account);
    block_on(engine.add_label(
        "copy-interrupted-1",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        archive,
    ))
    .expect("the copy is planned");

    eventually("the next session quarantines the copy", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, _)| state == "quarantined" && op == "copy")
    });
    assert_eq!(commands(&server, "UID COPY"), 1, "never sent again");
    let id = account.clone();
    let reason: Option<String> = engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .query_row(
                    "SELECT quarantine_reason FROM intents WHERE account_id = ?1 AND op = 'copy'",
                    [id.as_str()],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    assert_eq!(reason.as_deref(), Some("ambiguous_match"));
    shutdown_promptly(engine);
}

/// Reconcile before retry (spec/04 step 4): a move a dropped session
/// interrupted, whose source UID is gone, is done. The server ran it;
/// a second `UID MOVE` would only fail or move something else.
#[test]
fn an_interrupted_move_whose_source_uid_is_gone_is_done_without_a_second_move() {
    let scratch = ScratchDir::new("account-worker-move-interrupted");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        interrupted_filing_script("UID MOVE 7 Archive", false),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);
    let (occurrence, archive) = inbox_occurrence_and_archive(&engine, &account);
    block_on(engine.move_messages(
        "move-interrupted-1",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        archive,
    ))
    .expect("the move is planned");

    eventually("the next session finds the move done", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, _)| state == "done" && op == "move")
    });
    assert_eq!(commands(&server, "UID MOVE"), 1, "never sent again");
    shutdown_promptly(engine);
}

/// spec/04 step 4: a copy the server answered without `COPYUID` (no
/// UIDPLUS) proves nothing about where it went, so the next attempt
/// quarantines it rather than send `UID COPY` again.
#[test]
fn a_copy_answered_without_copyuid_is_quarantined_not_sent_again() {
    let scratch = ScratchDir::new("account-worker-copy-no-copyuid");
    let secrets = Arc::new(FakeSecrets::new());
    let profile = Profile::bridge();
    let mut script = sync_script(Inbox::Listed);
    script.steps.push(profile.select_step("INBOX"));
    script.steps.extend(profile.identity_steps("INBOX"));
    script.steps.extend([
        Step::on(
            Expect::command("UID COPY 7 Archive"),
            vec![Reply::ok("COPY completed")],
        ),
        // The same drain claims the intent again and selects INBOX anew.
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        ),
        profile.select_step("INBOX"),
    ]);
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        script,
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);
    let (occurrence, archive) = inbox_occurrence_and_archive(&engine, &account);
    block_on(engine.add_label(
        "copy-no-copyuid-1",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        archive,
    ))
    .expect("the copy is planned");

    eventually("the copy is quarantined", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, op, _)| state == "quarantined" && op == "copy")
    });
    assert_eq!(commands(&server, "UID COPY"), 1, "never sent again");
    shutdown_promptly(engine);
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
    assert_eq!(commands(&server, "UID STORE"), 0, "no session ran it");
    shutdown_promptly(engine);
}

#[test]
fn an_untrusted_certificate_stores_no_generic_account() {
    let scratch = ScratchDir::new("account-setup-imap");
    let secrets = Arc::new(FakeSecrets::new());
    // The fake serves its own test certificate, which the platform
    // verifier does not trust: setup must refuse it and store nothing
    // (spec/10 "Generic IMAP").
    let server = FakeImapServer::serve(vec![bridge_script(true)]).unwrap();
    let engine = open(&scratch, &secrets);

    let refused = block_on(engine.add_imap_account(
        "setup-imap-1",
        sb_resources::ImapAccountParams {
            display_name: "Work".to_owned(),
            host: "127.0.0.1".to_owned(),
            username: "owner@example.org".to_owned(),
            password: Secret::new(PASSWORD.as_bytes().to_vec()),
            imap_port: server.port(),
            imap_security: EndpointSecurity::Tls,
            identities: vec![BridgeIdentity {
                email: "owner@example.org".to_owned(),
                display_name: "Owner".to_owned(),
                is_default: true,
                sendable: IdentitySendable::Provisional,
            }],
        },
    ));
    assert!(
        matches!(&refused, Err(EngineError::InvalidInput { field, message })
            if field.as_str() == "certificate" && message.contains("does not trust")),
        "an untrusted certificate is refused by its field: {refused:?}"
    );
    let accounts: i64 = engine
        .resources()
        .read(|tx| {
            Ok(tx
                .query_row(
                    "SELECT COUNT(*) FROM accounts WHERE provider = 'generic_imap'",
                    [],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    assert_eq!(accounts, 0, "nothing was stored");
    shutdown_promptly(engine);
}

#[test]
fn a_rebuilt_server_resyncs_every_mailbox_and_opens_one_epoch_event() {
    let scratch = ScratchDir::new("account-worker-epoch");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        rebuilt_script(),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);
    // The pass resolves every mailbox and records the event once, at
    // its end: wait for both.
    eventually("the mailboxes resync", || {
        all_synced(&engine, &account) && !breaker_events(&engine, &account).is_empty()
    });

    // One event for the rebuild (spec/04 "Epoch changes" step 5), and
    // the message is one logical message again under the new epoch.
    let kinds: Vec<String> = engine
        .resources()
        .read({
            let account = account.clone();
            move |tx| {
                let mut statement = tx
                    .prepare("SELECT kind FROM breaker_events WHERE account_id = ?1")
                    .unwrap();
                let rows = statement
                    .query_map([account], |row| row.get(0))
                    .unwrap()
                    .map(Result::unwrap)
                    .collect();
                Ok(rows)
            }
        })
        .unwrap();
    assert_eq!(kinds, vec!["epoch_change".to_owned()]);
    assert_eq!(occurrences(&engine, &account).len(), MEMBERS.len());
    assert_eq!(messages(&engine, &account), (1, 1));
    shutdown_promptly(engine);
}

#[test]
fn a_message_bridge_materialized_late_is_backfilled_below_the_checkpoint() {
    let scratch = ScratchDir::new("account-worker-backfill");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Late),
        sync_script(Inbox::Listed),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    // INBOX checkpointed past UID 7 without it.
    let inbox = |engine: &Engine| {
        mailboxes(engine, &account)
            .into_iter()
            .find(|(name, _, _)| name == "INBOX")
            .unwrap()
    };
    assert_eq!(inbox(&engine).2, Some(8));
    assert_eq!(occurrences(&engine, &account).len(), MEMBERS.len() - 1);
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);

    eventually("the backfill", || {
        occurrences(&engine, &account).len() == MEMBERS.len()
    });
    assert_eq!(
        inbox(&engine),
        ("INBOX".to_owned(), "synced".to_owned(), Some(8))
    );
    assert_eq!(messages(&engine, &account), (1, 1));
    shutdown_promptly(engine);
}

#[test]
fn a_header_too_large_for_any_batch_never_stalls_its_mailbox() {
    let scratch = ScratchDir::new("account-worker-oversized");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Oversized)]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());

    // The batch of UIDs 7 and 8 is over budget: halved, 7 commits and
    // 8 alone is left out, while the checkpoint still moves past it.
    eventually("the first pass", || {
        mailboxes(&engine, &account)
            .iter()
            .any(|row| *row == ("INBOX".to_owned(), "backfilling".to_owned(), Some(9)))
    });
    eventually("the rest of the pass", || {
        mailboxes(&engine, &account)
            .iter()
            .filter(|(_, state, _)| state == "synced")
            .count()
            == SYNC_ORDER.len() - 1
    });
    let inbox: Vec<i64> = occurrences(&engine, &account)
        .into_iter()
        .filter(|row| row.0 == "INBOX")
        .map(|row| row.1)
        .collect();
    assert_eq!(inbox, [7]);
    assert_eq!(messages(&engine, &account), (1, 1));
    shutdown_promptly(engine);
}

#[test]
fn a_mailbox_bridge_refuses_is_left_out_while_the_rest_sync() {
    let scratch = ScratchDir::new("account-worker-refused-mailbox");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        // INBOX, the first mailbox a pass visits: every later session
        // then answers exactly as a fresh one.
        refusing_script(Inbox::Listed, Some("INBOX")),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());

    // The refusal ends the session; the worker reconnects at once and
    // its next pass leaves INBOX out instead of failing on it again.
    eventually("the rest of the pass", || {
        mailboxes(&engine, &account)
            .iter()
            .filter(|(_, state, _)| state == "synced")
            .count()
            == SYNC_ORDER.len() - 1
    });
    let inbox = mailboxes(&engine, &account)
        .into_iter()
        .find(|(name, _, _)| name == "INBOX")
        .unwrap();
    assert_eq!(inbox, ("INBOX".to_owned(), "new".to_owned(), None));
    assert_eq!(occurrences(&engine, &account).len(), MEMBERS.len() - 1);
    assert_eq!(state(&engine, &account), (AccountState::Active, None));
    // Counted once the worker is gone, so no later session races it.
    shutdown_promptly(engine);
    // The worker's sessions are the ones that LIST after the probe's;
    // the IDLE watcher's own session also selects INBOX, refused too.
    let received = server.received();
    let worker_sessions: Vec<usize> = received
        .iter()
        .filter(|command| command.conn > 0 && command.line.contains(" LIST "))
        .map(|command| command.conn)
        .collect();
    let inbox_selections = received
        .iter()
        .filter(|command| {
            worker_sessions.contains(&command.conn) && command.line.ends_with("EXAMINE INBOX")
        })
        .count();
    assert_eq!(worker_sessions.len(), 2, "the refused session and the next");
    assert_eq!(inbox_selections, 1, "never asked again");
}

#[test]
fn an_idle_hint_wakes_an_inbox_pass() {
    let scratch = ScratchDir::new("account-worker-idle");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![bridge_script(true), hinting_script()]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());

    eventually("the hinted message", || {
        occurrences(&engine, &account)
            .iter()
            .filter(|row| row.0 == "INBOX")
            .count()
            == 2
    });
    // The watcher idled on its own session; the hint woke INBOX alone
    // (one LIST, one more INBOX selection).
    assert!(commands(&server, "IDLE") >= 1);
    assert_eq!(commands(&server, "LIST"), 2, "the probe's and the pass's");
    let (logical, _) = messages(&engine, &account);
    assert_eq!(logical, 2);
    shutdown_promptly(engine);
}

#[test]
fn shutdown_interrupts_a_pass_waiting_on_the_server() {
    let scratch = ScratchDir::new("account-worker-stall");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Stalled)]).unwrap();
    let engine = open(&scratch, &secrets);
    let _account = add(&engine, server.port());

    eventually("the stalled fetch", || commands(&server, "UID FETCH") >= 1);

    shutdown_promptly(engine);
}

#[test]
fn a_refused_login_pauses_the_account_and_ends_the_worker() {
    let scratch = ScratchDir::new("account-worker-login");
    let secrets = Arc::new(FakeSecrets::new());
    // The probe logs in; every later connection is refused.
    let server = FakeImapServer::serve(vec![bridge_script(true), bridge_script(false)]).unwrap();
    let engine = open(&scratch, &secrets);

    let account = add(&engine, server.port());

    eventually("the login pause", || {
        state(&engine, &account).1.as_deref()
            == Some("Bridge password changed or account signed out in Bridge")
    });
    eventually("the worker ends", || {
        !engine.account_jobs().running(&account)
    });
    shutdown_promptly(engine);
}

#[test]
fn a_changed_certificate_pauses_the_account() {
    let scratch = ScratchDir::new("account-worker-pin");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first worker logs in", || logins(&server) >= 2);
    // Bridge reinstalled: its certificate no longer matches the pin.
    let id = account.clone();
    block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute(
            "UPDATE imap_endpoints SET trusted_cert_sha256 = ?2 WHERE account_id = ?1",
            [id.as_str(), &"cd".repeat(32)],
        )
        .unwrap();
        Ok(())
    }))
    .unwrap();
    shutdown_promptly(engine);

    let engine = open(&scratch, &secrets);

    eventually("the certificate pause", || {
        state(&engine, &account).1.as_deref() == Some("Bridge's certificate changed")
    });
    eventually("the worker ends", || {
        !engine.account_jobs().running(&account)
    });
    shutdown_promptly(engine);
}

#[test]
fn bridge_not_running_shows_while_retries_continue_and_shutdown_still_stops() {
    let scratch = ScratchDir::new("account-worker-refused");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first worker logs in", || logins(&server) >= 2);
    shutdown_promptly(engine);
    // Bridge quits: nothing listens on its port any more.
    drop(server);

    let engine = open(&scratch, &secrets);

    eventually("the not-running pause", || {
        state(&engine, &account).1.as_deref() == Some("Bridge isn't running")
    });
    assert!(
        engine.account_jobs().running(&account),
        "the worker keeps retrying"
    );
    shutdown_promptly(engine);
}

/// Bridge accepts every login, then drops the connection at the pass's
/// first command: sessions that never complete a pass.
fn failing_session_script() -> Script {
    let profile = Profile::bridge();
    let mut steps = login_steps(&profile, true);
    steps.push(Step::on(Expect::command("LIST"), vec![Reply::Drop]));
    Script::new(steps).implicit_tls()
}

/// A session that fails before completing a pass doesn't reset the
/// backoff: the waits between its reconnects keep growing (1 s and
/// 1 s, then 2 s and 1 s) rather than restarting at 1 s forever. Load
/// only lengthens the waits, so the lower bound holds on a busy host.
#[test]
fn the_session_backoff_doubles_to_its_ceiling_and_a_completed_pass_resets_it() {
    let mut backoff = super::SessionBackoff::new();
    let waits: Vec<u64> = (0..10)
        .map(|_| backoff.after_failure(false).as_secs())
        .collect();
    assert_eq!(waits, [1, 2, 4, 8, 16, 32, 64, 128, 256, 300]);
    assert_eq!(backoff.after_failure(true), Duration::ZERO);
    assert_eq!(backoff.after_failure(false), Duration::from_secs(1));
    // A session that proved the account before a refusal resets it too.
    backoff.after_failure(false);
    backoff.proven();
    assert_eq!(backoff.after_failure(false), Duration::from_secs(1));
}

#[test]
fn sessions_that_never_complete_a_pass_back_off() {
    let scratch = ScratchDir::new("account-worker-unproven");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), failing_session_script()]).unwrap();
    let engine = open(&scratch, &secrets);
    add(&engine, server.port());

    // The probe's login is the first; the worker's are the rest.
    let mut seen = Vec::new();
    let deadline = Instant::now() + DEADLINE;
    while seen.len() < 3 && Instant::now() < deadline {
        if logins(&server) > seen.len() + 1 {
            seen.push(Instant::now());
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(seen.len(), 3, "three worker logins");
    let spread = seen[2] - seen[0];
    assert!(
        spread >= Duration::from_millis(4_500),
        "three failed sessions within {spread:?}: the backoff restarted"
    );
    shutdown_promptly(engine);
}

#[test]
fn a_missing_credential_pauses_the_account_for_its_credential() {
    let scratch = ScratchDir::new("account-worker-secret");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first worker logs in", || logins(&server) >= 2);
    shutdown_promptly(engine);
    secrets
        .delete(&format!("account/{account}/bridge-password"))
        .unwrap();

    let engine = open(&scratch, &secrets);

    eventually("the credential pause", || {
        state(&engine, &account).1.as_deref() == Some("the credential is not yet stored")
    });
    eventually("the worker ends", || {
        !engine.account_jobs().running(&account)
    });
    shutdown_promptly(engine);
}

/// A worker asked for an account that no longer syncs (a replayed
/// setup, a pause that raced the start) ends without a session.
#[test]
fn a_paused_account_gets_no_session() {
    let server = FakeImapServer::serve(vec![bridge_script(true)]).unwrap();
    let secrets = Arc::new(FakeSecrets::new());
    let scratch = ScratchDir::new("account-worker-paused");
    let engine = open(&scratch, &secrets);
    let account_id = add(&engine, server.port());
    let id = account_id.clone();
    block_on(engine.resources().write(WritePriority::User, move |tx| {
        tx.execute(
            "UPDATE accounts SET state = 'paused' WHERE account_id = ?1",
            [&id],
        )
        .map(drop)
        .map_err(|error| sb_resources::StoreError::internal(error.to_string()))
    }))
    .unwrap();
    shutdown_promptly(engine);

    // The reopened engine schedules no worker for the paused account;
    // asking for one directly opens no session either.
    let engine = open(&scratch, &secrets);
    let sessions = |server: &FakeImapServer| {
        let mut conns: Vec<usize> = server.received().iter().map(|c| c.conn).collect();
        conns.dedup();
        conns.len()
    };
    let before = sessions(&server);
    engine.start_account(account_id.clone());
    eventually("the worker ends", || {
        !engine.account_jobs().running(&account_id)
    });
    assert_eq!(sessions(&server), before, "no new session");
    shutdown_promptly(engine);
}

/// An integrity finding stops remote effects (spec/03 "Integrity"):
/// the account's worker ends, no other starts while the engine runs,
/// and the latched store's next open starts none either.
#[test]
fn an_integrity_finding_ends_the_worker_and_no_other_starts() {
    let scratch = ScratchDir::new("account-worker-finding");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);
    let earlier = logins(&server);
    damage_an_index(&scratch.path().join("store").join("state.sqlite"));
    let engine = open(&scratch, &secrets);
    eventually("this engine's worker logs in", || logins(&server) > earlier);
    assert!(engine.account_jobs().running(&account));

    let found = engine
        .resources()
        .check_integrity(&AtomicBool::new(false))
        .unwrap();
    assert!(matches!(found, IntegrityCheck::Finding(_)), "{found:?}");

    eventually("the worker ends", || {
        !engine.account_jobs().running(&account)
    });
    // Workers are counted where they are let start, not by the
    // server's logins: the IDLE watcher's own login may still be on
    // its way when the worker ends.
    let jobs = Arc::clone(engine.account_jobs());
    let started = jobs.starts();
    engine.start_account(account.clone());
    engine.schedule_accounts();
    // The account is as stored: nothing recorded a pause for it.
    assert_eq!(state(&engine, &account).0, AccountState::Active);
    // Shutdown waits for the listing `schedule_accounts` started.
    shutdown_promptly(engine);
    assert_eq!(jobs.starts(), started);

    let engine = open(&scratch, &secrets);
    assert!(engine.read_only());
    let jobs = Arc::clone(engine.account_jobs());
    shutdown_promptly(engine);
    assert_eq!(jobs.starts(), 0);
}

/// Two pauses waiting at once each end when their own worker does: one
/// worker's end must not be spent waking the other account's waiter.
#[test]
fn concurrent_stops_each_end_with_their_own_worker() {
    use crate::account_sync::AccountJobs;

    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .unwrap();
    runtime.block_on(async {
        let jobs = Arc::new(AccountJobs::default());
        let (first, second) = ("acct-first", "acct-second");
        let _first_stop = jobs.claim(first).unwrap();
        let _second_stop = jobs.claim(second).unwrap();

        // The second account's pause waits first, so it is ahead of
        // the first's in the wake queue.
        let waiting_second = tokio::spawn({
            let jobs = Arc::clone(&jobs);
            async move { jobs.stop_account(second).await }
        });
        tokio::task::yield_now().await;
        let waiting_first = tokio::spawn({
            let jobs = Arc::clone(&jobs);
            async move { jobs.stop_account(first).await }
        });
        tokio::task::yield_now().await;

        jobs.release(first);
        tokio::time::timeout(Duration::from_secs(5), waiting_first)
            .await
            .expect("the first account's pause ends with its worker")
            .unwrap();
        assert!(
            !waiting_second.is_finished(),
            "the second worker still runs"
        );

        jobs.release(second);
        tokio::time::timeout(Duration::from_secs(5), waiting_second)
            .await
            .expect("the second account's pause ends with its worker")
            .unwrap();
    });
}

/// A retried failure's condition follows what failed (spec/04's
/// table): any I/O failure, a timeout included, is offline; a server
/// that answered with something unusable is not answering.
#[test]
fn a_retried_failure_shows_offline_for_io_and_not_answering_otherwise() {
    use std::io::ErrorKind;

    use sb_resources::ImapError;

    use crate::account_health::LiveCondition;

    for kind in [
        ErrorKind::ConnectionRefused,
        ErrorKind::TimedOut,
        ErrorKind::ConnectionReset,
        ErrorKind::NetworkUnreachable,
    ] {
        let cause = ImapError::Io {
            kind,
            message: "synthetic".to_owned(),
        };
        assert_eq!(
            super::reconnect_condition(&cause, 7),
            LiveCondition::Offline { next_retry_ms: 7 },
            "{kind:?}"
        );
    }
    assert_eq!(
        super::reconnect_condition(&ImapError::Malformed, 7),
        LiveCondition::NotAnswering { next_retry_ms: 7 }
    );
}

/// A failure the transport won't retry names its pause, so the account
/// shows why it stopped: a generic server's untrusted certificate is
/// not a silent restart. A protocol fault names none and restarts.
#[test]
fn unretried_failures_name_their_pause() {
    use sb_resources::{CertificateProblem, ConnectionPause, ImapError};

    assert_eq!(
        super::connection_pause(&ImapError::CertificateRejected {
            problem: CertificateProblem::Expired,
        }),
        Some(ConnectionPause::CertificateUntrusted)
    );
    assert_eq!(
        super::connection_pause(&ImapError::LoginRefused),
        Some(ConnectionPause::LoginRejected)
    );
    assert_eq!(super::connection_pause(&ImapError::Malformed), None);
}

/// Get New Mail wakes every resting worker at once, then not again for
/// `CHECK_INTERVAL_MS`, so a held key can't stream polls at a server
/// (spec/07 `check_for_new_mail`). A local change's wake is never held.
#[test]
fn get_new_mail_wakes_the_workers_at_most_once_per_interval() {
    use crate::account_sync::{AccountJobs, CHECK_INTERVAL_MS};

    let jobs = AccountJobs::default();
    let mut poll = jobs.poll_signal();
    let mut woken = || {
        let changed = poll.has_changed().unwrap();
        poll.borrow_and_update();
        changed
    };

    assert!(jobs.check_for_new_mail(10_000));
    assert!(woken(), "the first check wakes the workers");
    assert!(!jobs.check_for_new_mail(10_000 + CHECK_INTERVAL_MS - 1));
    assert!(!woken(), "a repeat inside the interval changes nothing");
    jobs.wake();
    assert!(woken(), "a local change still wakes them");
    assert!(jobs.check_for_new_mail(10_000 + CHECK_INTERVAL_MS));
    assert!(woken(), "the interval is over");
    assert!(!jobs.check_for_new_mail(10_000 + CHECK_INTERVAL_MS - 2));
    assert!(
        !woken(),
        "a press that lost the race for the lock is held too"
    );
    assert!(jobs.check_for_new_mail(0));
    assert!(woken(), "a clock that moved back holds nothing");
}

/// The woken worker's INBOX pass alone: `woken_flag_script` without a
/// change to store.
const FLAG_SWEEP: &str = "UID FETCH 1:* (UID FLAGS)";

fn woken_pass_script() -> Script {
    let mut script = sync_script(Inbox::Listed);
    let profile = Profile::bridge();
    let mut sweep = profile.fetch_flags_step("INBOX");
    sweep.expect = Expect::command(FLAG_SWEEP);
    script.steps.extend([
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        ),
        profile.examine_step("INBOX"),
        profile.uid_search_step("INBOX"),
        sweep,
    ]);
    script
}

/// spec/07 `check_for_new_mail` on an IMAP account: Get New Mail wakes
/// a worker resting under an IDLE that never hints, and it runs an
/// INBOX pass at once instead of at its next full pass, a quarter of an
/// hour away. The account is a Bridge one, as in the other worker
/// tests; the wake sits in the session loop both IMAP policies share.
#[test]
fn get_new_mail_runs_an_inbox_pass_on_a_resting_imap_worker() {
    let scratch = ScratchDir::new("account-worker-get-new-mail");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![bridge_script(true), woken_pass_script()]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    eventually("the body and the idle", || {
        acquired(&engine, &account) == 1 && commands(&server, "IDLE") >= 1
    });
    std::thread::sleep(Duration::from_millis(300));
    let examined = commands(&server, "EXAMINE");
    let fetched = commands(&server, FLAG_SWEEP);

    engine.check_for_new_mail();

    // The pass ends with its flag sweep, so every command it sent has
    // been checked against the script.
    eventually("the woken worker's INBOX pass", || {
        commands(&server, "EXAMINE") > examined && commands(&server, FLAG_SWEEP) > fetched
    });
    assert_eq!(server.unexpected_count(), 0);
    shutdown_promptly(engine);
}
