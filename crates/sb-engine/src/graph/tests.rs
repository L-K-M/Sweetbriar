use super::*;
use crate::AccountKind;
use sb_test_support::{FakeSecrets, ScratchDir, SecretOp, block_on};

fn sender() -> Sender {
    Sender {
        email: "sender@example.org".into(),
        display: "Test Sender".into(),
    }
}

const INBOX: &str = "/v1.0/me/mailFolders/inbox";
const ROOT: &str = "/v1.0/me/mailFolders/in/messages/delta?$select=id,isRead,isDraft,flag";
const NAME: &str = r#"{"id":"in","displayName":"Inbox"}"#;
const PAGE: &str = r#"{"value":[{"id":"A","isRead":false,"isDraft":false,"flag":{"flagStatus":"flagged"}}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/next?key=x%2By"}"#;
const PARTIAL: &str = r#"{"value":[{"id":"A","isRead":false,"isDraft":false,"flag":{"flagStatus":"flagged"}},{"id":"B","isRead":true,"isDraft":false,"flag":{"flagStatus":"notFlagged"}}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/next?key=x%2By"}"#;
const AFTER: &str = r#"{"value":[{"id":"A","isRead":true,"isDraft":false,"flag":{"flagStatus":"notFlagged"}},{"id":"A","@removed":{"reason":"deleted"}}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/after"}"#;

