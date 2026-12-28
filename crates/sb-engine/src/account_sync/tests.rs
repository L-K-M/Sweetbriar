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

mod recovery;

const PASSWORD: &str = "bridge-worker-secret-5E1B";
/// Only a failing test waits this long, so a busy machine can have it.
const DEADLINE: Duration = Duration::from_secs(60);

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
     REFERENCES LIST-ID CONTENT-TYPE DELIVERED-TO X-ORIGINAL-TO AUTO-SUBMITTED \
     X-AUTOREPLY X-AUTORESPOND PRECEDENCE X-PM-INTERNAL-ID";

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
        "UID FETCH 7:8 (UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS ({})])",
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
                "UID FETCH 7:8 (UID FLAGS INTERNALDATE RFC822.SIZE \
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
    // mailbox holds its lowest occurrence. A generic account doesn't know
    // that the copies are one message, so it fetches each.
    steps.extend(body_steps(&profile, "INBOX"));
    for (mailbox, ..) in MEMBERS.into_iter().filter(|member| member.0 != "INBOX") {
        steps.extend(body_steps(&profile, mailbox));
    }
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
                    "SELECT m.remote_name, o.uid, o.f_seen, o.f_flagged,
                            coalesce(l.provider_key, '')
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

/// The two kinds of IMAP account, for the cases both must pass.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    Bridge,
    Generic,
}

impl Kind {
    fn open(self, scratch: &ScratchDir, secrets: &Arc<FakeSecrets>) -> Engine {
        match self {
            Self::Bridge => open(scratch, secrets),
            Self::Generic => open_generic(scratch, secrets),
        }
    }

    fn add(self, engine: &Engine, port: u16) -> String {
        match self {
            Self::Bridge => add(engine, port),
            Self::Generic => add_generic(engine, port),
        }
    }

    /// The shared message's identity, which only Bridge states.
    fn provider_key(self) -> &'static str {
        match self {
            Self::Bridge => PROVIDER_KEY,
            Self::Generic => "",
        }
    }

    /// What a change to INBOX's message checks before it touches it: that
    /// the UID still names the same message, or, where nothing states
    /// that, that it is still there.
    fn target_steps(self) -> Vec<Step> {
        match self {
            Self::Bridge => Profile::bridge().identity_steps("INBOX"),
            Self::Generic => vec![Step::on(
                Expect::command("UID FETCH 7 UID"),
                vec![
                    Reply::untagged("1 FETCH (UID 7)"),
                    Reply::ok("UID FETCH completed"),
                ],
            )],
        }
    }

    /// How many logical messages `copies` of one message make: only
    /// Bridge says that they are one (spec/04 "Generic IMAP policy").
    fn stored(self, copies: usize) -> i64 {
        match self {
            Self::Bridge => 1,
            Self::Generic => i64::try_from(copies).unwrap(),
        }
    }
}

/// What every account proves, run for each kind of IMAP account (spec/11
/// "Account conformance").
macro_rules! each_kind {
    ($($case:ident),* $(,)?) => {
        mod bridge {
            $(#[test] fn $case() { super::$case(super::Kind::Bridge); })*
        }
        mod generic {
            $(#[test] fn $case() { super::$case(super::Kind::Generic); })*
        }
    };
}

each_kind!(
    a_first_pass_stores_every_copy_once,
    a_restarted_worker_resumes_from_its_checkpoints_without_duplicates,
    a_later_pass_converges_the_flags_the_server_changed,
    a_message_that_left_inbox_is_withheld_then_gone,
    a_planned_flag_change_reaches_the_server_once_and_is_confirmed,
    a_planned_move_reaches_the_server_once_and_the_source_uid_is_gone,
    a_filed_message_shows_in_its_new_mailbox_at_once,
    a_refused_body_holds_back_no_other,
);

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

/// The state of each occurrence INBOX ever had.
fn inbox_states(engine: &Engine, account: &str) -> Vec<String> {
    let account = account.to_owned();
    engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .prepare(
                    "SELECT o.state FROM occurrences o
                     JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                     WHERE o.account_id = ?1 AND m.remote_name = 'INBOX'",
                )
                .unwrap()
                .query_map([account], |row| row.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect())
        })
        .unwrap()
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

fn a_first_pass_stores_every_copy_once(kind: Kind) {
    let scratch = ScratchDir::new("account-worker-pass");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = kind.open(&scratch, &secrets);

    let account = kind.add(&engine, server.port());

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
    // Five memberships: one logical message by Bridge's X-Pm-Internal-Id,
    // its headers stored once; on another server each is its own.
    let expected: Vec<(String, i64, bool, bool, String)> = MEMBERS
        .map(|(mailbox, uid, seen, flagged)| {
            (
                mailbox.to_owned(),
                uid,
                seen,
                flagged,
                kind.provider_key().to_owned(),
            )
        })
        .into();
    assert_eq!(occurrences(&engine, &account), expected);
    let stored = kind.stored(MEMBERS.len());
    assert_eq!(messages(&engine, &account), (stored, stored));
    assert_eq!(server.unexpected_count(), 0);
    shutdown_promptly(engine);
}

fn a_restarted_worker_resumes_from_its_checkpoints_without_duplicates(kind: Kind) {
    let scratch = ScratchDir::new("account-worker-resume");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = kind.open(&scratch, &secrets);
    let account = kind.add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = kind.open(&scratch, &secrets);

    eventually("the second pass", || {
        commands(&server, "UID SEARCH") >= 2 * SYNC_ORDER.len()
    });
    // Nothing new: no second copy of anything, and (counted once the
    // worker is gone, so no later pass races the count) no header
    // fetch: the second pass only swept flags.
    assert_eq!(occurrences(&engine, &account).len(), MEMBERS.len());
    let stored = kind.stored(MEMBERS.len());
    assert_eq!(messages(&engine, &account), (stored, stored));
    assert!(all_synced(&engine, &account));
    shutdown_promptly(engine);
    assert_eq!(header_fetches(&server), MEMBERS.len());
}

/// `script` on a server that doesn't advertise UNSELECT: it is left with
/// an EXAMINE of the mailbox that comes next.
fn without_unselect(mut script: Script) -> Script {
    for index in 0..script.steps.len() {
        if format!("{:?}", script.steps[index].expect).contains("UNSELECT") {
            script.steps[index] = script.steps[index + 1].clone();
        }
        for reply in &mut script.steps[index].send {
            if let Reply::Untagged(text) = reply
                && text.starts_with("CAPABILITY")
            {
                *text = text.replace(" UNSELECT", "");
            }
        }
    }
    script
}

#[test]
fn a_server_without_unselect_syncs_every_mailbox() {
    let scratch = ScratchDir::new("account-worker-no-unselect");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        without_unselect(sync_script(Inbox::Listed)),
        without_unselect(sync_script(Inbox::Listed)),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());

    eventually("the first pass", || all_synced(&engine, &account));

    assert_eq!(occurrences(&engine, &account).len(), MEMBERS.len());
    assert_eq!(commands(&server, "UNSELECT"), 0);
    assert_eq!(server.unexpected_count(), 0);
    shutdown_promptly(engine);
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

fn a_later_pass_converges_the_flags_the_server_changed(kind: Kind) {
    let scratch = ScratchDir::new("account-worker-flags");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        flags_changed_script(),
    ])
    .unwrap();
    let engine = kind.open(&scratch, &secrets);
    let account = kind.add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let engine = kind.open(&scratch, &secrets);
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
    let stored = kind.stored(MEMBERS.len());
    assert_eq!(messages(&engine, &account), (stored, stored));
    shutdown_promptly(engine);
}

