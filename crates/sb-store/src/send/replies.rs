//! What a sent or waiting message's answer changes (spec/05 "Answers"):
//! a scheduled send that goes out only if nobody answered first, and a
//! reminder when nobody has answered by a time. The engine recognizes an
//! answer; this reads what it needs for that and records what it found.

use rusqlite::{OptionalExtension, Transaction, params};
use sb_types::time::Timestamp;

use super::{MAX_SCHEDULE_AHEAD_MS, cancel_send, missed_before};
use crate::StoreError;
use crate::message_source::{self, HEADERS, MESSAGES, Source};
use crate::schema::classify;

/// Which question a watched attempt is waiting on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReplyWatchKind {
    /// A scheduled send whose time has come: did someone answer first?
    CancelIfAnswered,
    /// A sent message whose reminder is due: did anyone answer?
    Reminder,
}

/// One attempt whose answer matters now, with what recognizes one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReplyWatch {
    pub attempt_id: String,
    pub kind: ReplyWatchKind,
    /// The Out Box already asks the user about it: the send was missed, or
    /// the reminder came due. Only an answer changes anything.
    pub asks_user: bool,
    /// Only mail dated from here on answers.
    pub since: Timestamp,
    /// The Message-IDs an answer names in its threading headers.
    pub message_ids: Vec<String>,
    pub subject: String,
    /// The attempt's recipients, canonical (spec/02).
    pub recipients: Vec<String>,
}

/// One stored message's sender, subject and threading headers.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PossibleAnswer {
    pub from: String,
    pub subject: Option<String>,
    /// Its References and In-Reply-To ids.
    pub names: Vec<String>,
    /// Nothing says yet whether a program sent it: its headers come with
    /// its body, which should be here within `HEADERS_WAIT_MS`.
    pub may_be_automatic: bool,
}

/// How long a message may keep an answer undecided because its headers
/// aren't here. After that it counts as an answer like any other: not
/// sending, or not asking again, is what the user can still correct.
const HEADERS_WAIT_MS: i64 = 15 * 60 * 1000;

