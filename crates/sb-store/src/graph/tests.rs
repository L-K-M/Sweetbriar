use super::*;
use crate::ObjectStore;
use crate::testing::{reading, scratch_paths, test_seams, writing};
use sb_test_support::real_fs;

#[test]
fn graph_replay_moves_and_account_isolation() {
    let (_scratch, paths) = scratch_paths("graph-mail");
    let store = crate::open(&paths, &test_seams(real_fs())).unwrap();
    let now = Timestamp::from_millis(1000);
    let mime = &b"Subject: test\r\n\r\nbody"[..];
    for account in ["a", "b"] {
        let object = store.objects().publish(mime).unwrap();
        writing(&store, move |tx| {
            let registration = GraphAccount {
                account_id: account.into(),
                tenant: "tenant".into(),
                client: "client".into(),
                object_id: account.into(),
            };
            connect_graph(tx, &registration, "Example", now)?;
            connect_graph(tx, &registration, "Example", now)?;
            let inbox = graph_mailbox(tx, account, "in", "Inbox", true)?;
            let other = graph_mailbox(tx, account, "second", "Inbox", false)?;
            assert_ne!(inbox.id, other.id);
            let mut m = GraphMessage {
                account: account.into(),
                mailbox: inbox.id,
                key: "same".into(),
                read: Some(false),
                starred: Some(false),
                draft: Some(false),
            };
            assert!(!update_graph_message(tx, &m, now)?);
            let summary = ImportSummary {
                parser_version: 2,
                subject: Some("test".into()),
                ..Default::default()
            };
            insert_graph_message(tx, &m, &object, &summary, now)?;
            insert_graph_message(tx, &m, &object, &summary, now)?;
            graph_checkpoint(tx, inbox.id, Some("after"), true)?;
            assert_eq!(
                graph_mailbox(tx, account, "in", "Renamed", true)?
                    .cursor
                    .as_deref(),
                Some("after")
            );
            if account == "a" {
                tx.execute(
                    "UPDATE occurrences SET state='vanished' WHERE account_id='a'",
                    [],
                )
                .unwrap();
                m.mailbox = other.id;
                m.starred = Some(true);
                m.read = Some(true);
                m.draft = None;
                assert!(update_graph_message(tx, &m, now)?);
            }
            m.key = "Same".into();
            assert!(!update_graph_message(tx, &m, now)?);
            Ok(())
        });
    }
    reading(&store, |tx| {
        assert_eq!(graph_accounts(tx)?.len(), 2);
        for (table, expected) in [
            ("acquisitions", 1),
            ("acquisition_sources", 2),
            ("d_list_rows", 2),
            ("d_index_queue", 1),
        ] {
            assert_eq!(
                tx.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r
                    .get::<_, i64>(0))
                    .unwrap(),
                expected
            );
        }
        assert_eq!(
            tx.query_row(
                "SELECT count(*) FROM d_list_rows WHERE
            (account_id='a' AND unread=0 AND flagged=1 AND mailbox_role IS NULL)
            OR (account_id='b' AND unread=1 AND flagged=0 AND mailbox_role='inbox')",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            2
        );
        Ok(())
    });
}

#[test]
fn restored_accounts_start_fresh_on_resume_or_sign_in() {
    let (_scratch, paths) = scratch_paths("graph-restore");
    let store = crate::open(&paths, &test_seams(real_fs())).unwrap();
    let now = Timestamp::from_millis(1000);
    writing(&store, move |tx| {
        let mut registration = GraphAccount {
            account_id: "local".into(),
            tenant: "tenant".into(),
            client: "first".into(),
            object_id: "user".into(),
        };
        connect_graph(tx, &registration, "Example", now)?;
        let mailbox = graph_mailbox(tx, "local", "in", "Inbox", true)?;
        for resume in [true, false] {
            graph_checkpoint(tx, mailbox.id, Some("stale"), true)?;
            tx.execute(
                "UPDATE accounts SET state='paused', restore_pending=1 WHERE account_id='local'",
                [],
            )
            .unwrap();
            if resume {
                crate::accounts::resume_account(tx, "local")?;
            } else {
                registration.account_id = graph_id(tx, "tenant", "user")?.unwrap();
                registration.client = "second".into();
                connect_graph(tx, &registration, "Example", now)?;
            }
            assert!(
                graph_mailbox(tx, "local", "in", "Inbox", true)?
                    .cursor
                    .is_none()
            );
            let active = graph_accounts(tx)?;
            assert_eq!(active.len(), 1);
            assert_eq!(active[0].account_id, "local");
            assert_eq!(active[0].client, registration.client);
        }
        graph_attention(tx, "local", "test")?;
        assert!(graph_accounts(tx)?.is_empty());
        Ok(())
    });
}