/// An INBOX pass that finds no message left.
fn emptied_inbox() -> Vec<Step> {
    vec![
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
    ]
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
            steps.extend(emptied_inbox());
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

fn a_message_that_left_inbox_is_withheld_then_gone(kind: Kind) {
    let scratch = ScratchDir::new("account-worker-inventory");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        inbox_emptied_script(),
        inbox_emptied_script(),
    ])
    .unwrap();
    let engine = kind.open(&scratch, &secrets);
    let account = kind.add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    // One complete inventory without the UID only withholds it.
    let engine = kind.open(&scratch, &secrets);
    eventually("INBOX's occurrence is withheld", || {
        occurrences(&engine, &account)
            .iter()
            .all(|(mailbox, ..)| mailbox != "INBOX")
    });
    assert!(breaker_events(&engine, &account).is_empty());
    shutdown_promptly(engine);

    // The second one decides it. Bridge says that the message is still
    // present in the other mailboxes, so it left INBOX (spec/04's
    // single-folder move). A generic account can't tell, but one message
    // is too few to ask about, even though INBOX is now empty.
    let engine = kind.open(&scratch, &secrets);
    eventually("the second inventory decides", || {
        inbox_states(&engine, &account) == ["vanished"]
    });
    assert!(breaker_events(&engine, &account).is_empty());
    assert_eq!(occurrences(&engine, &account).len(), MEMBERS.len() - 1);
    let stored = kind.stored(MEMBERS.len());
    assert_eq!(messages(&engine, &account), (stored, stored));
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

/// Mail synced while the indexer is parked is indexed within the session
/// (spec/06 "Index maintenance"): no restart, import or rebuild needed.
#[test]
fn synced_mail_wakes_the_parked_indexer() {
    let scratch = ScratchDir::new("account-worker-index");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![bridge_script(true), body_script()]).unwrap();
    let engine = open(&scratch, &secrets);
    eventually("the indexer parks", || engine.indexer().waiting());

    let account = add(&engine, server.port());

    eventually("the body is acquired", || acquired(&engine, &account) == 1);
    eventually("the body is indexed", || {
        engine
            .resources()
            .read(|tx| {
                Ok(tx
                    .query_row(
                        "SELECT NOT EXISTS (SELECT 1 FROM d_index_queue)
                           AND EXISTS (SELECT 1 FROM d_search_docs)",
                        [],
                        |row| row.get(0),
                    )
                    .unwrap())
            })
            .unwrap()
    });
    shutdown_promptly(engine);
}

/// A session that runs a pass and then the account's intents: the
/// shared message is marked unread (spec/04 "Intents and the mutation
/// matrix").
fn flag_intent_script(kind: Kind) -> Script {
    let profile = Profile::bridge();
    flag_change_script(
        kind,
        vec![
            profile.store_flag_step("INBOX", "\\Seen", false),
            profile.confirm_flags_step("INBOX", ""),
        ],
    )
}

/// [`woken_script`] for a change to the \Seen flag of INBOX's message.
fn flag_change_script(kind: Kind, intent: Vec<Step>) -> Script {
    let profile = Profile::bridge();
    let mut inbox = vec![
        profile.examine_step("INBOX"),
        profile.uid_search_step("INBOX"),
        profile.fetch_flags_step("INBOX"),
    ];
    // The change stands on the server.
    inbox[2].send[0] = Reply::untagged("1 FETCH (UID 7 FLAGS ())");
    woken_script(kind, intent, inbox)
}

/// A session that runs a pass, rests under an IDLE that never hints
/// (until the next full pass, a quarter of an hour away), and is then
/// woken by a local change to INBOX's message: its `intent` steps, then
/// the INBOX pass that follows a wake.
fn woken_script(kind: Kind, intent: Vec<Step>, inbox_pass: Vec<Step>) -> Script {
    let mut script = sync_script(Inbox::Listed);
    let profile = Profile::bridge();
    let unselect = || {
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        )
    };
    script
        .steps
        .extend([unselect(), profile.select_step("INBOX")]);
    script.steps.extend(kind.target_steps());
    script.steps.extend(intent);
    script.steps.push(unselect());
    script.steps.extend(inbox_pass);
    script
}