#[test]
fn transient_account_read_does_not_end_the_graph_worker() {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let root = ScratchDir::new("graph-account-read-retry");
    let engine = block_on(Engine::open_with_secrets(
        &root.path().join("store"),
        Arc::new(FakeSecrets::new()),
    ))
    .unwrap();
    let threads = engine.imports().threads().clone();
    block_on(engine.command(move |worker| async move {
        let id = "graph-account";
        let reads = Arc::new(AtomicUsize::new(0));
        let calls = Arc::clone(&reads);
        let read = move |_resources: &sb_resources::Resources| {
            if calls.fetch_add(1, Ordering::SeqCst) == 0 {
                Err(StoreError::Unavailable {
                    reason: "injected transient graph account read failure".to_owned(),
                    io_kind: None,
                })
            } else {
                Ok(Vec::new())
            }
        };
        let (_stop, stop) = watch::channel(false);
        let (poll, mut poll_rx) = watch::channel(());
        poll.send(()).unwrap();

        run_with(&worker, id, &threads, stop, &mut poll_rx, read).await;

        assert_eq!(reads.load(Ordering::SeqCst), 2);
        let status = worker.statuses().get(id).expect("the read failure status");
        assert!(matches!(
            status.condition,
            LiveCondition::NotAnswering { .. }
        ));
        Ok(())
    }))
    .unwrap();
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn stored_scope_preserves_read_only_and_writable_accounts() {
    assert_eq!(
        stored_scope(Some(true), true),
        OmittedScope::Stored {
            can_file: true,
            can_send: true,
        }
    );
    assert_eq!(
        stored_scope(Some(false), false),
        OmittedScope::Stored {
            can_file: false,
            can_send: false,
        }
    );
    assert_eq!(
        stored_scope(None, true),
        OmittedScope::Stored {
            can_file: false,
            can_send: true,
        }
    );
}

#[test]
fn interrupted_page_resumes_without_redownloading_committed_mail() {
    let root = ScratchDir::new("graph-sync");
    let secrets = Arc::new(FakeSecrets::new());
    let engine = block_on(Engine::open_with_secrets(
        &root.path().join("store"),
        secrets.clone(),
    ))
    .unwrap();
    let threads = engine.imports().threads().clone();
    let id = engine.resources().new_uuid_string();
    // Keep startup discovery from claiming this scripted account.
    block_on(engine.account_jobs().stop_account(&id));
    let a = GraphAccount {
        account_id: id.clone(),
        tenant: "tenant".into(),
        client: "client".into(),
        object_id: "object".into(),
    };
    block_on(engine.command(move |worker| async move {
        register(
            &worker,
            "receipt".into(),
            GraphAccount {
                account_id: a.account_id.clone(),
                tenant: a.tenant.clone(),
                client: a.client.clone(),
                object_id: a.object_id.clone(),
            },
            "Synthetic".into(),
            sender(),
            Secret::new(b"opaque".to_vec()),
            true,
        )
        .await?;
        let (_send, mut stop) = watch::channel(false);
        let mut api = Some(Client::scripted(vec![
            (INBOX, Ok(NAME)),
            (ROOT, Ok(PAGE)),
            ("/v1.0/me/messages/A/$value", Err(Error::Network)),
            (INBOX, Ok(NAME)),
            (ROOT, Ok(PARTIAL)),
            (
                "/v1.0/me/messages/A/$value",
                Ok("From: example@example.org\r\nSubject: Synthetic\r\n\r\nMail"),
            ),
            ("/v1.0/me/messages/B/$value", Err(Error::Network)),
            (INBOX, Ok(NAME)),
            (ROOT, Ok(PAGE)),
            ("/v1.0/next?key=x%2By", Err(Error::Throttle(61))),
            (INBOX, Ok(NAME)),
            ("/v1.0/next?key=x%2By", Err(Error::Expired)),
            (ROOT, Ok(PAGE)),
            ("/v1.0/next?key=x%2By", Ok(AFTER)),
            (
                "/v1.0/me/mailFolders/delta",
                Ok(r#"{"value":[],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/folders"}"#),
            ),
        ]));
        assert!(matches!(
            sync(&worker, &a, &mut api, &threads, &mut stop).await,
            Err(Failure::Remote(Error::Network))
        ));
        let before = threads.requests();
        assert!(matches!(
            sync(&worker, &a, &mut api, &threads, &mut stop).await,
            Err(Failure::Remote(Error::Network))
        ));
        assert!(
            threads.requests() > before,
            "schedule committed mail on a partial page"
        );
        assert!(matches!(
            sync(&worker, &a, &mut api, &threads, &mut stop).await,
            Err(Failure::Remote(Error::Throttle(61)))
        ));
        sync(&worker, &a, &mut api, &threads, &mut stop)
            .await
            .unwrap();
        Ok(())
    }))
    .unwrap();
    let listed = block_on(engine.accounts()).unwrap();
    assert!(
        listed
            .iter()
            .any(|a| a.kind == AccountKind::Graph && a.account_id == id)
    );
    let mailboxes = block_on(engine.mailboxes(&id)).unwrap().mailboxes;
    assert_eq!(mailboxes.len(), 1);
    assert_eq!((mailboxes[0].total, mailboxes[0].unread), (0, 0));
    assert_eq!(
        block_on(engine.connect_graph("receipt", None, String::new(), vec![], vec![])).unwrap(),
        id
    );
    assert_eq!(secrets.calls(SecretOp::Set), 1);
    block_on(engine.pause_account("pause", &id)).unwrap();
    assert!(
        engine
            .resources()
            .read(graph::graph_accounts)
            .unwrap()
            .is_empty()
    );
    secrets.fail_next(SecretOp::Get, sb_resources::SecretError::Unavailable);
    block_on(engine.resume_account("resume", &id)).unwrap();
    block_on(engine.account_jobs().wait_for_release(&id));
    let health = block_on(engine.account_health()).unwrap();
    let restored = health.iter().find(|a| a.account_id == id).unwrap();
    assert_eq!(restored.state, crate::AccountState::NeedsAttention);
    assert_eq!(restored.state_reason.as_deref(), Some(KEYCHAIN));
    assert_eq!(secrets.calls(SecretOp::Get), 1);
    assert_eq!(secrets.calls(SecretOp::Delete), 0);
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn removed_graph_folder_is_marked_gone_on_sync() {
    let root = ScratchDir::new("graph-folder-gone");
    let engine = block_on(Engine::open_with_secrets(
        &root.path().join("store"),
        Arc::new(FakeSecrets::new()),
    ))
    .unwrap();
    let threads = engine.imports().threads().clone();
    let id = engine.resources().new_uuid_string();
    block_on(engine.account_jobs().stop_account(&id));
    let account = GraphAccount {
        account_id: id.clone(),
        tenant: "tenant".into(),
        client: "client".into(),
        object_id: "object".into(),
    };
    block_on(engine.command(move |worker| async move {
        let sync_account = GraphAccount {
            account_id: account.account_id.clone(),
            tenant: account.tenant.clone(),
            client: account.client.clone(),
            object_id: account.object_id.clone(),
        };
        register(
            &worker,
            "receipt".into(),
            account,
            "Synthetic".into(),
            sender(),
            Secret::new(b"opaque".to_vec()),
            true,
        )
        .await?;
        let account_id = sync_account.account_id.clone();
        worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                graph::graph_mailbox(tx, &account_id, "arch", "Archive", false)?;
                Ok(())
            })
            .await?;
        let (_send, mut stop) = watch::channel(false);
        let mut api = Some(Client::scripted(vec![
            (INBOX, Ok(NAME)),
            (
                ROOT,
                Ok(r#"{"value":[],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/in"}"#),
            ),
            (
                "/v1.0/me/mailFolders/delta",
                Ok(
                    r#"{"value":[{"id":"arch","@removed":{"reason":"deleted"}}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/folders"}"#,
                ),
            ),
        ]));
        sync(&worker, &sync_account, &mut api, &threads, &mut stop)
            .await
            .unwrap();
        Ok(())
    }))
    .unwrap();
    let mailboxes = block_on(engine.mailboxes(&id)).unwrap().mailboxes;
    let archive = mailboxes
        .iter()
        .find(|mailbox| mailbox.name == "Archive")
        .unwrap();
    let inbox = mailboxes
        .iter()
        .find(|mailbox| mailbox.role == Some(sb_resources::MailboxRole::Inbox))
        .unwrap();
    assert!(archive.gone);
    assert!(!inbox.gone);
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn reauthorization_reuses_the_credential_and_reports_a_revoked_grant() {
    let root = ScratchDir::new("graph-grants");
    let secrets = Arc::new(FakeSecrets::new());
    let engine = block_on(Engine::open_with_secrets(
        &root.path().join("store"),
        secrets.clone(),
    ))
    .unwrap();
    let id = engine.resources().new_uuid_string();
    block_on(engine.account_jobs().stop_account(&id));
    let account_id = id.clone();
    let waiting = id.clone();
    block_on(engine.command(move |worker| async move {
        for (client, new) in [("first", true), ("second", false)] {
            let account = GraphAccount {
                account_id: account_id.clone(),
                tenant: "tenant".into(),
                client: client.into(),
                object_id: "object".into(),
            };
            register(
                &worker,
                client.into(),
                account,
                "Synthetic".into(),
                sender(),
                Secret::new(b"opaque".to_vec()),
                new,
            )
            .await?;
        }
        worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                graph::graph_attention(tx, &account_id, SIGN_IN)
            })
            .await?;
        Ok(())
    }))
    .unwrap();
    let health = block_on(engine.account_health()).unwrap();
    let account = health.iter().find(|a| a.account_id == id).unwrap();
    let catalog = block_on(engine.compose_catalog(Some(&id))).unwrap();
    assert_eq!(catalog.identities().len(), 1);
    assert_eq!(
        catalog.default_identity_id(),
        Some(catalog.identities()[0].identity_id())
    );
    assert_eq!(catalog.identities()[0].email(), "sender@example.org");
    let writes: Vec<_> = secrets
        .recorded()
        .into_iter()
        .filter(|(op, _)| *op == SecretOp::Set)
        .collect();
    assert_eq!(
        (writes[0] == writes[1], &account.condition),
        (true, &crate::AccountCondition::SignInAgain)
    );

    block_on(engine.command(move |worker| async move {
        worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                tx.execute("UPDATE accounts SET state='active' WHERE kind='graph'", [])
                    .unwrap();
                graph::graph_attention(tx, &waiting, ADMINISTRATOR)
            })
            .await?;
        Ok(())
    }))
    .unwrap();
    let health = block_on(engine.account_health()).unwrap();
    let account = health.iter().find(|a| a.account_id == id).unwrap();
    assert_eq!(
        account.condition,
        crate::AccountCondition::AdministratorApproval
    );
    block_on(engine.shutdown()).unwrap();
}

