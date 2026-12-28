//! One submission at a time, owned by this mailbox's sync worker.
use sb_resources::{
    AddressOperand, ClaimedRecipient, RecipientKind, SendFailure, Timestamp, claim_send_attempt,
    earliest_hold_until, mark_outcome_unknown, mark_send_accepted, mark_send_failed,
    queue_due_held, ready_send_attempt_exists, requeue_before_request,
};

use super::{
    Client, Error, Failure, GraphAccount, POLL, StoreError, Worker, WritePriority, graph, request,
    watch,
};

pub(super) async fn delay(worker: &Worker, id: &str, can_send: bool) -> u64 {
    let id = id.to_owned();
    let now = worker.resources().now();
    match worker
        .blocking(move |r| {
            r.read(|tx| {
                Ok((
                    can_send && ready_send_attempt_exists(tx, &id)?,
                    earliest_hold_until(tx, &id, now)?,
                ))
            })
        })
        .await
    {
        Ok(Ok((true, _))) => 0,
        Ok(Ok((_, Some(at)))) => {
            let ms = at.as_millis().saturating_sub(now.as_millis()).max(1) as u64;
            POLL.min(ms.div_ceil(1000))
        }
        _ => POLL,
    }
}

pub(super) async fn recover(worker: &Worker, id: &str) -> Result<(), Failure> {
    let id = id.to_owned();
    let now = worker.resources().now();
    worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            graph::recover_submissions(tx, &id, now)
        })
        .await?;
    Ok(())
}

/// Graph gets the envelope from the MIME headers. The archive and the
/// shared composer deliberately omit Bcc, so restore it only on this copy.
fn envelope_mime(recipients: &[ClaimedRecipient], mut mime: Vec<u8>) -> Option<Vec<u8>> {
    let mut header = String::new();
    for r in recipients.iter().filter(|r| r.kind == RecipientKind::Bcc) {
        let address = &r.address;
        if address.len() > 980
            || address.contains(char::is_control)
            || AddressOperand::parse(address).is_err()
        {
            return None;
        }
        header.push_str(if header.is_empty() {
            "Bcc: <"
        } else {
            ",\r\n <"
        });
        header.push_str(address);
        header.push('>');
    }
    if !header.is_empty() {
        header.push_str("\r\n");
        mime.splice(..0, header.bytes());
    }
    Some(mime)
}

async fn fail(worker: &Worker, id: String, reason: &'static str) -> Result<(), Failure> {
    let failure = SendFailure {
        code: None,
        message: reason.into(),
        rejected: None,
    };
    let now = worker.resources().now();
    worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            mark_send_failed(tx, &id, &failure, now)
        })
        .await?;
    Ok(())
}

pub(super) async fn drain(
    worker: &Worker,
    account: &GraphAccount,
    api: &mut Client,
    stop: &mut watch::Receiver<bool>,
    polled: Option<Timestamp>,
) -> Result<(), Failure> {
    if !api.can_send() {
        return Ok(());
    }
    let mut polled = polled;
    // Yield to incoming mail and filing between batches.
    for _ in 0..16 {
        if *stop.borrow() {
            return Err(Failure::Local);
        }
        let local = account.account_id.clone();
        let now = worker.resources().now();
        let complete = polled.take();
        let claimed = worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                if let Some(began) = complete {
                    crate::replies::settle(tx, &local, began, now)?;
                }
                queue_due_held(tx, now)?;
                claim_send_attempt(tx, &local, now)
            })
            .await?;
        let Some(claimed) = claimed else {
            return Ok(());
        };
        let id = claimed.attempt_id;
        let sha = claimed.mime_sha256;
        let mime = match worker
            .blocking(move |r| r.read_object_by_sha256(&sha))
            .await?
        {
            Ok(bytes) => bytes,
            Err(StoreError::NotFound { .. } | StoreError::Corrupt { .. }) => {
                fail(worker, id, "The saved message is missing or damaged.").await?;
                continue;
            }
            Err(error) => return Err(error.into()),
        };
        let Some(wire) = envelope_mime(&claimed.recipients, mime) else {
            fail(worker, id, "Check the addresses in Bcc.").await?;
            continue;
        };
        // No network write until both the live mailbox and the frozen
        // route have been checked. A failed read is safe to retry.
        let profile = request(stop, api.profile()).await?;
        if profile.id != account.object_id
            || !profile
                .mail
                .is_some_and(|s| s.eq_ignore_ascii_case(&claimed.envelope_from))
        {
            fail(
                worker,
                id,
                "Your Microsoft 365 address changed. Sign in again and check From.",
            )
            .await?;
            return Err(Error::Access.into());
        }
        let submission = api.submission(&wire)?;
        drop(wire);
        if *stop.borrow() {
            return Err(Failure::Local);
        }
        let attempt = id.clone();
        let now = worker.resources().now();
        if !worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                graph::commit_submission(tx, &attempt, now)
            })
            .await?
        {
            fail(
                worker,
                id,
                "The sending account changed. Check From and try again.",
            )
            .await?;
            continue;
        }
        // After this commit, even pause waits for the bounded request and
        // its result. An interruption is recovered as unknown, never retried.
        let result = api.submit(submission).await;
        let now = worker.resources().now();
        match result {
            Ok(()) => {
                worker
                    .resources()
                    .write(WritePriority::Sync, move |tx| {
                        mark_send_accepted(tx, &id, now)
                    })
                    .await?;
            }
            Err(Error::Rejected) => {
                fail(
                    worker,
                    id,
                    "Microsoft 365 refused this message. Check the addresses and attachment sizes.",
                )
                .await?
            }
            Err(Error::NotSent) => {
                let attempt = id.clone();
                worker
                    .resources()
                    .write(WritePriority::Sync, move |tx| {
                        requeue_before_request(tx, &attempt, now)
                    })
                    .await?;
                return Err(Error::NotSent.into());
            }
            Err(error @ (Error::Access | Error::Unauthorized | Error::Throttle(_))) => {
                let reason = if matches!(error, Error::Throttle(_)) {
                    "Microsoft 365 is busy. Try sending again later."
                } else {
                    "Microsoft 365 refused permission to send. Check your account and try again."
                };
                fail(worker, id, reason).await?;
                return Err(error.into());
            }
            Err(error) => {
                worker
                    .resources()
                    .write(WritePriority::Sync, move |tx| {
                        mark_outcome_unknown(tx, &id, now)
                    })
                    .await?;
                return Err(error.into());
            }
        }
    }
    Ok(())
}

#[test]
fn bcc_is_folded_once_and_only_into_the_wire_copy() {
    let mime = b"To: a@example.org\r\n\r\nbody";
    let bcc = |s: &str| ClaimedRecipient {
        address: s.into(),
        canonical: s.into(),
        kind: RecipientKind::Bcc,
    };
    assert_eq!(envelope_mime(&[], mime.to_vec()).unwrap(), mime);
    let wire = envelope_mime(&[bcc("b@example.org"), bcc("c@example.org")], mime.to_vec()).unwrap();
    assert_eq!(
        wire,
        b"Bcc: <b@example.org>,\r\n <c@example.org>\r\nTo: a@example.org\r\n\r\nbody"
    );
    assert!(envelope_mime(&[bcc("b@example.org\r\nCc: d@example.org")], mime.to_vec()).is_none());
}