/// Wait until the engine's worker rests: its watcher idles, which it
/// starts after the first pass.
fn rests(server: &FakeImapServer, idles_before: usize) {
    eventually("the worker rests", || {
        commands(server, "IDLE") > idles_before
    });
    std::thread::sleep(Duration::from_millis(300));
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

fn a_planned_flag_change_reaches_the_server_once_and_is_confirmed(kind: Kind) {
    let scratch = ScratchDir::new("account-worker-flag-intent");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        flag_intent_script(kind),
    ])
    .unwrap();
    let engine = kind.open(&scratch, &secrets);
    let account = kind.add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let idles = commands(&server, "IDLE");
    let engine = kind.open(&scratch, &secrets);
    rests(&server, idles);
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

/// spec/04-sync-imap "Pace": a local change wakes a worker that rests
/// while IDLE runs, as it wakes a Proton worker, rather than reaching
/// the server at the next full pass. Opening an unfetched body takes
/// the same wake.
#[test]
fn a_local_change_wakes_a_worker_resting_under_idle() {
    let scratch = ScratchDir::new("account-worker-wake");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), flag_intent_script(Kind::Bridge)]).unwrap();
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

/// The state and attempts of a flag change the server answers with
/// `refusal`, once the worker has settled it.
fn refused_flag_change(name: &str, refusal: &str, settled: &str) -> (String, i64) {
    let scratch = ScratchDir::new(name);
    let secrets = Arc::new(FakeSecrets::new());
    let script = flag_change_script(
        Kind::Bridge,
        vec![Step::on(
            Expect::command("UID STORE"),
            vec![Reply::TaggedNo(refusal.to_owned())],
        )],
    );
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

    let idles = commands(&server, "IDLE");
    let engine = open(&scratch, &secrets);
    rests(&server, idles);
    let id = account.clone();
    let occurrence: i64 = engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .query_row(
                    "SELECT o.occurrence_id FROM occurrences o
                     JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                     WHERE o.account_id = ?1 AND m.remote_name = 'INBOX' AND o.uid = 7",
                    [id],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    block_on(engine.set_flags(
        "refused-flag-1",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        Vec::new(),
        vec!["\\Seen".to_owned()],
    ))
    .expect("the flag change is planned");
    eventually("the refusal is recorded", || {
        intents(&engine, &account)
            .iter()
            .any(|(state, _, attempts)| state == settled && (*attempts > 0 || state == "parked"))
    });
    let (state, _, attempts) = intents(&engine, &account).remove(0);
    assert_eq!(commands(&server, "UID STORE"), 1);
    shutdown_promptly(engine);
    (state, attempts)
}

/// A busy server's NO says nothing about the next attempt; only a
/// response code that names a lasting refusal parks the change at once.
#[test]
fn a_refused_flag_change_waits_unless_the_refusal_lasts() {
    assert_eq!(
        refused_flag_change(
            "account-worker-busy",
            "[INUSE] mailbox is locked",
            "pending"
        ),
        ("pending".to_owned(), 1)
    );
    assert_eq!(
        refused_flag_change("account-worker-refused", "[NOPERM] read-only", "parked").0,
        "parked"
    );
}

/// A session that runs a pass and then files the shared message into
/// Archive with `UID MOVE` (spec/04 "Generic IMAP policy"). The look that
/// follows finds no other mailbox changed.
fn move_intent_script(kind: Kind) -> Script {
    let profile = Profile::bridge();
    let mut script = woken_script(
        kind,
        vec![
            Step::on(
                Expect::command("UID MOVE 7 Archive"),
                vec![
                    Reply::untagged("OK [COPYUID 4100 7 12] Moved UIDs."),
                    Reply::ok("MOVE completed"),
                ],
            ),
            // The receipt names Archive UID 12: prove it before the move
            // completes, then return to the source to see UID 7 gone.
            Step::on(
                Expect::command("UNSELECT"),
                vec![Reply::ok("UNSELECT completed")],
            ),
            Step::on(
                Expect::command("EXAMINE Archive"),
                vec![
                    Reply::untagged("FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)"),
                    Reply::untagged("1 EXISTS"),
                    Reply::untagged("0 RECENT"),
                    Reply::untagged("OK [UIDVALIDITY 4100] UIDs valid"),
                    Reply::untagged("OK [UIDNEXT 13] Predicted next UID"),
                    Reply::ok("[READ-ONLY] EXAMINE completed"),
                ],
            ),
            match kind {
                Kind::Bridge => recovery::archive_identifiers(&[PROVIDER_KEY]),
                Kind::Generic => Step::on(
                    Expect::command("UID FETCH 12 UID"),
                    vec![
                        Reply::untagged("1 FETCH (UID 12)"),
                        Reply::ok("UID FETCH completed"),
                    ],
                ),
            },
            Step::on(
                Expect::command("UNSELECT"),
                vec![Reply::ok("UNSELECT completed")],
            ),
            profile.select_step("INBOX"),
            // The source UID is gone: no FETCH row answers.
            Step::on(
                Expect::command("UID FETCH 7 UID"),
                vec![Reply::ok("UID FETCH completed")],
            ),
        ],
        emptied_inbox(),
    );
    if kind == Kind::Bridge {
        script.steps.push(profile.status_step("Archive"));
    }
    script.steps.push(Step::on(
        Expect::command("UNSELECT"),
        vec![Reply::ok("UNSELECT completed")],
    ));
    script.steps.extend(emptied_inbox());
    script.steps.extend(
        SYNC_ORDER[1..]
            .iter()
            .map(|mailbox| profile.status_step(mailbox)),
    );
    script
}

/// [`move_intent_script`], but the look finds Archive changed, and
/// Archive's pass the message at UID 12. Spam's STATUS is refused.
fn look_after_move_script(kind: Kind) -> Script {
    let mut script = move_intent_script(kind);
    let statuses = script.steps.len() - (SYNC_ORDER.len() - 1);
    let status = |mailbox: &str| {
        let place = SYNC_ORDER[1..].iter().position(|name| *name == mailbox);
        statuses + place.unwrap()
    };
    script.steps[status("Archive")].send[0] =
        Reply::untagged("STATUS Archive (MESSAGES 1 UIDNEXT 13 UIDVALIDITY 4100 UNSEEN 0)");
    script.steps[status("Spam")].send = vec![Reply::TaggedNo("not now".to_owned())];
    let examine_archive = || {
        Step::on(
            Expect::command("EXAMINE Archive"),
            vec![
                Reply::untagged("FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)"),
                Reply::untagged("1 EXISTS"),
                Reply::untagged("0 RECENT"),
                Reply::untagged("OK [UIDVALIDITY 4100] UIDs valid"),
                Reply::untagged("OK [UIDNEXT 13] Predicted next UID"),
                Reply::ok("[READ-ONLY] EXAMINE completed"),
            ],
        )
    };
    let archived = format!(
        "1 FETCH (UID 12 FLAGS (\\Seen) INTERNALDATE \"02-Nov-2026 09:15:02 +0000\" \
         RFC822.SIZE 2048 BODY[HEADER.FIELDS ({HEADER_FIELDS})]"
    );
    script.steps.extend([
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        ),
        examine_archive(),
        Step::on(
            Expect::command("UID SEARCH ALL"),
            vec![
                Reply::untagged("SEARCH 12"),
                Reply::ok("UID SEARCH completed"),
            ],
        ),
        Step::on(
            Expect::command("UID FETCH"),
            vec![
                Reply::untagged("1 FETCH (UID 12 FLAGS (\\Seen))"),
                Reply::ok("UID FETCH completed"),
            ],
        ),
        Step::on(
            Expect::command("UID FETCH 12"),
            vec![
                Reply::UntaggedLiteral {
                    head: archived,
                    bytes: format!(
                        "Subject: Re: boarding pass\r\nMessage-ID: <msg-7@example.org>\r\n\
                         X-Pm-Internal-Id: {PROVIDER_KEY}\r\n\r\n"
                    )
                    .into_bytes(),
                    tail: ")".to_owned(),
                },
                Reply::ok("UID FETCH completed"),
            ],
        ),
    ]);
    script
}