const MAIL: &str = "From: example@example.org\r\nSubject: Synthetic\r\n\r\nMail";
const TWO: &str = r#"{"value":[{"id":"A","isRead":false,"isDraft":false,"flag":{"flagStatus":"notFlagged"}},{"id":"B","isRead":true,"isDraft":false,"flag":{"flagStatus":"notFlagged"}}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/after"}"#;
const QUIET: &str = r#"{"value":[],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/after"}"#;
const FOLDERS: (&str, Result<&str, Error>) = (
    "/v1.0/me/mailFolders/delta",
    Ok(r#"{"value":[],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/folders"}"#),
);

/// What the archive holds after a run of scripted syncs.
struct Archived {
    /// Stored messages of the Inbox, and how many of them are unread.
    inbox: (u64, u64),
    /// What account health reports as not delivered.
    unfetched: u64,
}

/// Run one sync per script over one synthetic account. Every wait for a
/// refused message is over before the next one.
fn synced(name: &str, syncs: Vec<Vec<(&'static str, Result<&'static str, Error>)>>) -> Archived {
    let root = ScratchDir::new(name);
    let engine = block_on(Engine::open_with_secrets(
        &root.path().join("store"),
        Arc::new(FakeSecrets::new()),
    ))
    .unwrap();
    let threads = engine.imports().threads().clone();
    let id = engine.resources().new_uuid_string();
    block_on(engine.account_jobs().stop_account(&id));
    let account = move |id: &str| GraphAccount {
        account_id: id.to_owned(),
        tenant: "tenant".into(),
        client: "client".into(),
        object_id: "object".into(),
    };
    let own = id.clone();
    block_on(engine.command(move |worker| async move {
        register(
            &worker,
            "receipt".into(),
            account(&own),
            "Synthetic".into(),
            sender(),
            Secret::new(b"opaque".to_vec()),
            true,
        )
        .await?;
        let (_send, mut stop) = watch::channel(false);
        for steps in syncs {
            let mut api = Some(Client::scripted(steps));
            sync(&worker, &account(&own), &mut api, &threads, &mut stop)
                .await
                .expect("one message or folder never fails the sync");
            worker
                .resources()
                .write(WritePriority::Sync, |tx| {
                    tx.execute(
                        "UPDATE graph_unfetched SET next_attempt_at=first_at
                         WHERE next_attempt_at IS NOT NULL",
                        [],
                    )
                    .unwrap();
                    Ok(())
                })
                .await?;
        }
        Ok(())
    }))
    .unwrap();
    let mailboxes = block_on(engine.mailboxes(&id)).unwrap().mailboxes;
    let health = block_on(engine.account_health()).unwrap();
    let archived = Archived {
        inbox: (mailboxes[0].total, mailboxes[0].unread),
        unfetched: health
            .iter()
            .find(|a| a.account_id == id)
            .unwrap()
            .unfetched,
    };
    block_on(engine.shutdown()).unwrap();
    archived
}

#[test]
fn a_refused_message_waits_and_the_rest_of_the_account_goes_on() {
    let refused = vec![
        (INBOX, Ok(NAME)),
        (ROOT, Ok(TWO)),
        ("/v1.0/me/messages/A/$value", Err(Error::Access)),
        ("/v1.0/me/messages/B/$value", Ok(MAIL)),
        FOLDERS,
    ];
    let archived = synced("graph-refused", vec![refused.clone()]);
    assert_eq!((archived.inbox, archived.unfetched), ((1, 0), 1));

    // The delta link has moved on, so only the record asks for it again.
    let delivered = vec![
        (INBOX, Ok(NAME)),
        ("/v1.0/after", Ok(QUIET)),
        FOLDERS,
        (
            "/v1.0/me/messages/A?$select=id,isRead,isDraft,flag",
            Ok(r#"{"id":"A","isRead":false,"isDraft":false,"flag":{"flagStatus":"notFlagged"}}"#),
        ),
        ("/v1.0/me/messages/A/$value", Ok(MAIL)),
    ];
    let archived = synced("graph-delivered", vec![refused.clone(), delivered]);
    assert_eq!((archived.inbox, archived.unfetched), ((2, 1), 0));

    // Gone in the meantime: nothing is missing any more.
    let gone = vec![
        (INBOX, Ok(NAME)),
        ("/v1.0/after", Ok(QUIET)),
        FOLDERS,
        (
            "/v1.0/me/messages/A?$select=id,isRead,isDraft,flag",
            Err(Error::Missing),
        ),
    ];
    let archived = synced("graph-gone", vec![refused, gone]);
    assert_eq!((archived.inbox, archived.unfetched), ((1, 0), 0));
}

#[test]
fn an_oversized_message_is_counted_and_not_asked_for_again() {
    let oversized = vec![
        (INBOX, Ok(NAME)),
        (ROOT, Ok(TWO)),
        ("/v1.0/me/messages/A/$value", Err(Error::TooLarge)),
        ("/v1.0/me/messages/B/$value", Ok(MAIL)),
        FOLDERS,
    ];
    let quiet = vec![(INBOX, Ok(NAME)), ("/v1.0/after", Ok(QUIET)), FOLDERS];
    let archived = synced("graph-oversized", vec![oversized, quiet]);
    assert_eq!((archived.inbox, archived.unfetched), ((1, 0), 1));
}

/// A 200 with no body, or text that isn't the JSON or MIME it should
/// be, is one message's failure: the folder's link moves past it and
/// the message is asked for again like a refused one.
#[test]
fn an_answer_that_is_no_message_is_recorded_and_asked_for_again() {
    let unreadable = vec![
        (INBOX, Ok(NAME)),
        (ROOT, Ok(TWO)),
        ("/v1.0/me/messages/A/$value", Err(Error::Invalid)),
        ("/v1.0/me/messages/B/$value", Ok(MAIL)),
        FOLDERS,
    ];
    let archived = synced("graph-unreadable", vec![unreadable.clone()]);
    assert_eq!((archived.inbox, archived.unfetched), ((1, 0), 1));

    let delivered = vec![
        (INBOX, Ok(NAME)),
        ("/v1.0/after", Ok(QUIET)),
        FOLDERS,
        (
            "/v1.0/me/messages/A?$select=id,isRead,isDraft,flag",
            Ok(r#"{"id":"A","isRead":false,"isDraft":false,"flag":{"flagStatus":"notFlagged"}}"#),
        ),
        ("/v1.0/me/messages/A/$value", Ok(MAIL)),
    ];
    let archived = synced("graph-unreadable-delivered", vec![unreadable, delivered]);
    assert_eq!((archived.inbox, archived.unfetched), ((2, 1), 0));
}

/// A change that names only some flags needs the message read first;
/// an unreadable read is recorded the same way.
#[test]
fn an_unreadable_flags_read_is_recorded_too() {
    let partial = vec![
        (INBOX, Ok(NAME)),
        (
            ROOT,
            Ok(
                r#"{"value":[{"id":"C","isRead":true}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/after"}"#,
            ),
        ),
        (
            "/v1.0/me/messages/C?$select=id,isRead,isDraft,flag",
            Err(Error::Invalid),
        ),
        FOLDERS,
    ];
    let archived = synced("graph-unreadable-flags", vec![partial]);
    assert_eq!((archived.inbox, archived.unfetched), ((0, 0), 1));
}

#[test]
fn a_refused_folder_leaves_the_others_syncing() {
    let archived = synced(
        "graph-folder",
        vec![vec![
            (INBOX, Ok(NAME)),
            (ROOT, Ok(QUIET)),
            (
                "/v1.0/me/mailFolders/delta",
                Ok(
                    r#"{"value":[{"id":"x","displayName":"Shared"}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/folders"}"#,
                ),
            ),
            (
                "/v1.0/me/mailFolders/x/messages/delta?$select=id,isRead,isDraft,flag",
                Err(Error::Access),
            ),
        ]],
    );
    assert_eq!((archived.inbox, archived.unfetched), ((0, 0), 0));
}

/// An answer Sweetbriar can't use costs that message or folder, not what
/// comes after it (spec/04-sync-graph).
#[test]
fn an_unusable_message_or_folder_leaves_the_rest_syncing() {
    const LISTED: &str = r#"{"value":[
        {"id":"..","isRead":false,"isDraft":false,"flag":{"flagStatus":"notFlagged"}},
        {"id":"A","isRead":false,"isDraft":false,"flag":{"flagStatus":"notFlagged"}},
        {"id":"B","isRead":true,"isDraft":false,"flag":{"flagStatus":"notFlagged"}}],
        "@odata.deltaLink":"https://graph.microsoft.com/v1.0/after"}"#;
    const TWO_LINKS: &str = r#"{"value":[],
        "@odata.nextLink":"https://graph.microsoft.com/v1.0/next",
        "@odata.deltaLink":"https://graph.microsoft.com/v1.0/after"}"#;
    let archived = synced(
        "graph-unusable",
        vec![vec![
            (INBOX, Ok(NAME)),
            (ROOT, Ok(LISTED)),
            ("/v1.0/me/messages/A/$value", Err(Error::Invalid)),
            ("/v1.0/me/messages/B/$value", Ok(MAIL)),
            (
                "/v1.0/me/mailFolders/delta",
                Ok(r#"{"value":[{"id":"..","displayName":"Odd"},
                    {"id":"x","displayName":"Shared"},{"id":"y","displayName":null}],
                    "@odata.deltaLink":"https://graph.microsoft.com/v1.0/folders"}"#),
            ),
            (
                "/v1.0/me/mailFolders/x/messages/delta?$select=id,isRead,isDraft,flag",
                Ok(TWO_LINKS),
            ),
            (
                "/v1.0/me/mailFolders/y/messages/delta?$select=id,isRead,isDraft,flag",
                Ok(QUIET),
            ),
        ]],
    );
    assert_eq!((archived.inbox, archived.unfetched), ((1, 0), 1));
}

