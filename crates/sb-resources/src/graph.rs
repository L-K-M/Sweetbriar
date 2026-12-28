//! Bridge the Graph transport, received MIME and durable archive.
use sb_store::{ObjectStore, StoreError, WritePriority, await_write};

use crate::{Resources, acquire};

pub use sb_graph::{Client, Edit, Error, Folder, Grant, Location, Message, OmittedScope, Page};
pub use sb_store::graph::{
    GraphAccount, GraphMailbox, GraphMessage, UnfetchedReason, commit_submission, connect_graph,
    due_unfetched, filing_account, filing_grant, forget_unfetched, graph_accounts, graph_attention,
    graph_checkpoint, graph_id, graph_mailbox, has_sender, leave_search_folder, note_unfetched,
    recover_submissions, retire_graph_mailbox, set_sender, special_folder, unfetched_count,
    update_graph_message, vanish_graph_messages,
};

/// Run on the engine's counted blocking pool. Publish before committing
/// provenance and the parsed summary in the writer transaction.
pub fn acquire(
    resources: &Resources,
    message: GraphMessage,
    mime: &[u8],
) -> Result<(), StoreError> {
    let summary = acquire::summary(&sb_mime::parse(mime, &sb_mime::Limits::default()));
    let object = resources.store.objects().publish(mime)?;
    let now = resources.now();
    await_write(resources.write(WritePriority::Sync, move |tx| {
        sb_store::graph::insert_graph_message(tx, &message, &object, &summary, now)
    }))
}

impl Resources {
    /// Never resolve a stored IMAP or Proton reference against this service.
    pub fn graph_secrets(&self) -> &dyn crate::SecretStore {
        self.graph_secrets.as_ref()
    }
}