#[test]
fn graph_filing_keeps_one_occurrence_through_delta_and_undo() {
    use crate::intents::*;
    let (_scratch, paths) = scratch_paths("graph-filing");
    let store = crate::open(&paths, &test_seams(real_fs())).unwrap();
    let now = Timestamp::from_millis(1000);
    let object = store
        .objects()
        .publish(&b"Subject: Move\r\n\r\nHello"[..])
        .unwrap();
    writing(&store, move |tx| {
        let account = GraphAccount {
            account_id: "a".into(),
            tenant: "t".into(),
            client: "c".into(),
            object_id: "o".into(),
        };
        connect_graph(tx, &account, "Example", now)?;
        let inbox = graph_mailbox(tx, "a", "in", "Inbox", true)?.id;
        let archive = graph_mailbox(tx, "a", "arch", "Archiv", false)?.id;
        let m = GraphMessage {
            account: "a".into(),
            mailbox: inbox,
            key: "opaque".into(),
            read: Some(false),
            starred: Some(false),
            draft: Some(false),
        };
        insert_graph_message(
            tx,
            &m,
            &object,
            &ImportSummary {
                parser_version: 2,
                ..Default::default()
            },
            now,
        )?;
        let (oid, mid): (i64, i64) = tx
            .query_row(
                "SELECT occurrence_id,message_id FROM occurrences",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        let filing = Filing::Move {
            to_mailbox_id: archive,
        };
        tx.execute("UPDATE graph_accounts SET can_file=0", [])
            .unwrap();
        assert!(matches!(
            filing_target(tx, "a", filing),
            Err(StoreError::InvalidInput { .. })
        ));
        connect_graph(tx, &account, "Example", now)?;
        assert!(super::filing_account(tx, "a")?);
        plan_filing(
            tx,
            "a",
            &[mid],
            filing,
            IntentOrigin::User,
            1000,
            &mut || "one".into(),
        )?;
        let change = FlagChange {
            flag: IntentFlag::Seen,
            set: true,
        };
        plan_flag_intents(
            tx,
            "a",
            &[mid],
            change,
            IntentOrigin::User,
            1001,
            &mut || "two".into(),
        )?;
        let snapshot = || {
            tx.query_row(
                "SELECT count(*),occurrence_id,mailbox_id,f_seen FROM occurrences",
                [],
                |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, bool>(3)?,
                    ))
                },
            )
            .unwrap()
        };
        update_graph_message(tx, &m, now)?;
        assert_eq!(snapshot(), (1, oid, archive, true));
        let claimed = claim_next_intent(tx, "a", 1002)?.unwrap();
        assert!(
            matches!(claimed.action,IntentAction::Move {to,from:Some(from),..} if to=="arch" && from=="in")
        );
        finish_intent_done(tx, "one", 1003)?;
        plan_move_undo(tx, &move_for_undo(tx, "one")?.unwrap(), 1004, &mut || {
            "three".into()
        })?;
        assert_eq!(snapshot(), (1, oid, inbox, true));
        cancel_intents(tx, &["three".into(), "two".into()], 1005)?;
        assert_eq!(snapshot(), (1, oid, archive, false));
        Ok(())
    });
}