/// Move INBOX's message to Archive, as the user does.
fn file_to_archive(engine: &Engine, account: &str) {
    let (occurrence, archive) = {
        let account = account.to_owned();
        engine
            .resources()
            .read(move |tx| {
                let one = |sql: &str| {
                    tx.query_row(sql, [account.as_str()], |row| row.get::<_, i64>(0))
                        .unwrap()
                };
                Ok((
                    one("SELECT o.occurrence_id FROM occurrences o
                         JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                         WHERE o.account_id = ?1 AND m.remote_name = 'INBOX'"),
                    one("SELECT mailbox_id FROM mailboxes
                         WHERE account_id = ?1 AND remote_name = 'Archive'"),
                ))
            })
            .unwrap()
    };
    block_on(engine.move_messages(
        "look-after-move",
        crate::MessageSelection::OccurrenceIds(vec![occurrence]),
        archive,
    ))
    .expect("the move is planned");
}

/// The full pass is up to a quarter of an hour away; the user sees a
/// message they filed in its new mailbox before that (spec/04 step 5).
fn a_filed_message_shows_in_its_new_mailbox_at_once(kind: Kind) {
    let scratch = ScratchDir::new("account-worker-look-after-move");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        look_after_move_script(kind),
    ])
    .unwrap();
    let engine = kind.open(&scratch, &secrets);
    let account = kind.add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let idles = commands(&server, "IDLE");
    let engine = kind.open(&scratch, &secrets);
    rests(&server, idles);
    let before = server.received().len();
    file_to_archive(&engine, &account);

    // The look asks for a mailbox's STATUS and reads it before it asks for
    // the next one's. The move's own answer may already have put the
    // message in Archive, so only the last STATUS says the look is over.
    // Bridge also asked for Archive's UIDNEXT before sending MOVE.
    let checkpoints = usize::from(kind == Kind::Bridge);
    eventually("the look has asked about every mailbox", || {
        commands(&server, "STATUS") == SYNC_ORDER.len() - 1 + checkpoints
    });
    eventually("the message is in Archive", || {
        occurrences(&engine, &account)
            .iter()
            .any(|(mailbox, uid, ..)| mailbox == "Archive" && *uid == 12)
    });
    // Bridge names the message; elsewhere the move's receipt says that it
    // is the same one, so its body is here already.
    let id = account.clone();
    let filed_as_one: bool = engine
        .resources()
        .read(move |tx| {
            Ok(tx
                .query_row(
                    "SELECT COUNT(DISTINCT o.message_id) = 1 FROM occurrences o
                     JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                     WHERE o.account_id = ?1 AND (m.remote_name, o.uid) IN
                       (VALUES ('INBOX', 7), ('Archive', 12))",
                    [id.as_str()],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    assert!(filed_as_one, "the same message");
    // INBOX after the move and with the look, and the one that changed.
    let received = server.received();
    let since: Vec<&str> = received[before..]
        .iter()
        .filter_map(|command| Some(command.line.split_once(' ')?.1))
        .collect();
    let last = since.iter().rposition(|line| line.starts_with("STATUS"));
    let read: Vec<&str> = since[..last.expect("a STATUS")]
        .iter()
        .filter_map(|line| line.strip_prefix("EXAMINE "))
        .collect();
    // The first Archive is the move's COPYUID destination proof; the
    // look then reads INBOX and the changed Archive.
    assert_eq!(read, ["Archive", "INBOX", "INBOX", "Archive"]);
    assert_eq!(server.unexpected_count(), 0);
    shutdown_promptly(engine);
}

/// What Gmail advertises makes its All Mail the place to archive into; on
/// another server it is a view that takes no messages (spec/04 "Gmail").
#[test]
fn gmails_all_mail_is_where_it_archives() {
    for (extension, archives) in [("", false), (" X-GM-EXT-1", true)] {
        let scratch = ScratchDir::new("account-worker-gmail");
        let secrets = Arc::new(FakeSecrets::new());
        let mut script = sync_script(Inbox::Listed);
        for reply in script.steps.iter_mut().flat_map(|step| &mut step.send) {
            if let Reply::Untagged(line) = reply
                && line.starts_with("CAPABILITY ")
            {
                line.push_str(extension);
            }
        }
        let server = FakeImapServer::serve(vec![bridge_script(true), script]).unwrap();
        let engine = Kind::Generic.open(&scratch, &secrets);
        let account = Kind::Generic.add(&engine, server.port());
        eventually("the first pass", || all_synced(&engine, &account));
        let taking: Vec<String> = block_on(engine.mailboxes(&account))
            .unwrap()
            .mailboxes
            .into_iter()
            .filter(|mailbox| mailbox.takes_archived)
            .map(|mailbox| mailbox.name)
            .collect();
        assert_eq!(
            taking,
            if archives {
                vec!["All Mail"]
            } else {
                Vec::new()
            }
        );
        shutdown_promptly(engine);
    }
}

/// A sweep that couldn't read every flag counts too few unread messages,
/// and the server's count may match that one later. So the next look reads
/// the mailbox again and doesn't ask (spec/04 step 5).
#[test]
fn a_look_reads_a_mailbox_again_whose_flags_were_not_all_read() {
    let scratch = ScratchDir::new("account-worker-look-partial-sweep");
    let secrets = Arc::new(FakeSecrets::new());
    let profile = Profile::bridge();
    let mut script = look_after_move_script(Kind::Bridge);
    let drafts = SYNC_ORDER
        .iter()
        .position(|name| *name == "Drafts")
        .unwrap();
    let sweep = script
        .steps
        .iter_mut()
        .filter(|step| format!("{:?}", step.expect).contains("UID FETCH 1:*"))
        .nth(drafts)
        .unwrap();
    // A row without its UID.
    sweep
        .send
        .insert(0, Reply::untagged("1 FETCH (FLAGS (\\Seen))"));
    script.steps.extend([
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        ),
        profile.examine_step("Drafts"),
        profile.uid_search_step("Drafts"),
        profile.fetch_flags_step("Drafts"),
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

    let idles = commands(&server, "IDLE");
    let engine = open(&scratch, &secrets);
    rests(&server, idles);
    let passes = commands(&server, "EXAMINE Drafts");
    file_to_archive(&engine, &account);

    eventually("Drafts is read again", || {
        commands(&server, "EXAMINE Drafts") == passes + 1
    });
    assert_eq!(commands(&server, "STATUS Drafts"), 0);
    shutdown_promptly(engine);
}

fn a_planned_move_reaches_the_server_once_and_the_source_uid_is_gone(kind: Kind) {
    let scratch = ScratchDir::new("account-worker-move-intent");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        move_intent_script(kind),
    ])
    .unwrap();
    let engine = kind.open(&scratch, &secrets);
    let account = kind.add(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    shutdown_promptly(engine);

    let idles = commands(&server, "IDLE");
    let engine = kind.open(&scratch, &secrets);
    rests(&server, idles);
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

    // The next sync finds UID 12. The undo finds it through the move's
    // recorded receipt, whatever logical message it was filed under.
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

/// The engine for a generic IMAP account on this test's own server,
/// whose certificate stands for one the platform trusts.
fn open_generic(scratch: &ScratchDir, secrets: &Arc<FakeSecrets>) -> Engine {
    let store: Arc<dyn SecretStore> = secrets.clone();
    let pin = CertificatePin::of_der(&cert_der());
    block_on(Engine::open_with_generic_imap(
        &scratch.path().join("store"),
        store,
        pin,
    ))
    .expect("the engine opens")
}

fn add_generic(engine: &Engine, port: u16) -> String {
    block_on(engine.add_imap_account(
        "setup-imap",
        sb_resources::ImapAccountParams {
            display_name: "Work".to_owned(),
            host: "127.0.0.1".to_owned(),
            username: "owner@example.org".to_owned(),
            password: Secret::new(PASSWORD.as_bytes().to_vec()),
            imap_port: port,
            imap_security: EndpointSecurity::Tls,
            identities: vec![BridgeIdentity {
                email: "owner@example.org".to_owned(),
                display_name: "Owner".to_owned(),
                is_default: true,
                sendable: IdentitySendable::Provisional,
            }],
        },
    ))
    .expect("setup")
    .account_id
}

const PASSWORD_REFUSED: &str = "The server refused the username or password";

fn condition(engine: &Engine, account: &str) -> crate::AccountCondition {
    block_on(engine.account_health())
        .unwrap()
        .into_iter()
        .find(|health| health.account_id == account)
        .expect("the account has a health row")
        .condition
}

#[test]
fn a_new_imap_password_brings_a_refused_account_back() {
    let scratch = ScratchDir::new("account-imap-password");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        // The provider ended the password: the worker's session and the
        // first new one are refused.
        bridge_script(false),
        bridge_script(false),
        bridge_script(true),
        sync_script(Inbox::Listed),
    ])
    .unwrap();
    let engine = open_generic(&scratch, &secrets);
    let account = add_generic(&engine, server.port());
    eventually("the refusal names the password", || {
        state(&engine, &account).1.as_deref() == Some(PASSWORD_REFUSED)
    });
    assert_eq!(
        condition(&engine, &account),
        crate::AccountCondition::SignInAgain
    );
    eventually("the worker ends", || {
        !engine.account_jobs().running(&account)
    });
    let reference = format!("account/{account}/imap-password");
    let update = |key: &str, password: &str| {
        block_on(engine.update_imap_password(
            key,
            &account,
            Secret::new(password.as_bytes().to_vec()),
        ))
    };

    let refused = update("password-1", "still-wrong-71C0");
    assert!(
        matches!(&refused, Err(EngineError::InvalidInput { .. })),
        "{refused:?}"
    );
    let stored = |engine: &Engine| {
        engine
            .resources()
            .get_secret(&reference)
            .expect("the password is stored")
            .expose()
            .to_vec()
    };
    assert_eq!(
        stored(&engine),
        PASSWORD.as_bytes(),
        "a refusal stores nothing"
    );
    assert_eq!(
        state(&engine, &account).1.as_deref(),
        Some(PASSWORD_REFUSED)
    );

    let receipt = update("password-2", "renewed-94AE").expect("the server accepts it");
    assert_eq!(stored(&engine), b"renewed-94AE");
    eventually("the account syncs again", || all_synced(&engine, &account));
    assert_eq!(state(&engine, &account), (AccountState::Active, None));

    let logins = commands(&server, "LOGIN");
    let again = update("password-2", "never-sent-0000").expect("a replay");
    assert_eq!(again, receipt);
    assert_eq!(commands(&server, "LOGIN"), logins, "a replay asks nothing");
    assert_eq!(stored(&engine), b"renewed-94AE");
    shutdown_promptly(engine);
}

#[test]
fn a_new_imap_password_leaves_a_paused_account_paused() {
    let scratch = ScratchDir::new("account-imap-password-paused");
    let secrets = Arc::new(FakeSecrets::new());
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        sync_script(Inbox::Listed),
        bridge_script(true),
    ])
    .unwrap();
    let engine = open_generic(&scratch, &secrets);
    let account = add_generic(&engine, server.port());
    eventually("the first pass", || all_synced(&engine, &account));
    block_on(engine.pause_account("pause", &account)).unwrap();

    block_on(engine.update_imap_password(
        "password",
        &account,
        Secret::new(b"renewed-94AE".to_vec()),
    ))
    .expect("the server accepts it");

    assert_eq!(state(&engine, &account).0, AccountState::Paused);
    assert!(!engine.account_jobs().running(&account));
    shutdown_promptly(engine);
}

#[test]
fn only_a_generic_account_takes_an_imap_password() {
    let scratch = ScratchDir::new("account-imap-password-bridge");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = open(&scratch, &secrets);
    let bridge = add(&engine, server.port());
    let accounts = block_on(engine.accounts()).unwrap();
    assert_eq!(accounts.len(), 2, "Bridge's and the local archive");

    for account in accounts {
        let refused = block_on(engine.update_imap_password(
            "password",
            &account.account_id,
            Secret::new(b"renewed-94AE".to_vec()),
        ));
        assert!(
            matches!(&refused, Err(EngineError::InvalidInput { field, .. })
                if field.as_str() == "account"),
            "{refused:?}, Bridge's account is {bridge}"
        );
    }
    let unknown = block_on(engine.update_imap_password(
        "password",
        "no-such-account",
        Secret::new(b"renewed-94AE".to_vec()),
    ));
    assert!(
        matches!(&unknown, Err(EngineError::NotFound { .. })),
        "{unknown:?}"
    );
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

/// A server with NOTIFY says on the watcher's session that another mailbox
/// changed; the look at the others then doesn't wait for its interval,
/// which is longer than `eventually` waits.
#[test]
fn a_hint_about_another_mailbox_brings_the_look_at_them() {
    let scratch = ScratchDir::new("account-worker-notify");
    let secrets = Arc::new(FakeSecrets::new());
    let profile = Profile::bridge();
    let mut script = sync_script(Inbox::Listed);
    for reply in script.steps.iter_mut().flat_map(|step| &mut step.send) {
        if let Reply::Untagged(line) = reply
            && line.starts_with("CAPABILITY ")
        {
            line.push_str(" NOTIFY");
        }
    }
    let idle = script.steps.last_mut().expect("the quiet IDLE");
    idle.send.extend([
        Reply::Delay(HINT_DELAY),
        Reply::untagged("STATUS Archive (MESSAGES 1 UIDNEXT 13 UIDVALIDITY 4100)"),
    ]);
    script.steps.extend([
        Step::on(
            Expect::command("NOTIFY SET STATUS"),
            vec![Reply::ok("notifying")],
        ),
        Step::on(
            Expect::command("UNSELECT"),
            vec![Reply::ok("UNSELECT completed")],
        ),
        profile.examine_step("INBOX"),
        profile.uid_search_step("INBOX"),
        profile.fetch_flags_step("INBOX"),
    ]);
    script.steps.extend(
        SYNC_ORDER[1..]
            .iter()
            .map(|mailbox| profile.status_step(mailbox)),
    );
    let server = FakeImapServer::serve(vec![bridge_script(true), script]).unwrap();
    let engine = open(&scratch, &secrets);
    let _account = add(&engine, server.port());

    eventually("the look at the other mailboxes", || {
        commands(&server, "STATUS") == SYNC_ORDER.len() - 1
    });
    assert_eq!(commands(&server, "NOTIFY SET"), 1);
    assert_eq!(commands(&server, "LIST"), 2, "the probe's and the pass's");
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

/// A sleep or a network change leaves sockets dead without either end
/// saying so (spec/07 `retry_connections`): the resting worker and its
/// IDLE watcher both start new sessions, and the worker runs a full
/// pass.
#[test]
fn a_network_that_changed_replaces_both_sessions() {
    let scratch = ScratchDir::new("account-worker-network");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), sync_script(Inbox::Listed)]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the first pass and its IDLE", || {
        all_synced(&engine, &account) && commands(&server, "IDLE") == 1
    });
    assert_eq!(commands(&server, "LIST"), 2, "the probe's and the pass's");

    engine.retry_connections();

    eventually("a second pass and a second IDLE", || {
        commands(&server, "LIST") == 3 && commands(&server, "IDLE") == 2
    });
    assert_eq!(state(&engine, &account), (AccountState::Active, None));
    shutdown_promptly(engine);
}

