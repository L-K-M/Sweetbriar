//! What depends on an answer (spec/05 "Answers"): which attempts are
//! looked at, which mail may answer, and what each outcome stores.

use super::*;

/// The seed draft, answering a stored message from `a@x.net`, and one
/// from each of the user's own address and another sender.
fn seed_reply(store: &Store) {
    seed(store);
    let at = now().as_millis();
    writing(store, move |tx| {
        tx.execute_batch(&format!(
            r#"INSERT INTO mailboxes (mailbox_id, account_id, remote_name, role, kind, selectable,
                                    sync_state)
               VALUES (1, 'acct', 'Inbox', 'inbox', 'folder', 1, 'synced');
             INSERT INTO logical_messages (message_id, account_id, provider_key, created_at)
               VALUES (1, 'acct', 'asked', 0), (2, 'acct', 'mine', 0), (3, 'acct', 'theirs', 0);
             INSERT INTO message_headers (message_id, header_message_id, subject, from_json,
                                          references_json, raw_fields, fetched_at)
               VALUES (1, 'asked@x.net', 's', '[{{"address":"a@x.net"}}]', NULL, x'', 0),
                      (2, 'mine@example.test', 's', '[{{"address":"Me@Example.test"}}]', NULL,
                       x'', 0),
                      (3, 'theirs@x.net', 'Re: s', '[{{"address":"a@x.net"}}]',
                       '["asked@x.net"]', x'', 0);
             INSERT INTO occurrences (occurrence_id, mailbox_id, account_id, message_id,
                                      first_seen_at, last_seen_at, state)
               VALUES (1, 1, 'acct', 1, 0, 0, 'present'), (2, 1, 'acct', 2, 0, 0, 'present'),
                      (3, 1, 'acct', 3, 0, 0, 'present');
             INSERT INTO d_list_rows (occurrence_id, mailbox_id, mailbox_role, account_id,
                sort_date, message_id, unread, flagged, has_attachments, representative)
               VALUES (1, 1, 'inbox', 'acct', {before}, 1, 0, 0, 0, 1),
                      (2, 1, 'inbox', 'acct', {after}, 2, 0, 0, 0, 1),
                      (3, 1, 'inbox', 'acct', {after}, 3, 0, 0, 0, 1);
             UPDATE drafts SET reply_to_occurrence_id = 1 WHERE draft_id = 'd1';"#,
            before = at - 60_000,
            after = at + 60_000,
        ))
        .map_err(|e| StoreError::internal(e.to_string()))?;
        Ok(())
    });
}

fn schedule_unanswered(store: &Store, send_at: Timestamp) -> Result<(), StoreError> {
    let object = publish(store);
    let scheduled = attempt(&object);
    let schedule = SendSchedule {
        at: send_at,
        unless_answered: true,
    };
    block_on(store.write(WritePriority::User, move |tx| {
        schedule_send(tx, &scheduled, &object, schedule, 7, now())
    }))
}

fn due(store: &Store, at: Timestamp) -> Vec<ReplyWatch> {
    reading(store, move |tx| due_reply_watches(tx, "acct", at))
}

fn settled(store: &Store, watch: ReplyWatch, answered: bool, at: Timestamp) {
    writing(store, move |tx| {
        settle_reply_watch(tx, &watch, answered, at)
    });
}

/// The attempt, accepted at `now()`.
fn sent(store: &Store) {
    seed(store);
    let object = publish(store);
    let queued = attempt(&object);
    writing(store, move |tx| {
        send_draft(tx, &queued, &object, 7, now())?;
        tx.execute_batch(&format!(
            "UPDATE send_attempts SET state = 'accepted', proton_draft_id = 'p1',
                send_requested_at = {}",
            now().as_millis() + 999
        ))
        .map_err(|e| StoreError::internal(e.to_string()))
    });
}

#[test]
fn only_a_reply_can_depend_on_an_answer() {
    let (_scratch, _paths, store) = scratch();
    seed(&store);
    let refused = schedule_unanswered(&store, later(HOUR_MS)).unwrap_err();
    assert!(
        matches!(refused, StoreError::InvalidInput { .. }),
        "{refused:?}"
    );
}

#[test]
fn a_due_send_that_depends_on_an_answer_is_decided_not_queued() {
    let (_scratch, _paths, store) = scratch();
    seed_reply(&store);
    schedule_unanswered(&store, later(HOUR_MS)).unwrap();
    assert!(due(&store, later(HOUR_MS - 1)).is_empty());
    writing(&store, |tx| {
        assert_eq!(queue_due_held(tx, later(HOUR_MS))?, 0);
        Ok(())
    });

    let watch = due(&store, later(HOUR_MS)).remove(0);
    assert_eq!(watch.kind, ReplyWatchKind::CancelIfAnswered);
    assert!(!watch.asks_user);
    assert_eq!(watch.message_ids, ["asked@x.net"]);
    assert_eq!(watch.recipients, ["a@x.net", "b@y.net"]);
    settled(&store, watch, false, later(HOUR_MS));
    assert_eq!(state_of_a1(&store), "queued");
}

#[test]
fn an_answered_send_is_cancelled_and_its_draft_kept() {
    let (_scratch, _paths, store) = scratch();
    seed_reply(&store);
    schedule_unanswered(&store, later(HOUR_MS)).unwrap();
    let watch = due(&store, later(HOUR_MS)).remove(0);
    settled(&store, watch, true, later(HOUR_MS));
    assert_eq!(state_of_a1(&store), "cancelled");
    assert_eq!(one(&store, "SELECT state FROM drafts"), "editing");
    let row = reading(&store, |tx| out_box(tx, later(HOUR_MS)))
        .history
        .remove(0);
    assert_eq!(row.answered_at, Some(later(HOUR_MS)));
}

