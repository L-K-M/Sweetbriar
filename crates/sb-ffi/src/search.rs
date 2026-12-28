//! Checked Search text/JSON queries across FFI (spec/06, spec/07).

use std::sync::Arc;

use crate::{CancelToken, Core, CoreError};

mod controls;
pub use controls::SearchRebuildStarted;
mod coverage;
pub use coverage::{
    Coverage, SearchIndexState, SearchIoCode, SearchLimitation, SearchRebuildPhase,
    SearchRebuildProgress, SearchScope,
};
mod windows;
pub use windows::{SearchSort, SearchSpec, SearchStatus};

/// Required defaults, consumed only by date values that omit context, and
/// whether the text is still being typed.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ParseContext {
    pub tz: String,
    /// UTC milliseconds since the Unix epoch.
    pub clock: i64,
    /// The text's last word may still grow: it matches every word it
    /// starts (spec/06 "Text still being typed").
    pub typing: bool,
}

impl ParseContext {
    fn into_service(self) -> sb_service::ParseContext {
        sb_service::ParseContext {
            tz: self.tz,
            clock: self.clock,
            typing: self.typing,
        }
    }
}

#[uniffi::export]
impl Core {
    /// Parse text to canonical v1 JSON, preserving typed UTF8 error spans.
    pub async fn parse_search(
        &self,
        token: Arc<CancelToken>,
        text: String,
        context: ParseContext,
    ) -> Result<String, CoreError> {
        self.query(&token, async |core| {
            core.parse_search(text, context.into_service()).await
        })
        .await
    }

    /// Validate JSON then format canonical text with explicit date context.
    pub async fn format_search(
        &self,
        token: Arc<CancelToken>,
        query_json: String,
    ) -> Result<String, CoreError> {
        self.query(&token, async |core| core.format_search(query_json).await)
            .await
    }
}

#[cfg(test)]
mod tests;