/// The same signal ends a backoff, which can be 5 min long by then.
#[test]
fn a_network_that_came_back_ends_the_backoff() {
    let scratch = ScratchDir::new("account-worker-backoff");
    let secrets = Arc::new(FakeSecrets::new());
    // Four failed sessions wait 1, 2, 4 and 8 s.
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        failing_session_script(),
        failing_session_script(),
        failing_session_script(),
        failing_session_script(),
        sync_script(Inbox::Listed),
    ])
    .unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the fourth failure", || commands(&server, "LIST") == 5);
    let waiting = || {
        engine
            .worker_statuses()
            .get(&account)
            .and_then(|status| match status.condition {
                crate::account_health::LiveCondition::NotAnswering { next_retry_ms }
                | crate::account_health::LiveCondition::Offline { next_retry_ms } => {
                    Some(next_retry_ms)
                }
                _ => None,
            })
    };
    let now = || engine.resources().now().as_millis();
    eventually("the 8 s wait", || {
        waiting().is_some_and(|next| next - now() > 5_000)
    });
    let next_retry_ms = waiting().unwrap();

    engine.retry_connections();

    eventually("a new session", || commands(&server, "LOGIN") == 6);
    assert!(now() < next_retry_ms, "the wait was cut short");
    eventually("a pass", || all_synced(&engine, &account));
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