#[test]
fn graph_delta_removal_vanishes_only_the_reporting_mailbox_and_revives_on_move() {
    let (_scratch, paths) = scratch_paths("graph-vanish");
    let store = crate::open(&paths, &test_seams(real_fs())).unwrap();
    let now = Timestamp::from_millis(1000);
    let object = store
        .objects()
        .publish(&b"Subject: Move\r\n\r\nHello"[..])
        .unwrap();
    writing(&store, move |tx| {
        let account = GraphAccount {
            account_id: "a".into(),
            tenant: "t".into(),
            client: "c".into(),
            object_id: "o".into(),
        };
        connect_graph(tx, &account, "Example", now)?;
        let inbox = graph_mailbox(tx, "a", "in", "Inbox", true)?.id;
        let archive = graph_mailbox(tx, "a", "arch", "Archive", false)?.id;
        let mut message = GraphMessage {
            account: "a".into(),
            mailbox: inbox,
            key: "opaque".into(),
            read: Some(false),
            starred: Some(false),
            draft: Some(false),
        };
        insert_graph_message(
            tx,
            &message,
            &object,
            &ImportSummary {
                parser_version: 2,
                ..Default::default()
            },
            now,
        )?;
        let occurrence = || {
            tx.query_row(
                "SELECT state,mailbox_id FROM occurrences WHERE account_id='a'",
                [],
                |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?)),
            )
            .unwrap()
        };
        let listed = || {
            tx.query_row("SELECT count(*) FROM d_list_rows", [], |row| {
                row.get::<_, i64>(0)
            })
            .unwrap()
        };
        assert_eq!(occurrence(), ("present".into(), inbox));
        assert_eq!(listed(), 1);

        vanish_graph_messages(tx, "a", inbox, &["opaque".into()])?;
        assert_eq!(occurrence(), ("vanished".into(), inbox));
        assert_eq!(listed(), 0);
        assert_eq!(
            tx.query_row("SELECT count(*) FROM logical_messages", [], |row| {
                row.get::<_, i64>(0)
            })
            .unwrap(),
            1,
            "the archived logical message stays"
        );

        message.mailbox = archive;
        assert!(update_graph_message(tx, &message, now)?);
        assert_eq!(occurrence(), ("present".into(), archive));
        assert_eq!(listed(), 1);

        message.mailbox = inbox;
        assert!(update_graph_message(tx, &message, now)?);
        // Destination updates first; the source's delayed removal must
        // not undo the move.
        message.mailbox = archive;
        assert!(update_graph_message(tx, &message, now)?);
        vanish_graph_messages(tx, "a", inbox, &["opaque".into()])?;
        assert_eq!(occurrence(), ("present".into(), archive));
        assert_eq!(listed(), 1);
        Ok(())
    });
}

#[test]
fn graph_removed_folder_is_marked_gone_and_revives_when_listed_again() {
    let (_scratch, paths) = scratch_paths("graph-folder-gone");
    let store = crate::open(&paths, &test_seams(real_fs())).unwrap();
    let now = Timestamp::from_millis(1000);
    writing(&store, move |tx| {
        let account = GraphAccount {
            account_id: "a".into(),
            tenant: "t".into(),
            client: "c".into(),
            object_id: "o".into(),
        };
        connect_graph(tx, &account, "Example", now)?;
        let archive = graph_mailbox(tx, "a", "arch", "Archive", false)?.id;
        graph_checkpoint(tx, archive, Some("folder-delta"), true)?;

        assert!(retire_graph_mailbox(tx, "a", "arch")?);
        assert!(!retire_graph_mailbox(tx, "a", "arch")?);
        let state: (String, Option<String>, bool) = tx
            .query_row(
                "SELECT sync_state,graph_cursor,sync_state='gone' FROM mailboxes
                 WHERE mailbox_id=?1",
                [archive],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .unwrap();
        assert_eq!(state, ("gone".into(), None, true));
        let listed = crate::sidebar::mailboxes(tx, "a")?.unwrap();
        assert!(
            listed
                .mailboxes
                .iter()
                .any(|mailbox| mailbox.mailbox_id == archive && mailbox.gone)
        );

        let revived = graph_mailbox(tx, "a", "arch", "Archive", false)?;
        assert_eq!(revived.id, archive);
        assert!(revived.cursor.is_none());
        let state: String = tx
            .query_row(
                "SELECT sync_state FROM mailboxes WHERE mailbox_id=?1",
                [archive],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(state, "backfilling");
        Ok(())
    });
}