#[test]
fn a_folder_keeps_what_its_name_can_show() {
    let name = |raw: Option<&str>| folder_name(raw.map(str::to_owned));
    assert_eq!(name(Some("Projects")), "Projects");
    assert_eq!(name(Some("..")), "..");
    assert_eq!(name(Some(" Two\nlines ")), "Two lines");
    assert_eq!(name(Some(&"é".repeat(2_000))), "é".repeat(MAX_FOLDER_NAME));
    assert_eq!(name(Some("\u{7}")), UNNAMED_FOLDER);
    assert_eq!(name(None), UNNAMED_FOLDER);
}

/// A message over the limit is not asked for again, so only its folder
/// can say that it has gone.
#[test]
fn a_message_gone_when_it_is_fetched_takes_its_record_along() {
    let oversized = vec![
        (INBOX, Ok(NAME)),
        (ROOT, Ok(TWO)),
        ("/v1.0/me/messages/A/$value", Err(Error::TooLarge)),
        ("/v1.0/me/messages/B/$value", Ok(MAIL)),
        FOLDERS,
    ];
    let gone = vec![
        (INBOX, Ok(NAME)),
        ("/v1.0/after", Ok(TWO)),
        ("/v1.0/me/messages/A/$value", Err(Error::Missing)),
        FOLDERS,
    ];
    let archived = synced("graph-gone-listed", vec![oversized, gone]);
    assert_eq!((archived.inbox, archived.unfetched), ((1, 0), 0));
}

/// Its account is still there when it can't be read: the worker, which
/// also sends held mail, waits and reads it again.
#[test]
fn a_worker_outlives_a_failed_read_of_its_account() {
    let root = ScratchDir::new("graph-worker-read");
    let engine = block_on(Engine::open_with_secrets(
        &root.path().join("store"),
        Arc::new(FakeSecrets::new()),
    ))
    .unwrap();
    let threads = engine.imports().threads().clone();
    let ended = block_on(engine.command(move |worker| async move {
        worker
            .resources()
            .write(WritePriority::Sync, |tx| {
                tx.execute("ALTER TABLE graph_accounts RENAME TO away", [])
                    .unwrap();
                Ok(())
            })
            .await?;
        let (stop, stopped) = watch::channel(false);
        let (_poll, mut poll) = watch::channel(());
        let work = run(&worker, "account", &threads, stopped, &mut poll);
        tokio::pin!(work);
        let ended = tokio::time::timeout(Duration::from_millis(500), &mut work)
            .await
            .is_ok();
        stop.send(true).unwrap();
        if !ended {
            work.await;
        }
        worker
            .resources()
            .write(WritePriority::Sync, |tx| {
                tx.execute("ALTER TABLE away RENAME TO graph_accounts", [])
                    .unwrap();
                Ok(())
            })
            .await?;
        Ok(ended)
    }))
    .unwrap();
    assert!(!ended, "one failed read must not end the worker");
    block_on(engine.shutdown()).unwrap();
}