/// A session over mailboxes with many messages, each with its own body.
struct Backlog {
    /// Mailbox names with their message count, in pass order.
    mailboxes: Vec<(&'static str, u32)>,
    /// INBOX's UID whose body the server refuses, once.
    refused: Option<u32>,
    /// A mailbox whose EXAMINE stalls this long.
    stalled: Option<(&'static str, Duration)>,
}

impl Backlog {
    fn inbox(count: u32) -> Self {
        Self {
            mailboxes: vec![("INBOX", count)],
            refused: None,
            stalled: None,
        }
    }

    /// Unique across the account's mailboxes.
    fn key(mailbox: &str, uid: u32) -> String {
        format!("pm-{}-{uid}", mailbox.to_ascii_lowercase())
    }

    /// A header row answering `fields`; a higher UID is a newer message.
    fn row(mailbox: &str, uid: u32, fields: &str) -> Reply {
        let key = Self::key(mailbox, uid);
        Reply::UntaggedLiteral {
            head: format!(
                "{uid} FETCH (UID {uid} FLAGS () INTERNALDATE \"02-Nov-2026 {:02}:{:02}:{:02} +0000\" \
                 RFC822.SIZE 1024 BODY[HEADER.FIELDS ({fields})]",
                uid / 3600,
                uid / 60 % 60,
                uid % 60
            ),
            bytes: if fields == "X-PM-INTERNAL-ID" {
                format!("X-Pm-Internal-Id: {key}\r\n\r\n")
            } else {
                format!(
                    "Subject: message {uid}\r\nMessage-ID: <{key}@example.org>\r\n\
                     X-Pm-Internal-Id: {key}\r\n\r\n"
                )
            }
            .into_bytes(),
            tail: ")".to_owned(),
        }
    }

    fn rows_step(mailbox: &str, uids: &[u32], fields: &str) -> Step {
        // As the client spells them: neighbours as a range.
        let list: Vec<String> = uids
            .chunk_by(|uid, next| uid + 1 == *next)
            .map(|run| match run {
                [first, .., last] => format!("{first}:{last}"),
                _ => run[0].to_string(),
            })
            .collect();
        // Only Bridge is asked for its identities on their own.
        let only = if fields == "X-PM-INTERNAL-ID" {
            " RFC822.SIZE BODY.PEEK[HEADER.FIELDS (X-PM-INTERNAL-ID)])"
        } else {
            ""
        };
        let mut send: Vec<Reply> = uids
            .iter()
            .map(|uid| Self::row(mailbox, *uid, fields))
            .collect();
        send.push(Reply::ok("UID FETCH completed"));
        Step::on(
            Expect::command(format!(
                "UID FETCH {} (UID FLAGS INTERNALDATE{only}",
                list.join(",")
            )),
            send,
        )
    }

    fn examine_step(&self, mailbox: &str, count: u32) -> Step {
        let mut send = vec![
            Reply::untagged("FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)"),
            Reply::untagged(format!("{count} EXISTS")),
            Reply::untagged("0 RECENT"),
            Reply::untagged("OK [UIDVALIDITY 4100] UIDs valid"),
            Reply::untagged(format!("OK [UIDNEXT {}] Predicted next UID", count + 1)),
            Reply::ok("[READ-ONLY] EXAMINE completed"),
        ];
        if let Some((stalled, delay)) = self.stalled
            && stalled == mailbox
        {
            send.insert(0, Reply::Delay(delay));
        }
        Step::on(Expect::command(format!("EXAMINE {mailbox}")), send)
    }

    fn script(&self) -> Script {
        let mut steps = login_steps(&Profile::bridge(), true);
        let mut list: Vec<Reply> = self
            .mailboxes
            .iter()
            .map(|(name, _)| Reply::untagged(format!("LIST (\\HasNoChildren) \"/\" {name}")))
            .collect();
        list.push(Reply::ok("LIST completed"));
        steps.push(Step::on(Expect::command("LIST"), list));
        let selections = 40;
        steps.extend((0..selections).map(|_| {
            Step::on(
                Expect::command("UNSELECT"),
                vec![Reply::ok("UNSELECT completed")],
            )
        }));
        for (mailbox, count) in &self.mailboxes {
            let uids: Vec<u32> = (1..=*count).collect();
            steps.push(self.examine_step(mailbox, *count));
            let all: Vec<String> = uids.iter().map(u32::to_string).collect();
            steps.push(Step::on(
                Expect::command("UID SEARCH ALL"),
                vec![
                    Reply::untagged(format!("SEARCH {}", all.join(" ")).trim_end().to_owned()),
                    Reply::ok("UID SEARCH completed"),
                ],
            ));
            let mut flags: Vec<Reply> = uids
                .iter()
                .map(|uid| Reply::untagged(format!("{uid} FETCH (UID {uid} FLAGS ())")))
                .collect();
            flags.push(Reply::ok("UID FETCH completed"));
            steps.push(Step::on(Expect::command("UID FETCH 1:*"), flags));
            steps.extend(
                uids.chunks(250)
                    .map(|chunk| Self::rows_step(mailbox, chunk, "X-PM-INTERNAL-ID")),
            );
            steps.extend(
                uids.rchunks(250)
                    .map(|chunk| Self::rows_step(mailbox, chunk, HEADER_FIELDS)),
            );
        }
        // Whatever the queue selects again, in any order.
        for (mailbox, count) in &self.mailboxes {
            let mut again = self.examine_step(mailbox, *count);
            again.send.retain(|reply| !matches!(reply, Reply::Delay(_)));
            steps.extend((0..selections / 2).map(|_| again.clone()));
        }
        for (mailbox, count) in &self.mailboxes {
            for uid in 1..=*count {
                let answer = if *mailbox == "INBOX" && self.refused == Some(uid) {
                    vec![Reply::TaggedNo("this message can't be read".to_owned())]
                } else {
                    let key = Self::key(mailbox, uid);
                    vec![
                        Reply::UntaggedLiteral {
                            head: format!("{uid} FETCH (UID {uid} BODY[]"),
                            bytes: format!(
                                "Message-ID: <{key}@example.org>\r\n\
                                 X-Pm-Internal-Id: {key}\r\n\r\nBody {uid}.\r\n"
                            )
                            .into_bytes(),
                            tail: ")".to_owned(),
                        },
                        Reply::ok("UID FETCH completed"),
                    ]
                };
                steps.push(Step::on(
                    Expect::command(format!("UID FETCH {uid} (UID BODY.PEEK[])")),
                    answer,
                ));
            }
        }
        steps.push(Step::on(
            Expect::command("IDLE"),
            vec![Reply::Continuation("idling".to_owned())],
        ));
        Script::new(steps).implicit_tls()
    }
}

/// The UIDs of the body fetches the server saw, in order.
fn body_uids(server: &FakeImapServer) -> Vec<u32> {
    server
        .received()
        .iter()
        .filter(|command| command.line.contains("BODY.PEEK[]"))
        .map(|command| {
            command
                .line
                .split_whitespace()
                .nth(3)
                .and_then(|uid| uid.parse().ok())
                .expect("a body fetch names one UID")
        })
        .collect()
}

/// spec/04-sync-imap "Pace": a queue longer than its batch goes on until
/// it is empty; it doesn't fetch eight bodies and rest until the next
/// full pass, a quarter of an hour away.
#[test]
fn a_backlog_of_bodies_is_fetched_without_a_rest() {
    let scratch = ScratchDir::new("account-worker-backlog");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), Backlog::inbox(20).script()]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());

    eventually("every body", || acquired(&engine, &account) == 20);

    let newest_first: Vec<u32> = (1..=20).rev().collect();
    assert_eq!(body_uids(&server), newest_first);
    assert_eq!(
        commands(&server, "UID SEARCH ALL"),
        1,
        "one pass, not one per batch"
    );
    assert_eq!(server.unexpected_count(), 0);
    shutdown_promptly(engine);
}

