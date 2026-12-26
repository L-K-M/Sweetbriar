use super::*;
use crate::AccountKind;
use sb_test_support::{FakeSecrets, ScratchDir, SecretOp, block_on};

const INBOX: &str = "/v1.0/me/mailFolders/inbox";
const ROOT: &str = "/v1.0/me/mailFolders/in/messages/delta?$select=id,isRead,isDraft,flag";
const NAME: &str = r#"{"id":"in","displayName":"Inbox"}"#;
const PAGE: &str = r#"{"value":[{"id":"A","isRead":false,"isDraft":false,"flag":{"flagStatus":"flagged"}}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/next?key=x%2By"}"#;
const PARTIAL: &str = r#"{"value":[{"id":"A","isRead":false,"isDraft":false,"flag":{"flagStatus":"flagged"}},{"id":"B","isRead":true,"isDraft":false,"flag":{"flagStatus":"notFlagged"}}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/next?key=x%2By"}"#;
const AFTER: &str = r#"{"value":[{"id":"A","isRead":true,"isDraft":false,"flag":{"flagStatus":"notFlagged"}},{"id":"A","@removed":{"reason":"deleted"}}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/after"}"#;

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
    assert_eq!((mailboxes[0].total, mailboxes[0].unread), (1, 0));
    assert_eq!(
        block_on(engine.connect_graph("receipt", String::new(), String::new(), vec![], vec![]))
            .unwrap(),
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
    let writes: Vec<_> = secrets
        .recorded()
        .into_iter()
        .filter(|(op, _)| *op == SecretOp::Set)
        .collect();
    assert_eq!(
        (writes[0] == writes[1], &account.condition),
        (true, &crate::AccountCondition::SignInAgain)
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