/// A search folder shows messages that live elsewhere, and an archived
/// message has one place. One that an earlier version synced as a folder
/// gives its messages back; a hidden folder is not asked about.
#[test]
fn a_search_folder_takes_no_messages() {
    const LISTED: &str = r##"{"value":[
        {"@odata.type":"#microsoft.graph.mailSearchFolder","id":"s","displayName":"Weekly","isHidden":false},
        {"id":"h","displayName":"Clutter","isHidden":true}],
        "@odata.deltaLink":"https://graph.microsoft.com/v1.0/folders"}"##;
    let as_a_folder = vec![
        (INBOX, Ok(NAME)),
        (ROOT, Ok(TWO)),
        ("/v1.0/me/messages/A/$value", Ok(MAIL)),
        ("/v1.0/me/messages/B/$value", Ok(MAIL)),
        (
            "/v1.0/me/mailFolders/delta",
            Ok(
                r#"{"value":[{"id":"s","displayName":"Weekly"}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/folders"}"#,
            ),
        ),
        (
            "/v1.0/me/mailFolders/s/messages/delta?$select=id,isRead,isDraft,flag",
            Ok(TWO),
        ),
    ];
    let archived = synced("graph-search-before", vec![as_a_folder.clone()]);
    assert_eq!(archived.inbox, (0, 0), "both were taken over");

    let recognized = vec![
        (INBOX, Ok(NAME)),
        ("/v1.0/after", Ok(QUIET)),
        ("/v1.0/me/mailFolders/delta", Ok(LISTED)),
    ];
    // The Inbox is listed from the start once, and then no more.
    let relisted = vec![
        (INBOX, Ok(NAME)),
        (ROOT, Ok(TWO)),
        ("/v1.0/me/mailFolders/delta", Ok(LISTED)),
    ];
    let archived = synced(
        "graph-search-after",
        vec![as_a_folder, recognized.clone(), relisted, recognized],
    );
    assert_eq!((archived.inbox, archived.unfetched), ((2, 1), 0));
}

/// A refused message a search folder listed is asked for again from the
/// folder it lives in, not filed under the search folder.
#[test]
fn a_refused_message_leaves_with_its_search_folder() {
    let refused = vec![
        (INBOX, Ok(NAME)),
        (ROOT, Ok(QUIET)),
        (
            "/v1.0/me/mailFolders/delta",
            Ok(
                r#"{"value":[{"id":"s","displayName":"Weekly"}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/folders"}"#,
            ),
        ),
        (
            "/v1.0/me/mailFolders/s/messages/delta?$select=id,isRead,isDraft,flag",
            Ok(TWO),
        ),
        ("/v1.0/me/messages/A/$value", Err(Error::Access)),
        ("/v1.0/me/messages/B/$value", Ok(MAIL)),
    ];
    // No step asks for A here: its wait is over, but not in this folder.
    let recognized = vec![
        (INBOX, Ok(NAME)),
        ("/v1.0/after", Ok(QUIET)),
        (
            "/v1.0/me/mailFolders/delta",
            Ok(
                r##"{"value":[{"@odata.type":"#microsoft.graph.mailSearchFolder","id":"s","displayName":"Weekly"}],
                "@odata.deltaLink":"https://graph.microsoft.com/v1.0/folders"}"##,
            ),
        ),
    ];
    let relisted = vec![
        (INBOX, Ok(NAME)),
        (ROOT, Ok(TWO)),
        ("/v1.0/me/messages/A/$value", Ok(MAIL)),
        FOLDERS,
    ];
    let archived = synced("graph-search-refused", vec![refused, recognized, relisted]);
    assert_eq!((archived.inbox, archived.unfetched), ((2, 1), 0));
}

/// What only an administrator can resolve is told from what signing in
/// again resolves.
#[test]
fn a_refused_grant_says_who_can_resolve_it() {
    let reasons = [
        (Failure::Keychain, Some(KEYCHAIN)),
        (Error::Administrator.into(), Some(ADMINISTRATOR)),
        (Error::Access.into(), Some(SIGN_IN)),
        (Error::Unauthorized.into(), Some(SIGN_IN)),
        (Error::Network.into(), None),
        (Failure::Local, None),
    ];
    for (failure, reason) in reasons {
        assert_eq!(attention(&failure), reason);
    }
    let refused = setup_error(Error::Administrator).to_string();
    assert!(refused.contains(ADMINISTRATOR), "{refused}");
}

