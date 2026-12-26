//! The pass's pure rules: flag mapping and checkpoint arithmetic
//! (spec/04 step 3). The pass itself runs over the fake Bridge in
//! `account_sync`'s tests.

use super::*;

fn checkpoint(stored: Option<u32>, server_next: Option<u32>) -> Checkpoint<'static> {
    Checkpoint {
        account_id: "a",
        mailbox_id: 1,
        uidvalidity: 4100,
        stored,
        server_next,
    }
}

#[test]
fn system_flags_fill_columns_and_the_rest_are_keywords() {
    let flags = [
        "\\Seen",
        "\\FLAGGED",
        "\\answered",
        "\\Draft",
        "\\Deleted",
        "\\Recent",
        "$Label1",
        "NonJunk",
    ]
    .map(str::to_owned);
    assert_eq!(
        synced_flags(&flags),
        SyncedFlags {
            seen: true,
            flagged: true,
            answered: true,
            draft: true,
            deleted: true,
            keywords: vec!["$Label1".to_owned(), "NonJunk".to_owned()],
        }
    );
    assert_eq!(synced_flags(&[]), SyncedFlags::default());
}

#[test]
fn the_checkpoint_rises_above_each_batch_and_reaches_the_server_last() {
    // A fresh mailbox starts at UID 1.
    assert_eq!(checkpoint(None, Some(10)).target(None, false), 1);
    // Above the batch's highest UID, the server's UIDNEXT only once
    // the pass reached it.
    assert_eq!(checkpoint(None, Some(10)).target(Some(4), false), 5);
    assert_eq!(checkpoint(None, Some(10)).target(Some(4), true), 10);
    // Backfilled UIDs below the stored checkpoint leave it in place.
    assert_eq!(checkpoint(Some(8), Some(8)).target(Some(3), true), 8);
    // A server without UIDNEXT: the highest UID decides.
    assert_eq!(checkpoint(Some(2), None).target(Some(6), true), 7);
    // Never below the stored checkpoint, even if the server reports less.
    assert_eq!(checkpoint(Some(9), Some(5)).target(None, true), 9);
}

#[test]
fn a_look_finds_new_gone_and_read_messages() {
    let nonzero = |value| NonZeroU32::new(value).unwrap();
    let read = MailboxStatus {
        uid_validity: nonzero(4100),
        uid_next: Some(nonzero(10)),
        messages: 5,
        unseen: 2,
    };
    let mut looks = Looks::default();
    assert!(!looks.changed(1, read), "no pass has read it yet");
    looks.read(1, read);
    assert!(!looks.changed(1, read));

    // One arrived as another left; one left; one was read elsewhere; the
    // mailbox was made anew.
    let arrived = Some(nonzero(11));
    assert!(looks.changed(
        1,
        MailboxStatus {
            uid_next: arrived,
            ..read
        }
    ));
    assert!(looks.changed(
        1,
        MailboxStatus {
            messages: 4,
            ..read
        }
    ));
    assert!(looks.changed(1, MailboxStatus { unseen: 1, ..read }));
    assert!(looks.changed(
        1,
        MailboxStatus {
            uid_validity: nonzero(4101),
            ..read
        }
    ));
    // A server that leaves UIDNEXT out of one answer says nothing by it.
    assert!(!looks.changed(
        1,
        MailboxStatus {
            uid_next: None,
            ..read
        }
    ));
}

#[test]
fn a_refused_mailbox_is_left_out_until_its_cooldown_ends() {
    let start = Instant::now();
    let mut refusals = Refusals::default();
    refusals.refuse(7, start);

    assert!(refusals.skips(7, start));
    assert!(!refusals.skips(8, start), "only the refused mailbox");
    assert!(refusals.skips(7, start + REFUSAL_COOLDOWN - Duration::from_secs(1)));
    assert!(!refusals.skips(7, start + REFUSAL_COOLDOWN));
    assert!(refusals.until.is_empty(), "an expired refusal is forgotten");
}
