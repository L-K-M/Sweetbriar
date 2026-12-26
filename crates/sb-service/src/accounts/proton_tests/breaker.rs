//! Proton's breaker through the public API (plan M2.15c2, M2.15c3): a
//! mass delete opens an event that holds its messages, their return
//! clears it, and `resolve_breaker_event` keeps and then accepts
//! another; a Refresh's listing withholds what it missed and opens an
//! `epoch_change` when that is too much.

use super::events::{assert_occurrences, until};
use super::*;

use sb_test_support::FakeMessage;

use crate::BreakerResolution;

/// Delete m1 to m51 while the app is closed, then reopen it.
async fn deleted_while_closed(h: Harness) -> Harness {
    h.core.shutdown().await;
    for n in 1..=51 {
        h.server.delete_message(USER, &format!("m{n}"));
    }
    let core = reopen(&h.scratch, &h.secrets, &h.server, &h.clock).await;
    Harness { core, ..h }
}

/// Delete `ids` while the app is closed, with Proton's `Refresh` on the
/// first delete, then reopen it.
async fn refreshed_while_closed(h: Harness, ids: &[String]) -> Harness {
    h.core.shutdown().await;
    h.server.set_refresh_mail(USER);
    for id in ids {
        h.server.delete_message(USER, id);
    }
    let core = reopen(&h.scratch, &h.secrets, &h.server, &h.clock).await;
    Harness { core, ..h }
}

#[tokio::test]
async fn a_refresh_withholds_what_its_listing_missed_and_too_much_opens_an_epoch_change() {
    let h = setup(vec![TestAccount::new(USER, PASSWORD)]).await;
    for n in 1..=60 {
        h.server.add_message(
            USER,
            FakeMessage::new(&format!("m{n}"))
                .with_time(100 + n)
                .with_labels(&["0", "5"]),
        );
    }
    let (_id, state) = begin(&h, "refresh-breaker").await;
    let id = account_id(&state);
    listed(&h.core, &id).await;

    // One listing missing m60 only withholds it.
    let h = refreshed_while_closed(h, &["m60".to_owned()]).await;
    until(&h, "proton_disappearances WHERE confirmed = 0", 1).await;
    until(&h, "proton_accounts WHERE listing_state = 'complete'", 1).await;
    assert_occurrences(
        &h,
        "m60",
        &[("All Mail", "vanish_pending"), ("Inbox", "vanish_pending")],
    );
    assert_eq!(count(&h.scratch, "breaker_events"), 0);

    // The next misses m60 again, which applies, and 51 others: an epoch
    // change holds them.
    let missed: Vec<String> = (1..=51).map(|n| format!("m{n}")).collect();
    let h = refreshed_while_closed(h, &missed).await;
    until(
        &h,
        "breaker_events WHERE kind = 'epoch_change' AND state = 'open'",
        1,
    )
    .await;
    assert_occurrences(
        &h,
        "m60",
        &[("All Mail", "vanished"), ("Inbox", "vanished")],
    );
    assert_occurrences(
        &h,
        "m1",
        &[("All Mail", "vanish_pending"), ("Inbox", "vanish_pending")],
    );
    assert_occurrences(&h, "m52", &[("All Mail", "present"), ("Inbox", "present")]);

    let receipt = h
        .core
        .resolve_breaker_event(
            "accept-epoch",
            &format!("proton-{id}-1"),
            BreakerResolution::Accept,
        )
        .await
        .unwrap();
    assert_eq!(receipt.command, "resolve_breaker_event");
    assert_occurrences(&h, "m1", &[("All Mail", "vanished"), ("Inbox", "vanished")]);
    assert_eq!(count(&h.scratch, "proton_disappearances"), 0);
    // A repeated key answers the stored receipt and resolves nothing
    // again (spec/07 "Commands").
    let replayed = h
        .core
        .resolve_breaker_event(
            "accept-epoch",
            &format!("proton-{id}-1"),
            BreakerResolution::Keep,
        )
        .await
        .unwrap();
    assert_eq!(replayed, receipt);
    assert_eq!(
        count(&h.scratch, "breaker_events WHERE state = 'accepted'"),
        1
    );
}

#[tokio::test]
async fn a_mass_delete_opens_the_breaker_until_it_clears_or_is_resolved() {
    let h = setup(vec![TestAccount::new(USER, PASSWORD)]).await;
    let inbox = |n: i64| {
        FakeMessage::new(&format!("m{n}"))
            .with_time(100 + n)
            .with_labels(&["0", "5"])
    };
    for n in 1..=55 {
        h.server.add_message(USER, inbox(n));
    }
    let (_id, state) = begin(&h, "breaker").await;
    let id = account_id(&state);
    listed(&h.core, &id).await;

    // 51 Inbox messages in one pass: deleted while the app is closed, so
    // no poll splits them.
    let h = deleted_while_closed(h).await;
    until(
        &h,
        "breaker_events WHERE kind = 'bulk_disappearance' AND state = 'open'",
        1,
    )
    .await;
    assert_occurrences(
        &h,
        "m1",
        &[("All Mail", "vanish_pending"), ("Inbox", "vanish_pending")],
    );

    // They come back: the event clears.
    for n in 1..=51 {
        h.server.add_message(USER, inbox(n));
    }
    until(&h, "breaker_events WHERE state = 'cleared'", 1).await;
    assert_occurrences(&h, "m1", &[("All Mail", "present"), ("Inbox", "present")]);

    // Gone again: Keep, then Accept.
    let h = deleted_while_closed(h).await;
    until(&h, "breaker_events WHERE state = 'open'", 1).await;
    let event_id = format!("proton-{id}-2");
    let kept = h
        .core
        .resolve_breaker_event("keep-2", &event_id, BreakerResolution::Keep)
        .await
        .unwrap();
    assert_eq!(kept.command, "resolve_breaker_event");
    assert_eq!(count(&h.scratch, "breaker_events WHERE state = 'kept'"), 1);
    // A repeated key answers the stored receipt; the event stays kept.
    let replayed = h
        .core
        .resolve_breaker_event("keep-2", &event_id, BreakerResolution::Accept)
        .await
        .unwrap();
    assert_eq!(replayed, kept);
    assert_eq!(count(&h.scratch, "breaker_events WHERE state = 'kept'"), 1);
    // A fresh key on a kept event is still a Conflict.
    assert!(matches!(
        h.core
            .resolve_breaker_event("keep-again", &event_id, BreakerResolution::Keep)
            .await,
        Err(CoreError::Conflict { .. })
    ));
    h.core
        .resolve_breaker_event("accept-2", &event_id, BreakerResolution::Accept)
        .await
        .unwrap();
    assert_eq!(
        count(&h.scratch, "breaker_events WHERE state = 'accepted'"),
        1
    );
    // A message that came back reused its occurrences.
    assert_occurrences(&h, "m1", &[("All Mail", "vanished"), ("Inbox", "vanished")]);
    assert!(matches!(
        h.core
            .resolve_breaker_event(
                "accept-unknown",
                "proton-unknown",
                BreakerResolution::Accept
            )
            .await,
        Err(CoreError::NotFound { .. })
    ));
}
