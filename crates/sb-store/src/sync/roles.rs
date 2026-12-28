//! Which mailbox plays which role on an IMAP account (spec/04 "Generic
//! IMAP roles"): what the last listing said, unless the user chose the
//! Archive or Trash folder. `mailboxes.role` holds the outcome, which is
//! what filing, the lists and the sidebar read.

use rusqlite::{OptionalExtension, Transaction, params};

use crate::StoreError;
use crate::list_rows;
use crate::schema::classify;

/// A role the user can give a folder of their choice.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FolderRole {
    Archive,
    Trash,
}

impl FolderRole {
    /// The role as `mailboxes.role` and `mailboxes.chosen_role` spell it.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Archive => "archive",
            Self::Trash => "trash",
        }
    }
}

/// `choose_folder` (spec/07): the user's Archive or Trash folder of a
/// generic IMAP account, or `None` to follow the server's marks and the
/// folder names again. The choice outlasts every later listing, and rests
/// while its folder isn't listed.
///
/// `NotFound` for an unknown account or mailbox; `InvalidInput` for an
/// account whose provider fixes its folders, and for a mailbox that is no
/// selectable folder or already plays another role.
pub fn choose_folder(
    tx: &Transaction,
    account_id: &str,
    role: FolderRole,
    mailbox_id: Option<i64>,
) -> Result<(), StoreError> {
    let err = |e| classify(e, "choose an account's folder");
    let provider: String = tx
        .query_row(
            "SELECT provider FROM accounts WHERE account_id = ?1",
            [account_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(err)?
        .ok_or_else(|| StoreError::not_found(format!("account {account_id}")))?;
    if provider != "generic_imap" {
        return Err(invalid("the account's provider names its folders"));
    }
    if let Some(mailbox_id) = mailbox_id {
        check_candidate(tx, account_id, role, mailbox_id)?;
    }

    tx.execute(
        "UPDATE mailboxes SET chosen_role = NULL, revision = revision + 1
         WHERE account_id = ?1 AND chosen_role = ?2",
        params![account_id, role.as_str()],
    )
    .map_err(err)?;
    if let Some(mailbox_id) = mailbox_id {
        tx.execute(
            "UPDATE mailboxes SET chosen_role = ?2, revision = revision + 1
             WHERE mailbox_id = ?1",
            params![mailbox_id, role.as_str()],
        )
        .map_err(err)?;
    }
    settle_roles(tx, account_id)?;
    list_rows::advance_generation(tx).map(drop)
}

/// Whether `mailbox_id` can play `role`: a selectable folder of the
/// account that is still listed and plays no other role.
fn check_candidate(
    tx: &Transaction,
    account_id: &str,
    role: FolderRole,
    mailbox_id: i64,
) -> Result<(), StoreError> {
    let (name, held, is_folder): (String, Option<String>, bool) = tx
        .query_row(
            "SELECT remote_name, role, kind = 'folder' AND selectable = 1 AND sync_state <> 'gone'
             FROM mailboxes WHERE mailbox_id = ?1 AND account_id = ?2",
            params![mailbox_id, account_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()
        .map_err(|e| classify(e, "read a chosen folder"))?
        .ok_or_else(|| StoreError::not_found(format!("mailbox {mailbox_id}")))?;
    if !is_folder {
        return Err(invalid(format!(
            "{name} is not a folder a message can be filed into"
        )));
    }
    match held.as_deref() {
        Some(held) if held != role.as_str() => Err(invalid(format!(
            "{name} is already the account's {held} folder"
        ))),
        _ => Ok(()),
    }
}

/// Bring `mailboxes.role`, and the copy each list row keeps, in line with
/// the last listing and the user's choices. Returns the mailboxes whose
/// role changed.
pub(super) fn settle_roles(tx: &Transaction, account_id: &str) -> Result<Vec<i64>, StoreError> {
    let err = |e| classify(e, "settle the mailboxes' roles");
    let mut statement = tx
        .prepare(
            "WITH chosen AS (
               SELECT mailbox_id, chosen_role FROM mailboxes
               WHERE account_id = ?1 AND chosen_role IS NOT NULL
                 AND kind = 'folder' AND selectable = 1 AND sync_state <> 'gone'
             ), settled AS (
               SELECT m.mailbox_id, CASE
                   WHEN m.mailbox_id IN (SELECT mailbox_id FROM chosen) THEN m.chosen_role
                   WHEN m.listed_role IN (SELECT chosen_role FROM chosen) THEN NULL
                   ELSE m.listed_role
                 END AS role
               FROM mailboxes m WHERE m.account_id = ?1
             )
             SELECT s.mailbox_id, s.role
             FROM settled s JOIN mailboxes m ON m.mailbox_id = s.mailbox_id
             WHERE m.role IS NOT s.role
             ORDER BY s.mailbox_id",
        )
        .map_err(err)?;
    let changes: Vec<(i64, Option<String>)> = statement
        .query_map([account_id], |row| Ok((row.get(0)?, row.get(1)?)))
        .map_err(err)?
        .collect::<Result<_, _>>()
        .map_err(err)?;
    for (mailbox_id, role) in &changes {
        tx.execute(
            "UPDATE mailboxes SET role = ?2, revision = revision + 1 WHERE mailbox_id = ?1",
            params![mailbox_id, role],
        )
        .map_err(err)?;
        tx.execute(
            "UPDATE d_list_rows SET mailbox_role = ?2 WHERE mailbox_id = ?1",
            params![mailbox_id, role],
        )
        .map_err(err)?;
    }
    Ok(changes
        .into_iter()
        .map(|(mailbox_id, _)| mailbox_id)
        .collect())
}

fn invalid(message: impl Into<String>) -> StoreError {
    StoreError::InvalidInput {
        message: message.into(),
    }
}

#[cfg(test)]
mod tests;