/// A missed send still waits for the user, unless an answer settles it.
#[test]
fn a_missed_send_is_never_queued_for_want_of_an_answer() {
    let (_scratch, _paths, store) = scratch();
    seed_reply(&store);
    schedule_unanswered(&store, later(HOUR_MS)).unwrap();
    let watch = due(&store, later(6 * HOUR_MS)).remove(0);
    assert!(watch.asks_user);
    settled(&store, watch.clone(), false, later(6 * HOUR_MS));
    assert_eq!(state_of_a1(&store), "held");
    settled(&store, watch, true, later(6 * HOUR_MS));
    assert_eq!(state_of_a1(&store), "cancelled");
}

#[test]
fn only_others_newer_mail_may_answer() {
    let (_scratch, _paths, store) = scratch();
    seed_reply(&store);
    let mail = reading(&store, |tx| mail_from_others_since(tx, now(), now()));
    assert_eq!(
        mail,
        [PossibleAnswer {
            from: "a@x.net".to_owned(),
            subject: Some("Re: s".to_owned()),
            names: vec!["asked@x.net".to_owned()],
            may_be_automatic: false,
        }]
    );
}

/// An automatic reply is left out. A message that can't be told yet is
/// marked, but only while its body may still come.
#[test]
fn automatic_mail_is_left_out_and_unread_headers_are_waited_for() {
    let (_scratch, _paths, store) = scratch();
    seed_reply(&store);
    let mail = |sql: &'static str| {
        writing(&store, move |tx| {
            tx.execute_batch(sql)
                .map_err(|e| StoreError::internal(e.to_string()))
        });
        reading(&store, |tx| mail_from_others_since(tx, now(), now()))
            .iter()
            .map(|message| message.may_be_automatic)
            .collect::<Vec<_>>()
    };
    let nothing: [bool; 0] = [];

    assert_eq!(
        mail("UPDATE message_headers SET automatic = 1 WHERE message_id = 3"),
        nothing
    );
    assert_eq!(
        mail("UPDATE message_headers SET automatic = 0 WHERE message_id = 3"),
        [false]
    );
    // First seen long ago, it says all it ever will.
    assert_eq!(
        mail("UPDATE message_headers SET automatic = NULL WHERE message_id = 3"),
        [false]
    );
    assert_eq!(
        mail("UPDATE occurrences SET first_seen_at = 9000000000000 WHERE message_id = 3"),
        [true]
    );
    assert_eq!(
        mail(
            "INSERT INTO proton_body_failures (message_id, reason, attempts, key_generation, last_at)
             SELECT 3, 'decrypt', 1, 1, 0"
        ),
        [false],
        "its body can't be read"
    );
}

#[test]
fn a_reminder_waits_asks_and_ends_with_an_answer() {
    let (_scratch, _paths, store) = scratch();
    sent(&store);
    let remind = |at: Option<Timestamp>| {
        writing(&store, move |tx| set_reply_reminder(tx, "a1", at, now()));
    };
    remind(Some(later(HOUR_MS)));
    assert!(due(&store, later(HOUR_MS - 1)).is_empty());
    let watch = due(&store, later(HOUR_MS)).remove(0);
    assert_eq!(watch.kind, ReplyWatchKind::Reminder);
    assert_eq!(watch.message_ids, ["m@example.test"]);
    assert_eq!(watch.since.as_millis() % 1000, 0, "a provider's precision");
    settled(&store, watch, false, later(HOUR_MS));

    // Even once the history has forgotten the message.
    let much_later = later(40 * 24 * HOUR_MS);
    let row = reading(&store, move |tx| out_box(tx, much_later))
        .live
        .remove(0);
    assert!(row.unanswered);
    let watch = due(&store, much_later).remove(0);
    assert!(watch.asks_user);
    settled(&store, watch, true, much_later);
    assert!(due(&store, much_later).is_empty());
    assert!(
        reading(&store, move |tx| out_box(tx, much_later))
            .live
            .is_empty()
    );

    remind(Some(later(2 * HOUR_MS)));
    assert_eq!(due(&store, later(2 * HOUR_MS)).len(), 1);
    remind(None);
    assert!(due(&store, later(2 * HOUR_MS)).is_empty());
}

/// "In an hour, if nobody replies" counts from the sending, not from the
/// time that was planned for it.
#[test]
fn a_reminder_moves_with_a_send_the_user_brought_forward_or_put_off() {
    for sent_at in [HOUR_MS / 2, 9 * HOUR_MS] {
        let (_scratch, _paths, store) = scratch();
        seed_reply(&store);
        schedule_unanswered(&store, later(HOUR_MS)).unwrap();
        writing(&store, move |tx| {
            set_reply_reminder(tx, "a1", Some(later(2 * HOUR_MS)), now())?;
            send_scheduled_now(tx, "a1", later(sent_at))
        });
        let row = reading(&store, move |tx| out_box(tx, later(sent_at)))
            .live
            .remove(0);
        assert_eq!(row.remind_at, Some(later(sent_at + HOUR_MS)));
    }
}

#[test]
fn a_message_that_was_not_sent_has_no_reminder() {
    let (_scratch, _paths, store) = scratch();
    seed(&store);
    schedule(&store, later(HOUR_MS)).unwrap();
    writing(&store, |tx| cancel_send(tx, "a1", now()));
    let refused = block_on(store.write(WritePriority::User, |tx| {
        set_reply_reminder(tx, "a1", Some(later(HOUR_MS)), now())
    }))
    .unwrap_err();
    assert!(
        matches!(refused, StoreError::Conflict { .. }),
        "{refused:?}"
    );
    writing(&store, |tx| set_reply_reminder(tx, "a1", None, now()));
}