/// After the first listing, a change names only what changed.
#[test]
fn a_change_that_names_only_the_read_mark_keeps_the_rest() {
    let first = vec![
        (INBOX, Ok(NAME)),
        (ROOT, Ok(TWO)),
        ("/v1.0/me/messages/A/$value", Ok(MAIL)),
        ("/v1.0/me/messages/B/$value", Ok(MAIL)),
        FOLDERS,
    ];
    let marked = vec![
        (INBOX, Ok(NAME)),
        (
            "/v1.0/after",
            Ok(
                r#"{"value":[{"id":"A","isRead":true},{"id":"C","isRead":false}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/after"}"#,
            ),
        ),
        // C is new here and its change is partial: its flags are read.
        (
            "/v1.0/me/messages/C?$select=id,isRead,isDraft,flag",
            Ok(r#"{"id":"C","isRead":false,"isDraft":false,"flag":{"flagStatus":"notFlagged"}}"#),
        ),
        ("/v1.0/me/messages/C/$value", Ok(MAIL)),
        FOLDERS,
    ];
    let archived = synced("graph-partial", vec![first, marked]);
    assert_eq!((archived.inbox, archived.unfetched), ((3, 1), 0));
}

#[test]
fn a_stop_ends_a_request_that_never_answers() {
    let answer = block_on(async {
        let (send, mut stop) = watch::channel(false);
        let asked = request(&mut stop, std::future::pending::<Result<(), Error>>());
        let (answer, ()) = tokio::join!(asked, async { send.send(true).unwrap() });
        answer
    });
    assert!(matches!(answer, Err(Error::Network)));
}

#[test]
fn graph_filing_and_flags_reconcile_an_interrupted_move() {
    use crate::MessageSelection;
    const LIVE: &str = "/v1.0/me/messages/A?$select=id,parentFolderId,isRead,flag";
    const BEFORE: &str =
        r#"{"id":"A","parentFolderId":"in","isRead":false,"flag":{"flagStatus":"notFlagged"}}"#;
    const MOVED: &str =
        r#"{"id":"A","parentFolderId":"bin","isRead":false,"flag":{"flagStatus":"notFlagged"}}"#;
    const READ: &str =
        r#"{"id":"A","parentFolderId":"bin","isRead":true,"flag":{"flagStatus":"notFlagged"}}"#;
    const STAR: &str =
        r#"{"id":"A","parentFolderId":"bin","isRead":true,"flag":{"flagStatus":"flagged"}}"#;
    let root = ScratchDir::new("graph-write");
    let engine = block_on(Engine::open_with_secrets(
        &root.path().join("store"),
        Arc::new(FakeSecrets::new()),
    ))
    .unwrap();
    let id = engine.resources().new_uuid_string();
    block_on(engine.account_jobs().stop_account(&id));
    let own = id.clone();
    let oid = block_on(engine.command(move |worker| async move {
        let a = GraphAccount {
            account_id: own.clone(),
            tenant: "tenant".into(),
            client: "client".into(),
            object_id: "object".into(),
        };
        register(
            &worker,
            "receipt".into(),
            a,
            "Test".into(),
            sender(),
            Secret::new(b"secret".to_vec()),
            true,
        )
        .await?;
        let (_send, mut stop) = watch::channel(false);
        let mut api = Client::scripted(vec![
            (
                "/v1.0/me/mailFolders/archive?$select=id,displayName",
                Ok(r#"{"id":"arch","displayName":"Archiv"}"#),
            ),
            (
                "/v1.0/me/mailFolders/deleteditems?$select=id,displayName",
                Ok(r#"{"id":"bin","displayName":"Papierkorb"}"#),
            ),
            (
                "/v1.0/me/mailFolders/sentitems?$select=id,displayName",
                Err(Error::Missing),
            ),
            (
                "/v1.0/me/mailFolders/drafts?$select=id,displayName",
                Err(Error::Access),
            ),
        ])
        .with_filing();
        filing::roles(&worker, &own, &mut api, &mut stop)
            .await
            .unwrap();
        let account = own.clone();
        let inbox = worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                graph::graph_mailbox(tx, &account, "in", "Inbox", true)
            })
            .await?;
        worker
            .blocking(move |r| {
                graph::acquire(
                    r,
                    GraphMessage {
                        account: own,
                        mailbox: inbox.id,
                        key: "A".into(),
                        read: Some(false),
                        starred: Some(false),
                        draft: Some(false),
                    },
                    MAIL.as_bytes(),
                )?;
                r.read(|tx| {
                    Ok(tx
                        .query_row("SELECT occurrence_id FROM occurrences", [], |r| {
                            r.get::<_, i64>(0)
                        })
                        .unwrap())
                })
            })
            .await?
            .map_err(EngineError::from)
    }))
    .unwrap();
    let selected = MessageSelection::OccurrenceIds(vec![oid]);
    let undo = block_on(engine.delete_to_trash("trash", selected.clone()))
        .unwrap()
        .unwrap();
    block_on(engine.set_flags("read", selected.clone(), vec!["\\Seen".to_owned()], vec![]))
        .unwrap();
    block_on(engine.set_flags("star", selected, vec!["\\Flagged".to_owned()], vec![])).unwrap();
    let account = id.clone();
    block_on(engine.command(move |worker| async move {
        let mut api = Client::scripted(vec![
            (LIVE, Ok(BEFORE)),
            (
                r#"POST /v1.0/me/messages/A/move {"destinationId":"bin"}"#,
                Err(Error::Network),
            ),
            (LIVE, Ok(MOVED)),
            (LIVE, Ok(MOVED)),
            (r#"PATCH /v1.0/me/messages/A {"isRead":true}"#, Ok(READ)),
            (LIVE, Ok(READ)),
            (
                r#"PATCH /v1.0/me/messages/A {"flag":{"flagStatus":"flagged"}}"#,
                Ok(STAR),
            ),
        ])
        .with_filing();
        let (_send, mut stop) = watch::channel(false);
        assert!(matches!(
            filing::drain(&worker, &account, &mut api, &mut stop).await,
            Err(Failure::Remote(Error::Network))
        ));
        filing::drain(&worker, &account, &mut api, &mut stop)
            .await
            .unwrap();
        Ok(())
    }))
    .unwrap();
    block_on(engine.undo("undo", &undo)).unwrap();
    block_on(engine.command(move |worker| async move {
        let (_send, mut stop) = watch::channel(false);
        let mut api = Client::scripted(vec![
            (LIVE, Ok(STAR)),
            (
                r#"POST /v1.0/me/messages/A/move {"destinationId":"in"}"#,
                Ok(BEFORE),
            ),
        ])
        .with_filing();
        filing::drain(&worker, &id, &mut api, &mut stop)
            .await
            .unwrap();
        let count = worker
            .blocking(|r| {
                r.read(|tx| {
                    Ok(tx
                        .query_row("SELECT count(*) FROM intents WHERE state='done'", [], |r| {
                            r.get::<_, i64>(0)
                        })
                        .unwrap())
                })
            })
            .await??;
        assert_eq!(count, 4);
        Ok(())
    }))
    .unwrap();
    block_on(engine.shutdown()).unwrap();
}

const PROFILE: &str = "/v1.0/me?$select=id,userPrincipalName,mail,displayName";
const SIGNED_IN: &str =
    r#"{"id":"object","userPrincipalName":"login","mail":"sender@example.org"}"#;
const SUBMIT: &str = "POST /v1.0/me/sendMail";

fn sending() -> (ScratchDir, Engine, GraphAccount) {
    let root = ScratchDir::new("graph-send");
    let engine = block_on(Engine::open_with_secrets(
        &root.path().join("store"),
        Arc::new(FakeSecrets::new()),
    ))
    .unwrap();
    let id = engine.resources().new_uuid_string();
    block_on(engine.account_jobs().stop_account(&id));
    let account = GraphAccount {
        account_id: id,
        tenant: "tenant".into(),
        client: "client".into(),
        object_id: "object".into(),
    };
    let account = block_on(engine.command(move |worker| async move {
        register(
            &worker,
            "sign-in".into(),
            account,
            "Mailbox".into(),
            sender(),
            Secret::new(b"secret".to_vec()),
            true,
        )
        .await?;
        Ok(worker
            .resources()
            .read(graph::graph_accounts)?
            .pop()
            .unwrap())
    }))
    .unwrap();
    (root, engine, account)
}

fn hold(engine: &Engine, account: &GraphAccount) {
    use crate::{ComposeFormat, DraftContent, DraftRecipient, DraftSource};
    let catalog = block_on(engine.compose_catalog(Some(&account.account_id))).unwrap();
    let identity_id = Some(catalog.identities()[0].identity_id().into());
    let draft =
        block_on(engine.create_draft(&engine.new_idempotency_key(), DraftSource::New)).unwrap();
    let content = DraftContent {
        identity_id,
        format: ComposeFormat::Plain,
        plain_flowed: true,
        subject: "hello".into(),
        to: vec![DraftRecipient {
            address: "a@example.test".into(),
            name: None,
        }],
        cc: vec![],
        bcc: vec![DraftRecipient {
            address: "hidden@example.test".into(),
            name: None,
        }],
        body_source: "test body".into(),
        attachments: vec![],
    };
    let saved = block_on(engine.save_draft(
        &engine.new_idempotency_key(),
        draft.draft_id(),
        None,
        content,
    ))
    .unwrap();
    block_on(engine.send_draft(
        &engine.new_idempotency_key(),
        draft.draft_id(),
        saved.revision_id(),
        &[],
    ))
    .unwrap();
}

fn enqueue(engine: &Engine, account: &GraphAccount) {
    hold(engine, account);
    block_on(engine.resources().write(WritePriority::User, |tx| {
        tx.execute(
            "UPDATE send_attempts SET hold_until=0 WHERE state='held'",
            [],
        )
        .unwrap();
        Ok(())
    }))
    .unwrap();
}

#[test]
fn graph_submission_observes_acceptance_refusal_and_lost_reply() {
    use crate::{AttemptState, RecipientState};
    for (response, state) in [
        (Ok(""), AttemptState::Accepted),
        (Err(Error::Rejected), AttemptState::Failed),
        (Err(Error::Network), AttemptState::OutcomeUnknown),
        (
            Err(Error::ThrottleAfterSend(3600)),
            AttemptState::OutcomeUnknown,
        ),
    ] {
        let (_root, engine, account) = sending();
        enqueue(&engine, &account);
        block_on(engine.command(move |worker| async move {
            let mut api =
                Client::scripted(vec![(PROFILE, Ok(SIGNED_IN)), (SUBMIT, response)]).with_sending();
            let (_send, mut stop) = watch::channel(false);
            let result = send::drain(&worker, &account, &mut api, &mut stop, None).await;
            assert_eq!(result.is_err(), state == AttemptState::OutcomeUnknown);
            send::recover(&worker, &account.account_id).await.unwrap();
            // No automatic second POST, even after a lost reply.
            send::drain(&worker, &account, &mut api, &mut stop, None)
                .await
                .unwrap();
            Ok(())
        }))
        .unwrap();
        let out = block_on(engine.out_box()).unwrap();
        let rows = out.live.into_iter().chain(out.history).collect::<Vec<_>>();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].state, state);
        assert_eq!(rows[0].sent_copy, sb_resources::SentCopy::ServerSaves);
        assert_eq!(rows[0].recipients.len(), 2);
        if state == AttemptState::Accepted {
            assert!(
                rows[0]
                    .recipients
                    .iter()
                    .all(|r| r.state == RecipientState::Sent)
            );
        }
        block_on(engine.shutdown()).unwrap();
    }
}

