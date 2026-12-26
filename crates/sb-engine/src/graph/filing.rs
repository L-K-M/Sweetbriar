//! Microsoft 365 uses one immutable message ID through a move. Reading
//! by ID before every write reconciles a crash or a lost response.
use super::*;
use graph::{Edit, Location};
use sb_resources::{
    IntentAction, IntentFlag, claim_next_intent, finish_intent_done, park_intent,
    quarantine_if_reconfigured, record_intent_failure, recover_in_flight_intents,
    return_intent_to_pending,
};

pub(super) async fn roles(
    worker: &Worker,
    id: &str,
    api: &mut Client,
    stop: &mut watch::Receiver<bool>,
) -> Result<(), Failure> {
    for (known, role) in [
        ("archive", "archive"),
        ("deleteditems", "trash"),
        ("sentitems", "sent"),
        ("drafts", "drafts"),
    ] {
        let entry = match request(stop, api.special_folder(known)).await {
            Err(Error::Missing | Error::Access) => continue,
            result => result?,
        };
        let name = entry
            .display_name
            .filter(|s| valid(s))
            .ok_or(Error::Invalid)?;
        if !valid(&entry.id) {
            return Err(Error::Invalid.into());
        }
        let account = id.to_owned();
        worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                graph::special_folder(tx, &account, &entry.id, &name, role)
            })
            .await?;
    }
    Ok(())
}

fn desired<'a>(action: &'a IntentAction, live: &Location) -> Result<Option<Edit<'a>>, Error> {
    match action {
        IntentAction::Flags(change) => match change.flag {
            IntentFlag::Seen => Ok((live.is_read != change.set).then_some(Edit::Read(change.set))),
            IntentFlag::Flagged => {
                Ok(((live.flag.status == FLAGGED) != change.set).then_some(Edit::Star(change.set)))
            }
        },
        IntentAction::Move { to, .. } if &live.parent_folder_id == to => Ok(None),
        IntentAction::Move {
            to,
            from: Some(from),
            ..
        } if &live.parent_folder_id == from => Ok(Some(Edit::Move(to))),
        _ => Err(Error::Invalid),
    }
}

async fn apply(
    api: &mut Client,
    key: &str,
    action: &IntentAction,
    stop: &mut watch::Receiver<bool>,
) -> Result<(), Error> {
    let live = request(stop, api.location(key)).await?;
    if live.id != key || !valid(&live.parent_folder_id) {
        return Err(Error::Invalid);
    }
    let Some(edit) = desired(action, &live)? else {
        return Ok(());
    };
    if *stop.borrow() {
        return Err(Error::Network);
    }
    // Finish the bounded write and record its result before yielding to pause.
    let changed = api.edit(key, edit).await?;
    if changed.id != key || desired(action, &changed)?.is_some() {
        return Err(Error::Invalid);
    }
    Ok(())
}

pub(super) async fn drain(
    worker: &Worker,
    id: &str,
    api: &mut Client,
    stop: &mut watch::Receiver<bool>,
) -> Result<(), Failure> {
    if !api.can_file() {
        return Ok(());
    }
    // Bound the batch between delta pages to leave time for incoming mail.
    for index in 0..25 {
        if *stop.borrow() {
            break;
        }
        let account = id.to_owned();
        let now = worker.resources().now().as_millis();
        let next = worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                if index == 0 {
                    recover_in_flight_intents(tx, &account, now)?;
                }
                let Some(intent) = claim_next_intent(tx, &account, now)? else {
                    return Ok(None);
                };
                let obsolete = quarantine_if_reconfigured(tx, &intent, now)?;
                Ok(Some((obsolete, intent)))
            })
            .await?;
        let Some((obsolete, intent)) = next else {
            break;
        };
        if obsolete {
            continue;
        }
        let response = apply(api, &intent.provider_key, &intent.action, stop).await;
        let key = intent.intent_id;
        let now = worker.resources().now().as_millis();
        let halt = worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                settle(tx, &key, now, response)
            })
            .await?;
        if let Some(error) = halt {
            return Err(error.into());
        }
    }
    Ok(())
}

fn settle(
    tx: &sb_resources::Transaction,
    key: &str,
    now: i64,
    response: Result<(), Error>,
) -> Result<Option<Error>, StoreError> {
    match response {
        Ok(()) => finish_intent_done(tx, key, now)?,
        Err(error @ (Error::Network | Error::Unauthorized | Error::Throttle(_))) => {
            let until = match error {
                Error::Throttle(s) => Some(now.saturating_add(s.min(86400) as i64 * 1000)),
                _ => None,
            };
            return_intent_to_pending(tx, key, None, until, now)?;
            return Ok(Some(error));
        }
        Err(Error::Missing) => park_intent(
            tx,
            key,
            "Microsoft 365 could not find this message or folder.",
            now,
        )?,
        Err(Error::Access) => park_intent(
            tx,
            key,
            "Microsoft 365 denied the change. Check mail permissions and sign in again.",
            now,
        )?,
        Err(Error::Invalid) => park_intent(
            tx,
            key,
            "The message moved elsewhere or Microsoft 365 could not confirm the change.",
            now,
        )?,
        Err(_) => {
            record_intent_failure(tx, key, "Microsoft 365 did not confirm the change.", now)?;
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;
    use sb_test_support::block_on;

    #[test]
    fn refuse_a_different_message_or_a_move_from_an_unexpected_folder() {
        let action = IntentAction::Move {
            from: Some("in".into()),
            to: "to".into(),
            folders: Default::default(),
        };
        for response in [
            r#"{"id":"a","parentFolderId":"third","isRead":true,"flag":{"flagStatus":"flagged"}}"#,
            r#"{"id":"A","parentFolderId":"in","isRead":false,"flag":{"flagStatus":"notFlagged"}}"#,
        ] {
            let mut api = Client::scripted(vec![(
                "/v1.0/me/messages/a?$select=id,parentFolderId,isRead,flag",
                Ok(response),
            )])
            .with_filing();
            let (_send, mut stop) = watch::channel(false);
            assert_eq!(
                block_on(apply(&mut api, "a", &action, &mut stop)),
                Err(Error::Invalid)
            );
        }
    }
}
