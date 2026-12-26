//! The memory soak (spec/11 "Soak"): one app session's work, over and
//! over on an archive that doesn't grow, must not hold more memory at the
//! end than after it warmed up.
//!
//! `SB_SOAK_SECONDS` sets the length. The nightly run makes thousands of
//! rounds, so that some 10 KB lost in each fails it.

use std::time::{Duration, Instant};

use super::events::until;
use super::*;
use crate::search::{ParseContext, SearchScope, SearchSort, SearchSpec};
use crate::{Anchor, BodyKind, WindowSpec};

use sb_test_support::FakeMessage;

const MESSAGES: usize = 120;
const DEFAULT_SECONDS: u64 = 60;

/// What the resident size may gain between the second quarter of the run
/// and the last. The allocator and SQLite's page caches move it by a few
/// MB either way.
const ALLOWED_GROWTH_KIB: i64 = 24 * 1024;

/// Every round leaves a receipt and an intent for a flag change, which the
/// archive keeps, so only some rounds make one.
const ROUNDS_PER_FLAG_CHANGE: usize = 25;

fn message(index: usize, read: bool) -> FakeMessage {
    let message = FakeMessage::new(&format!("m{index}"))
        .with_time(1_000 + index as i64)
        .with_subject(&format!("Invoice {index}"))
        .with_body(
            "text/html",
            format!("<p>Invoice <b>{index}</b></p>{}", "<p>Text</p>".repeat(200)).as_bytes(),
        )
        .with_labels(&["0", "5"]);
    if read { message.read() } else { message }
}

/// Wait until every body is here and searchable. The worker paces its
/// fetches, so this takes longer than one event does.
async fn all_indexed(h: &Harness) {
    let db = h.scratch.path().join("store/state.sqlite");
    let indexed = || {
        count_rows(
            &db,
            "SELECT COUNT(*) FROM d_search_docs WHERE state = 'indexed'",
        )
    };
    let deadline = Instant::now() + Duration::from_secs(300);
    while indexed() < MESSAGES as i64 {
        assert!(Instant::now() < deadline, "{} indexed", indexed());
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// The process's resident size, asked of `ps` so that it is the same
/// question on every system.
fn resident_kib() -> i64 {
    let output = std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &std::process::id().to_string()])
        .output()
        .expect("ps runs");
    String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse()
        .expect("ps answers a number of KiB")
}

fn median(samples: &[i64]) -> i64 {
    let mut sorted = samples.to_vec();
    sorted.sort_unstable();
    sorted[sorted.len() / 2]
}

/// What a user and the server do in one round.
async fn round(h: &Harness, inbox: i64, number: usize) {
    // The server reports a change; the worker applies it.
    let changed = number % MESSAGES;
    let read = (number / MESSAGES).is_multiple_of(2);
    h.server.update_message(USER, message(changed, read));
    until(
        h,
        &format!(
            "occurrences o JOIN logical_messages l USING (message_id)
             JOIN mailboxes m USING (mailbox_id)
             WHERE l.provider_key = 'm{changed}' AND m.mailbox_id = {inbox}
               AND o.f_seen = {}",
            i32::from(read)
        ),
        1,
    )
    .await;
    h.server.forget_history();

    let window = h
        .core
        .open_window(WindowSpec::Mailbox(inbox), Anchor::Top, 50)
        .await
        .expect("the Inbox opens");
    assert_eq!(window.rows.len(), 50);
    for row in window.rows.iter().take(3) {
        let body = h
            .core
            .open_body(row.message_id, BodyKind::SanitizedHtml)
            .await
            .expect("the message opens");
        h.core.release_lease(&body.lease_id);
        h.core
            .reading_document(row.message_id)
            .await
            .expect("the reading view opens");
    }
    if number.is_multiple_of(ROUNDS_PER_FLAG_CHANGE) {
        let flagged = window.rows[0].flagged;
        let star = vec!["\\Flagged".to_owned()];
        let (add, remove) = if flagged {
            (vec![], star)
        } else {
            (star, vec![])
        };
        h.core
            .set_flags(
                &format!("star-{number}"),
                crate::MessageSelection::OccurrenceIds(vec![window.rows[0].occurrence_id]),
                add,
                remove,
            )
            .await
            .expect("the star changes");
    }
    h.core.close_window(window.window_id).await;

    for text in ["inv", "invo", "invoice"] {
        let query_json = h
            .core
            .parse_search(
                text.to_owned(),
                ParseContext {
                    tz: "Europe/Zurich".to_owned(),
                    clock: 1_000_000,
                    typing: true,
                },
            )
            .await
            .expect("the search parses");
        let results = h
            .core
            .open_window(
                WindowSpec::Search(SearchSpec {
                    query_json,
                    scope: SearchScope::All,
                    sort: SearchSort::Relevance,
                }),
                Anchor::Top,
                50,
            )
            .await
            .expect("the search opens");
        assert_eq!(results.rows.len(), 50, "{text}");
        h.core.close_window(results.window_id).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "takes a minute or more; the nightly soak job runs it"]
async fn a_long_session_keeps_its_memory() {
    let seconds = std::env::var("SB_SOAK_SECONDS")
        .map(|value| value.parse().expect("SB_SOAK_SECONDS is a number"))
        .unwrap_or(DEFAULT_SECONDS);
    let h = setup(vec![TestAccount::new(USER, PASSWORD)]).await;
    for index in 0..MESSAGES {
        h.server.add_message(USER, message(index, false));
    }
    let (_, state) = begin(&h, "soak").await;
    listed(&h.core, &account_id(&state)).await;
    all_indexed(&h).await;
    let inbox = count_rows(
        &h.scratch.path().join("store/state.sqlite"),
        "SELECT mailbox_id FROM mailboxes WHERE role = 'inbox'",
    );

    let length = Duration::from_secs(seconds);
    let start = Instant::now();
    let mut samples: Vec<(Duration, i64)> = Vec::new();
    let mut rounds = 0;
    while start.elapsed() < length {
        round(&h, inbox, rounds).await;
        rounds += 1;
        samples.push((start.elapsed(), resident_kib()));
    }
    let between = |from: Duration, to: Duration| -> Vec<i64> {
        samples
            .iter()
            .filter(|(at, _)| (from..to).contains(at))
            .map(|(_, kib)| *kib)
            .collect()
    };
    let warm = median(&between(length / 4, length / 2));
    let last = median(&between(length / 4 * 3, Duration::MAX));
    println!(
        "{{\"seconds\":{seconds},\"rounds\":{rounds},\"warm_kib\":{warm},\"last_kib\":{last}}}"
    );
    h.core.shutdown().await;
    assert!(
        last - warm <= ALLOWED_GROWTH_KIB,
        "{rounds} rounds took the resident size from {warm} to {last} KiB"
    );
}