/// `set_reply_reminder(attempt_id, remind_at)` (spec/05 "Answers"): ask
/// for a reminder at `remind_at`, replacing any the attempt has, or end
/// it. A new one needs an attempt that was sent or still may be, and a
/// time ahead, by two years at most.
pub fn set_reply_reminder(
    tx: &Transaction,
    attempt_id: &str,
    remind_at: Option<Timestamp>,
    now: Timestamp,
) -> Result<(), StoreError> {
    let err = |e| classify(e, "set a reply reminder");
    let (state, resolution): (String, Option<String>) = tx
        .query_row(
            "SELECT state, resolution FROM send_attempts WHERE attempt_id = ?1",
            params![attempt_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(err)?
        .ok_or_else(|| StoreError::not_found(format!("send attempt {attempt_id}")))?;
    if let Some(at) = remind_at {
        let ahead = at.as_millis().saturating_sub(now.as_millis());
        if !(1..=2 * MAX_SCHEDULE_AHEAD_MS).contains(&ahead) {
            return Err(StoreError::InvalidInput {
                message: "a reminder's time must lie ahead, by two years at most".to_owned(),
            });
        }
        let unsent = matches!(state.as_str(), "cancelled" | "failed")
            || resolution.is_some_and(|word| word != "marked_sent");
        if unsent {
            return Err(StoreError::conflict(format!(
                "send attempt {attempt_id} was not sent, so nobody can answer it"
            )));
        }
    }
    tx.execute(
        "UPDATE send_attempts SET remind_at = ?2, unanswered_at = NULL, answered_at = NULL
         WHERE attempt_id = ?1",
        params![attempt_id, remind_at.map(|at| at.as_millis())],
    )
    .map_err(err)?;
    Ok(())
}

/// The account's attempts whose answer matters at `now`: its due
/// scheduled sends that go out only unanswered, missed ones included, and
/// its sent messages whose reminder is due, until one is answered.
pub fn due_reply_watches(
    tx: &Transaction,
    account_id: &str,
    now: Timestamp,
) -> Result<Vec<ReplyWatch>, StoreError> {
    let err = |e| classify(e, "read the watched send attempts");
    let source = Source::Stored;
    let [header_id] = source.fields(["header_message_id"]);
    let summary = source.joins();
    // The message an answer names: for a waiting send the one it replies
    // to, for a sent one its own Sent copy, whose Message-ID the provider
    // may have replaced.
    let named = |from: &str| {
        format!(
            "(SELECT COALESCE(h.header_message_id, {header_id})
              FROM {MESSAGES} LEFT JOIN {HEADERS} {summary} WHERE {from})"
        )
    };
    let replied_to = named(
        "lm.message_id = (SELECT o.message_id FROM occurrences o
           JOIN drafts d ON d.reply_to_occurrence_id = o.occurrence_id
           WHERE d.draft_id = a.draft_id)",
    );
    let sent_copy = named("lm.account_id = a.account_id AND lm.provider_key = a.proton_draft_id");
    let mut statement = tx
        .prepare(&format!(
            "SELECT a.attempt_id, a.state = 'held', a.message_id_header, r.subject,
                    COALESCE(a.graph_requested_at, a.send_requested_at, a.created_at),
                    CASE WHEN a.state = 'held' THEN {replied_to} ELSE {sent_copy} END,
                    CASE WHEN a.state = 'held' THEN a.send_at <= ?3
                         ELSE a.unanswered_at IS NOT NULL END
             FROM send_attempts a
             JOIN draft_revisions r ON r.revision_id = a.revision_id AND r.draft_id = a.draft_id
             WHERE a.account_id = ?1 AND (
                 (a.state = 'held' AND a.cancel_if_answered = 1 AND a.hold_until <= ?2)
                 OR ((a.state = 'accepted' OR a.resolution = 'marked_sent')
                     AND a.remind_at <= ?2 AND a.answered_at IS NULL))
             ORDER BY a.created_at, a.attempt_id"
        ))
        .map_err(err)?;
    let mut watches = statement
        .query_map(
            params![account_id, now.as_millis(), missed_before(now)],
            |row| {
                let held: bool = row.get(1)?;
                let own: String = row.get(2)?;
                let named: Option<String> = row.get(5)?;
                let own = (!held).then_some(own);
                let mut message_ids: Vec<String> = own.into_iter().chain(named).collect();
                message_ids.retain(|id| !id.is_empty());
                message_ids.dedup();
                Ok(ReplyWatch {
                    attempt_id: row.get(0)?,
                    kind: if held {
                        ReplyWatchKind::CancelIfAnswered
                    } else {
                        ReplyWatchKind::Reminder
                    },
                    asks_user: row.get(6)?,
                    // A provider's dates are whole seconds.
                    since: Timestamp::from_millis(row.get::<_, i64>(4)?.div_euclid(1000) * 1000),
                    message_ids,
                    subject: row.get(3)?,
                    recipients: Vec::new(),
                })
            },
        )
        .map_err(err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(err)?;
    let mut recipients = tx
        .prepare("SELECT canonical FROM send_recipients WHERE attempt_id = ?1 ORDER BY canonical")
        .map_err(err)?;
    for watch in &mut watches {
        watch.recipients = recipients
            .query_map(params![watch.attempt_id], |row| row.get(0))
            .map_err(err)?
            .collect::<Result<_, _>>()
            .map_err(err)?;
    }
    Ok(watches)
}

/// The stored mail dated from `since` on, in any mailbox, that somebody
/// other than the user's own identities sent, without what is known to be
/// automatic. A message whose body is stored or can't be read says all it
/// ever will. `now` is what a message's age is measured from.
pub fn mail_from_others_since(
    tx: &Transaction,
    since: Timestamp,
    now: Timestamp,
) -> Result<Vec<PossibleAnswer>, StoreError> {
    let err = |e| classify(e, "read the mail that may answer");
    let source = Source::Stored;
    let [from, subject, references, reply] =
        source.fields(["from_addr", "subject", "references_json", "in_reply_to"]);
    let (summary, validity) = (source.joins(), source.validity());
    let mut statement = tx
        .prepare(&format!(
            "SELECT sender, subject, names, reply, validity,
                    automatic IS NULL AND NOT settled FROM (
                 SELECT COALESCE(json_extract(h.from_json, '$[0].address'), {from}) AS sender,
                        COALESCE(h.subject, {subject}) AS subject,
                        COALESCE(h.references_json, {references}) AS names,
                        COALESCE(h.in_reply_to, {reply}) AS reply,
                        COALESCE(h.automatic, (SELECT s.automatic FROM d_message_summary s
                                 WHERE s.acquisition_id = lm.acquisition_id)) AS automatic,
                        lm.acquisition_id IS NOT NULL
                          OR EXISTS (SELECT 1 FROM proton_body_failures f
                                     WHERE f.message_id = lm.message_id)
                          OR (SELECT MIN(o.first_seen_at) FROM occurrences o
                              WHERE o.message_id = lm.message_id) <= ?2 AS settled,
                        {validity} AS validity
                 FROM d_list_rows r JOIN {MESSAGES} ON lm.message_id = r.message_id
                 LEFT JOIN {HEADERS} {summary}
                 WHERE r.representative = 1 AND r.sort_date >= ?1)
             WHERE sender IS NOT NULL AND automatic IS NOT 1
               AND NOT EXISTS (SELECT 1 FROM identities i WHERE lower(i.email) = lower(sender))"
        ))
        .map_err(err)?;
    let rows = statement
        .query_map(
            params![since.as_millis(), now.as_millis() - HEADERS_WAIT_MS],
            |row| {
                message_source::check(row, 4)?;
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, Option<String>>(1)?,
                    row.get::<_, Option<String>>(2)?,
                    row.get::<_, Option<String>>(3)?,
                    row.get::<_, bool>(5)?,
                ))
            },
        )
        .map_err(err)?;
    let mut mail = Vec::new();
    for row in rows {
        let (from, subject, references, reply, may_be_automatic) = row.map_err(err)?;
        let mut names: Vec<String> = match references {
            Some(json) => serde_json::from_str(&json).map_err(|_| {
                StoreError::corrupt("a message's references are not a JSON array of ids")
            })?,
            None => Vec::new(),
        };
        names.extend(reply);
        mail.push(PossibleAnswer {
            from,
            subject,
            names,
            may_be_automatic,
        });
    }
    Ok(mail)
}

