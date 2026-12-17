//! Bridge the Graph transport, received MIME and durable archive.
use sb_store::{ObjectStore, StoreError, WritePriority, await_write};

use crate::{Resources, acquire};

pub use sb_graph::{Client, Error, Folder, Grant, Message, Page};
pub use sb_store::graph::{
    GraphAccount, GraphMailbox, GraphMessage, connect_graph, graph_accounts, graph_attention,
    graph_checkpoint, graph_id, graph_mailbox, update_graph_message,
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
