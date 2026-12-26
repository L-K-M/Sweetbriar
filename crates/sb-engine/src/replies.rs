//! Answers to a message the user wrote or is about to send (spec/05
//! "Answers"): what counts as one, and what the account's worker does
//! about it once a poll has brought the account's mail up to date.

use std::collections::HashSet;

use sb_resources::{
    PossibleAnswer, ReplyWatch, StoreError, Timestamp, Transaction, due_reply_watches,
    mail_from_others_since, settle_reply_watch,
};

use crate::threading::base_subject;

/// What the stored mail says about the account's sends and reminders that
/// depend on an answer.
#[derive(Default)]
pub(crate) struct Decisions {
    /// Each with whether someone answered; those nothing changes for are
    /// left out.
    pub(crate) decided: Vec<(ReplyWatch, bool)>,
    /// Some wait for a message's body to say whether a person wrote it.
    pub(crate) undecided: bool,
}

/// The [`Decisions`] about what was due at `due`: when the poll that
/// brought the mail up to date began. Whatever came due since then waits
/// for the next one.
pub(crate) fn decisions(
    tx: &Transaction,
    account_id: &str,
    due: Timestamp,
) -> Result<Decisions, StoreError> {
    let mut decisions = Decisions::default();
    for watch in due_reply_watches(tx, account_id, due)? {
        let mail = mail_from_others_since(tx, watch.since, due)?;
        let answers: Vec<&PossibleAnswer> = mail
            .iter()
            .filter(|message| answers(&watch, message))
            .collect();
        let answered = answers.iter().any(|message| !message.may_be_automatic);
        if !answered && !answers.is_empty() {
            decisions.undecided = true;
        } else if answered || !watch.asks_user {
            decisions.decided.push((watch, answered));
        }
    }
    Ok(decisions)
}

/// Act on the [`decisions`] in one write, read again in it: the user may
/// have cancelled a send meanwhile.
pub(crate) fn settle(
    tx: &Transaction,
    account_id: &str,
    due: Timestamp,
    now: Timestamp,
) -> Result<(), StoreError> {
    for (watch, answered) in decisions(tx, account_id, due)?.decided {
        settle_reply_watch(tx, &watch, answered, now)?;
    }
    Ok(())
}

/// A message answers when its threading headers name the watched message,
/// or when one of the attempt's recipients wrote it under the same base
/// subject. The second also recognizes mail whose headers aren't fetched
/// yet: a Proton event brings none (spec/04-sync-proton).
fn answers(watch: &ReplyWatch, message: &PossibleAnswer) -> bool {
    let named: HashSet<&str> = watch.message_ids.iter().map(String::as_str).collect();
    if message.names.iter().any(|id| named.contains(id.as_str())) {
        return true;
    }
    let subject = base_subject(&watch.subject);
    if subject.is_empty() || base_subject(message.subject.as_deref().unwrap_or("")) != subject {
        return false;
    }
    watch
        .recipients
        .iter()
        .any(|recipient| recipient.eq_ignore_ascii_case(message.from.trim()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use sb_resources::ReplyWatchKind;

    fn watch() -> ReplyWatch {
        ReplyWatch {
            attempt_id: "a1".to_owned(),
            kind: ReplyWatchKind::Reminder,
            asks_user: false,
            since: Timestamp::from_millis(0),
            message_ids: vec!["sent@example.com".to_owned()],
            subject: "Re: Lunch on Friday".to_owned(),
            recipients: vec!["ana@example.com".to_owned()],
        }
    }

    fn message(from: &str, subject: &str, names: &[&str]) -> PossibleAnswer {
        PossibleAnswer {
            from: from.to_owned(),
            subject: Some(subject.to_owned()),
            names: names.iter().map(|&id| id.to_owned()).collect(),
            may_be_automatic: false,
        }
    }

    #[test]
    fn a_message_that_names_the_sent_one_answers_whoever_wrote_it() {
        let named = message("bo@example.com", "New subject", &["sent@example.com"]);
        assert!(answers(&watch(), &named));
        let other = message("bo@example.com", "New subject", &["other@example.com"]);
        assert!(!answers(&watch(), &other));
    }

    #[test]
    fn a_recipient_answers_under_the_same_subject() {
        for (from, subject, answered) in [
            ("ana@example.com", "RE: Lunch on  Friday", true),
            ("Ana@Example.com", "Re: [team] Lunch on Friday", true),
            ("ana@example.com", "Dinner", false),
            ("bo@example.com", "Re: Lunch on Friday", false),
        ] {
            let message = message(from, subject, &[]);
            assert_eq!(answers(&watch(), &message), answered, "{from} {subject}");
        }
    }

    #[test]
    fn an_empty_subject_matches_nothing() {
        let watch = ReplyWatch {
            subject: "Re:".to_owned(),
            ..watch()
        };
        assert!(!answers(&watch, &message("ana@example.com", "", &[])));
    }
}