#[test]
fn graph_unsent_submission_requeues_and_retries_once() {
    use crate::AttemptState;

    let (_root, engine, account) = sending();
    enqueue(&engine, &account);
    block_on(engine.command(move |worker| async move {
        let mut api = Client::scripted(vec![
            (PROFILE, Ok(SIGNED_IN)),
            (SUBMIT, Err(Error::NotSent)),
            (PROFILE, Ok(SIGNED_IN)),
            (SUBMIT, Ok("")),
        ])
        .with_sending();
        let (_send, mut stop) = watch::channel(false);

        let first = send::drain(&worker, &account, &mut api, &mut stop, None).await;
        assert!(matches!(first, Err(Failure::Remote(Error::NotSent))));
        let id = account.account_id.clone();
        let after = worker
            .blocking(move |r| {
                r.read(|tx| {
                    tx.query_row(
                        "SELECT state, graph_requested_at FROM send_attempts WHERE account_id=?1",
                        [&id],
                        |row| Ok((row.get::<_, String>(0)?, row.get::<_, Option<i64>>(1)?)),
                    )
                    .map_err(|e| StoreError::internal(e.to_string()))
                })
            })
            .await??;
        assert_eq!(after, ("queued".to_owned(), None));

        send::drain(&worker, &account, &mut api, &mut stop, None)
            .await
            .unwrap();
        Ok(())
    }))
    .unwrap();
    let out = block_on(engine.out_box()).unwrap();
    let rows = out.live.into_iter().chain(out.history).collect::<Vec<_>>();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].state, AttemptState::Accepted);
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn graph_recovery_respects_the_request_boundary() {
    let (_root, engine, account) = sending();
    enqueue(&engine, &account);
    block_on(engine.command(move |worker| async move {
        let now = worker.resources().now();
        let id = account.account_id.clone();
        worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                sb_resources::queue_due_held(tx, now)?;
                let first = sb_resources::claim_send_attempt(tx, &id, now)?.unwrap();
                graph::recover_submissions(tx, &id, now)?;
                let second = sb_resources::claim_send_attempt(tx, &id, now)?.unwrap();
                assert_eq!(first, second);
                assert!(graph::commit_submission(tx, &first.attempt_id, now)?);
                assert!(!graph::commit_submission(tx, &first.attempt_id, now)?);
                Ok(())
            })
            .await?;
        send::recover(&worker, &account.account_id).await.unwrap();
        Ok(())
    }))
    .unwrap();
    assert_eq!(
        block_on(engine.out_box()).unwrap().live[0].state,
        crate::AttemptState::OutcomeUnknown
    );
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn graph_schedules_an_immediate_pass_when_a_send_backlog_remains() {
    let (_root, engine, account) = sending();
    // One sync drains at most 32 attempts: two batches of 16. Leave a
    // thirty-third ready attempt behind, as a long Out Box would.
    block_on(engine.command(move |worker| async move {
        let id = account.account_id.clone();
        let queued_account = id.clone();
        let now = worker.resources().now();
        let route_account = id.clone();
        let route = worker
            .blocking(move |r| {
                r.read(|tx| {
                    tx.query_row(
                        "SELECT i.identity_id, i.email
                         FROM accounts a JOIN identities i ON i.account_id = a.account_id
                         WHERE a.account_id = ?1 AND i.is_default = 1",
                        [&route_account],
                        |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
                    )
                    .map_err(|e| StoreError::internal(e.to_string()))
                })
            })
            .await??;
        let write_id = id.clone();
        let write_route = route.clone();
        worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                tx.execute(
                    "WITH RECURSIVE n(i) AS (
                       VALUES (0) UNION ALL SELECT i + 1 FROM n WHERE i < 32
                     )
                     INSERT INTO drafts
                       (draft_id, state, current_revision_id, created_at, updated_at)
                     SELECT 'd' || i, 'queued', 'r' || i, 0, 0 FROM n",
                    [],
                )
                .map_err(|e| sb_resources::StoreError::internal(e.to_string()))?;
                tx.execute(
                    "WITH RECURSIVE n(i) AS (
                       VALUES (0) UNION ALL SELECT i + 1 FROM n WHERE i < 32
                     )
                     INSERT INTO draft_revisions
                       (revision_id, draft_id, seq, account_id, identity_id, compose_format,
                        plain_flowed, subject, to_json, cc_json, bcc_json, body_source,
                        attachments_json, created_at)
                     SELECT 'r' || i, 'd' || i, 1, ?1, ?2, 'plain', 1, 's',
                            '[]', '[]', '[]', 'b', '[]', 0 FROM n",
                    [write_id.as_str(), write_route.0.as_str()],
                )
                .map_err(|e| sb_resources::StoreError::internal(e.to_string()))?;
                tx.execute(
                    "WITH RECURSIVE n(i) AS (
                       VALUES (0) UNION ALL SELECT i + 1 FROM n WHERE i < 32
                     )
                     INSERT INTO send_attempts
                       (attempt_id, draft_id, revision_id, account_id, config_generation,
                        identity_id, mime_sha256, message_id_header, envelope_from, state,
                        sent_copy, created_at, updated_at)
                     SELECT 'a' || i, 'd' || i, 'r' || i, ?1,
                            (SELECT config_generation FROM accounts WHERE account_id = ?1),
                            ?2, 'sha', 'm', ?3,
                            'queued', 'server_saves', i, i FROM n",
                    [
                        write_id.as_str(),
                        write_route.0.as_str(),
                        write_route.1.as_str(),
                    ],
                )
                .map_err(|e| sb_resources::StoreError::internal(e.to_string()))?;
                for _ in 0..32 {
                    assert!(sb_resources::claim_send_attempt(tx, &queued_account, now)?.is_some());
                }
                Ok(())
            })
            .await?;
        assert_eq!(send::delay(&worker, &id, true).await, 0);
        assert_eq!(
            send::delay(&worker, &id, false).await,
            POLL,
            "a read-only grant must not turn ready mail into a busy loop"
        );
        Ok(())
    }))
    .unwrap();
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn graph_refuses_a_changed_address_before_submitting() {
    let (_root, engine, account) = sending();
    enqueue(&engine, &account);
    block_on(engine.command(move |worker| async move {
        let mut api = Client::scripted(vec![(
            PROFILE,
            Ok(r#"{"id":"object","userPrincipalName":"login","mail":"changed@example.org"}"#),
        )])
        .with_sending();
        let (_send, mut stop) = watch::channel(false);
        assert!(matches!(
            send::drain(&worker, &account, &mut api, &mut stop, None).await,
            Err(Failure::Remote(Error::Access))
        ));
        Ok(())
    }))
    .unwrap();
    assert_eq!(
        block_on(engine.out_box()).unwrap().live[0].state,
        crate::AttemptState::Failed
    );
    block_on(engine.shutdown()).unwrap();
}

#[test]
fn undo_send_cancels_a_graph_hold_without_a_request() {
    let (_root, engine, account) = sending();
    hold(&engine, &account);
    let out = block_on(engine.out_box()).unwrap();
    let attempt = &out.live[0];
    assert_eq!(attempt.state, crate::AttemptState::Held);
    block_on(engine.cancel_send(&engine.new_idempotency_key(), &attempt.attempt_id)).unwrap();
    block_on(engine.command(move |worker| async move {
        let mut api = Client::scripted(vec![]).with_sending();
        let (_send, mut stop) = watch::channel(false);
        send::drain(&worker, &account, &mut api, &mut stop, None)
            .await
            .unwrap();
        Ok(())
    }))
    .unwrap();
    assert_eq!(
        block_on(engine.out_box()).unwrap().history[0].state,
        crate::AttemptState::Cancelled
    );
    block_on(engine.shutdown()).unwrap();
}

/// A sign-in at the address that any organization shares names no
/// tenant: the account does, and only one canonical ID counts.
#[test]
fn the_account_names_its_organization() {
    const ORGANIZATION: &str = "/v1.0/organization?$select=id";
    for (answer, expected) in [
        (
            r#"{"value":[{"id":"3F2B1A0C-1111-2222-3333-444455556666","displayName":null}]}"#,
            Ok("3f2b1a0c-1111-2222-3333-444455556666".to_owned()),
        ),
        (r#"{"value":[]}"#, Err(Error::Invalid)),
        (r#"{"value":[{"id":"../common"}]}"#, Err(Error::Invalid)),
        (
            r#"{"value":[{"id":"3f2b1a0c-1111-2222-3333-444455556666"},{"id":"9a8b7c6d-5555-6666-7777-888899990000"}]}"#,
            Err(Error::Invalid),
        ),
    ] {
        let mut api = Client::scripted(vec![(ORGANIZATION, Ok(answer))]);
        assert_eq!(block_on(api.organization()), expected, "{answer}");
    }
    let mut api = Client::scripted(vec![(ORGANIZATION, Err(Error::Access))]);
    assert_eq!(block_on(api.organization()), Err(Error::Access));
}