/// Record what became of a due watch (spec/05 "Answers"). An answered
/// send is cancelled, its draft back in Drafts; an unanswered one is
/// queued, unless it was missed. A reminder keeps what was found.
pub fn settle_reply_watch(
    tx: &Transaction,
    watch: &ReplyWatch,
    answered: bool,
    now: Timestamp,
) -> Result<(), StoreError> {
    let err = |e| classify(e, "settle a watched send attempt");
    let id = &watch.attempt_id;
    let sql = match (watch.kind, answered) {
        (ReplyWatchKind::CancelIfAnswered, true) => {
            cancel_send(tx, id, now)?;
            "UPDATE send_attempts SET answered_at = ?2 WHERE attempt_id = ?1"
        }
        (ReplyWatchKind::CancelIfAnswered, false) => {
            tx.execute(
                "UPDATE send_attempts SET state = 'queued', updated_at = ?2
                 WHERE attempt_id = ?1 AND state = 'held' AND send_at > ?3",
                params![id, now.as_millis(), missed_before(now)],
            )
            .map_err(err)?;
            return Ok(());
        }
        (ReplyWatchKind::Reminder, true) => {
            "UPDATE send_attempts SET answered_at = ?2 WHERE attempt_id = ?1"
        }
        (ReplyWatchKind::Reminder, false) => {
            "UPDATE send_attempts SET unanswered_at = ?2
             WHERE attempt_id = ?1 AND unanswered_at IS NULL"
        }
    };
    tx.execute(sql, params![id, now.as_millis()]).map_err(err)?;
    Ok(())
}