/// spec/04-sync-imap step 4: a body the server refuses ends the session,
/// waits, and holds back none of the others.
fn a_refused_body_holds_back_no_other(kind: Kind) {
    let scratch = ScratchDir::new("account-worker-refused-body");
    let secrets = Arc::new(FakeSecrets::new());
    let mut refusing = Backlog::inbox(12);
    refusing.refused = Some(12);
    let server = FakeImapServer::serve(vec![
        bridge_script(true),
        refusing.script(),
        Backlog::inbox(12).script(),
    ])
    .unwrap();
    let engine = kind.open(&scratch, &secrets);
    let account = kind.add(&engine, server.port());

    eventually("the other bodies", || acquired(&engine, &account) == 11);

    let mut expected = vec![12];
    expected.extend((1..=11).rev());
    assert_eq!(body_uids(&server), expected);
    shutdown_promptly(engine);
}

/// spec/04-sync-imap step 3: a first sync brings the newest messages in
/// first, and still ends with every one.
#[test]
fn a_first_sync_fetches_the_newest_headers_first() {
    let scratch = ScratchDir::new("account-worker-newest-first");
    let secrets = Arc::new(FakeSecrets::new());
    let server =
        FakeImapServer::serve(vec![bridge_script(true), Backlog::inbox(260).script()]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());

    eventually("the mailbox is synced", || {
        mailboxes(&engine, &account)
            .iter()
            .any(|(name, state, next)| name == "INBOX" && state == "synced" && *next == Some(261))
    });

    let batches: Vec<bool> = server
        .received()
        .iter()
        .filter(|command| command.line.contains("IN-REPLY-TO"))
        .map(|command| command.line.contains("UID FETCH 11:260 "))
        .collect();
    assert_eq!(batches, [true, false], "UIDs 11 to 260, then 1 to 10");
    assert_eq!(occurrences(&engine, &account).len(), 260);
    shutdown_promptly(engine);
}

