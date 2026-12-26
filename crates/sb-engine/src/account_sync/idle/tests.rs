//! The pass schedule (spec/04 "Pace" and step 8): a full pass first
//! and every 15 minutes or when the mailbox list changed, INBOX on
//! each hint, and an INBOX poll every 60 s only while IDLE is down.

use super::*;

fn idle(live: bool, inbox_hints: u64, list_hints: u64) -> IdleState {
    IdleState {
        live,
        inbox_hints,
        list_hints,
        other_hints: 0,
    }
}

#[test]
fn the_first_pass_is_full_then_inbox_until_the_full_interval() {
    let start = Instant::now();
    let mut schedule = Schedule::new(start);

    assert_eq!(schedule.scope(start, idle(false, 0, 0)), Scope::All);
    assert_eq!(
        schedule.scope(start + POLL_INTERVAL, idle(true, 1, 0)),
        Scope::Inbox
    );
    assert_eq!(
        schedule.scope(start + FULL_INTERVAL, idle(true, 2, 0)),
        Scope::All
    );
}

#[test]
fn a_changed_mailbox_list_makes_the_next_pass_full() {
    let start = Instant::now();
    let mut schedule = Schedule::new(start);
    schedule.scope(start, idle(true, 0, 0));

    assert!(schedule.hinted(start, idle(true, 0, 1)));
    assert_eq!(schedule.scope(start, idle(true, 0, 1)), Scope::All);
    assert!(!schedule.hinted(start, idle(true, 0, 1)));
}

#[test]
fn only_hints_wake_a_pass_and_idle_s_state_sets_the_rest() {
    let start = Instant::now();
    let mut schedule = Schedule::new(start);
    schedule.scope(start, idle(false, 3, 0));

    // IDLE starting or stopping is no hint.
    assert!(!schedule.hinted(start, idle(true, 3, 0)));
    assert!(schedule.hinted(start, idle(true, 4, 0)));
    // Live IDLE rests until the next look; without it, INBOX polls.
    assert_eq!(schedule.rest(start, idle(true, 0, 0)), LOOK_INTERVAL);
    assert_eq!(schedule.rest(start, idle(false, 0, 0)), POLL_INTERVAL);
    // The full pass comes first once it is nearer than either.
    let near = start + FULL_INTERVAL - Duration::from_secs(5);
    schedule.scope(near, idle(false, 3, 0));
    assert_eq!(
        schedule.rest(near, idle(false, 0, 0)),
        Duration::from_secs(5)
    );
    // An overdue full pass rests not at all.
    assert_eq!(
        schedule.rest(start + 2 * FULL_INTERVAL, idle(true, 0, 0)),
        Duration::ZERO
    );
}

#[test]
fn the_other_mailboxes_are_looked_at_between_full_passes() {
    let start = Instant::now();
    let live = idle(true, 0, 0);
    let mut schedule = Schedule::new(start);
    schedule.scope(start, live);

    let look = start + LOOK_INTERVAL;
    assert_eq!(schedule.scope(look - POLL_INTERVAL, live), Scope::Inbox);
    assert_eq!(schedule.scope(look, live), Scope::Changed);
    assert_eq!(schedule.rest(look, idle(true, 0, 0)), LOOK_INTERVAL);

    // A message the worker filed doesn't wait for the interval.
    schedule.look_now(look);
    assert_eq!(schedule.rest(look, idle(true, 0, 0)), Duration::ZERO);
    assert_eq!(schedule.scope(look, live), Scope::Changed);
    assert_eq!(schedule.scope(start + FULL_INTERVAL, live), Scope::All);
}

/// A server with NOTIFY reports the other mailboxes: they are looked at
/// then, but not over and over while a busy one keeps reporting.
#[test]
fn a_hint_about_another_mailbox_brings_the_look_forward() {
    let start = Instant::now();
    let hints = |other_hints| IdleState {
        live: true,
        other_hints,
        ..IdleState::default()
    };
    let mut schedule = Schedule::new(start);
    assert_eq!(schedule.scope(start, hints(0)), Scope::All);

    // Too soon after the full pass: the look waits, and only the rest of
    // the interval; an INBOX pass meanwhile doesn't forget the hint.
    let soon = start + Duration::from_secs(5);
    assert!(!schedule.hinted(soon, hints(1)));
    assert_eq!(
        schedule.rest(soon, hints(1)),
        HINTED_LOOK_INTERVAL - Duration::from_secs(5)
    );
    assert_eq!(schedule.scope(soon, hints(1)), Scope::Inbox);
    let due = start + HINTED_LOOK_INTERVAL;
    assert!(schedule.hinted(due, hints(1)));
    assert_eq!(schedule.scope(due, hints(1)), Scope::Changed);

    assert!(
        !schedule.hinted(due, hints(1)),
        "the look answered the hint"
    );
    assert_eq!(schedule.rest(due, hints(1)), LOOK_INTERVAL);
    assert!(schedule.hinted(due + LOOK_INTERVAL / 2, hints(2)));
}

#[test]
fn inbox_is_matched_case_insensitively() {
    for name in ["INBOX", "Inbox", "inbox"] {
        assert!(is_inbox(name), "{name}");
    }
    for name in ["INBOX/Sub", "INBOX.Sub", "Archive", "INBOXES", ""] {
        assert!(!is_inbox(name), "{name}");
    }
}
