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