/// spec/04-sync-imap "Pace": opening a message during a long pass fetches
/// it before the pass goes on to the next mailbox.
#[test]
fn an_opened_message_interrupts_a_long_pass() {
    let scratch = ScratchDir::new("account-worker-interrupted-pass");
    let secrets = Arc::new(FakeSecrets::new());
    let backlog = Backlog {
        mailboxes: vec![("INBOX", 3), ("Later", 0), ("Zuletzt", 0)],
        refused: None,
        stalled: Some(("Later", Duration::from_secs(2))),
    };
    let server = FakeImapServer::serve(vec![bridge_script(true), backlog.script()]).unwrap();
    let engine = open(&scratch, &secrets);
    let account = add(&engine, server.port());
    eventually("the stalled mailbox", || {
        occurrences(&engine, &account).len() == 3 && commands(&server, "EXAMINE Later") == 1
    });
    let oldest: i64 = engine
        .resources()
        .read(|tx| {
            Ok(tx
                .query_row(
                    "SELECT message_id FROM occurrences WHERE uid = 1",
                    [],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();

    let opened = block_on(engine.open_body(oldest, crate::BodyKind::PlainText));
    assert!(opened.is_err(), "it isn't downloaded yet");
    eventually("every body and the rest of the pass", || {
        acquired(&engine, &account) == 3 && commands(&server, "EXAMINE Zuletzt") == 1
    });

    assert_eq!(body_uids(&server)[0], 1, "the opened message first");
    let lines: Vec<String> = server
        .received()
        .into_iter()
        .map(|command| command.line)
        .collect();
    let body = lines.iter().position(|line| line.contains("BODY.PEEK[]"));
    let next = lines
        .iter()
        .position(|line| line.contains("EXAMINE Zuletzt"));
    assert!(body < next, "{body:?} before {next:?}");
    shutdown_promptly(engine);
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
