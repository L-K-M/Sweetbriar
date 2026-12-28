//! Blocking composition for body and attachment leases. The engine owns their lifetime.
use std::path::{Path, PathBuf};
use std::sync::Arc;

use sb_mime::{
    AttachmentError, DocumentSupport, Limits, RenderKind, extract_attachment, mail_document,
    render, render_input,
};
use sb_platform::RealFs;

use crate::{
    DraftAttachment, Fs, RenderWarningCode, RenditionCache, RenditionError, RenditionFiles,
    RenditionProtection, Resources, StoreError,
};

/// spec/07: a reader refuses a manifest over this, so none is written.
const MAX_MANIFEST_BYTES: usize = 4_000_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BodyKind {
    SanitizedHtml,
    PlainText,
    Source,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BodyLease {
    pub lease_id: String,
    pub kind: BodyKind,
    pub file_path: String,
    pub byte_length: u64,
    pub remote_content_blocked: u32,
    /// The domain the message claims to come from, when the account's own
    /// mail server says it failed that domain's check (spec/10 "Trust
    /// display").
    pub failed_sender: Option<String>,
    pub warnings: Vec<crate::RenderWarning>,
    pub manifest_path: Option<String>,
}

/// The parts of a message a forward takes along.
pub struct ForwardSource {
    pub text: String,
    pub attachments: Vec<DraftAttachment>,
    /// The display names of attachments that couldn't be decoded.
    pub unreadable: Vec<String>,
}

/// Keep `files` alive until the engine revokes the public lease.
pub struct PublishedBody {
    pub lease: BodyLease,
    pub files: RenditionFiles,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttachmentLease {
    pub lease_id: String,
    pub file_path: String,
    pub byte_length: u64,
    pub part_id: String,
    pub display_name: String,
    pub media_type: String,
}

/// Keep the decoded attachment alive independently of any body lease.
pub struct PublishedAttachment {
    pub lease: AttachmentLease,
    pub files: RenditionFiles,
}

pub(crate) fn unavailable(reason: impl Into<String>) -> StoreError {
    StoreError::Unavailable {
        reason: reason.into(),
        io_kind: None,
    }
}

/// The longest stem a generated attachment lease name keeps. The
/// extension adds at most a dot and twelve ASCII characters.
const MAX_ATTACHMENT_STEM_CHARS: usize = 48;
const MAX_ATTACHMENT_EXTENSION_CHARS: usize = 12;

/// A recognizable lease filename generated from the MIME reader's already
/// sanitized display name, which is never trusted as a path component: stems
/// keep only ASCII alphanumerics, with every other run collapsed to a
/// dash; a final extension is lowercased and kept only when it is a short
/// ASCII alphanumeric. Unicode-only and empty stems fall back to `attachment`.
fn attachment_file_name(display_name: &str) -> String {
    let display_name = display_name.trim();
    let (stem, extension) = match display_name.rsplit_once('.') {
        Some((stem, extension))
            if !extension.is_empty()
                && extension.len() <= MAX_ATTACHMENT_EXTENSION_CHARS
                && extension.bytes().all(|byte| byte.is_ascii_alphanumeric()) =>
        {
            (stem, Some(extension.to_ascii_lowercase()))
        }
        _ => (display_name, None),
    };

    let mut generated = String::new();
    let mut separator = false;
    for c in stem.chars() {
        if c.is_ascii_alphanumeric() {
            if generated.len() == MAX_ATTACHMENT_STEM_CHARS {
                break;
            }
            generated.push(c);
            separator = false;
        } else if !generated.is_empty() && !separator && generated.len() < MAX_ATTACHMENT_STEM_CHARS
        {
            generated.push('-');
            separator = true;
        }
    }
    while generated.ends_with('-') {
        generated.pop();
    }
    if generated.is_empty() {
        generated.push_str("attachment");
    }
    if let Some(extension) = extension {
        generated.push('.');
        generated.push_str(&extension);
    }
    generated
}

fn path_text(path: &Path) -> Result<String, StoreError> {
    path.to_str()
        .map(str::to_owned)
        .ok_or_else(|| unavailable("rendition paths must be valid UTF-8"))
}

pub(crate) fn cache_error(e: RenditionError) -> StoreError {
    unavailable(e.to_string())
}

/// `path` with its existing part resolved through symlinks and the
/// missing rest appended, so roots compare before either is created and
/// a rejected open creates no cache inside the data tree.
pub(crate) fn resolved(fs: &dyn Fs, path: &Path) -> std::io::Result<PathBuf> {
    if fs.metadata(path)?.is_some() {
        return fs.canonicalize(path);
    }
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut root = resolved(fs, parent)?;
    root.push(
        path.file_name()
            .ok_or_else(|| std::io::Error::other("invalid root"))?,
    );
    Ok(root)
}

impl Resources {
    /// Validate canonical roots before touching the disposable namespace.
    /// A held cache lock disables leases, not the rest of the core.
    pub fn open_with_cache(data_root: &Path, cache_root: &Path) -> Result<Self, StoreError> {
        Self::open_cache_on(data_root, cache_root, Arc::new(RealFs))
    }

    /// Inject cache filesystem operations for lease publication fault tests.
    #[cfg(feature = "test-seams")]
    pub fn open_with_cache_fs(
        data_root: &Path,
        cache_root: &Path,
        fs: Arc<dyn Fs>,
    ) -> Result<Self, StoreError> {
        Self::open_cache_on(data_root, cache_root, fs)
    }

    fn open_cache_on(
        data_root: &Path,
        cache_root: &Path,
        fs: Arc<dyn Fs>,
    ) -> Result<Self, StoreError> {
        let data = resolved(&RealFs, data_root).map_err(|e| unavailable(e.to_string()))?;
        let cache = resolved(&RealFs, cache_root).map_err(|e| unavailable(e.to_string()))?;
        if cache.starts_with(&data) || data.starts_with(cache.join("renditions")) {
            return Err(StoreError::InvalidInput {
                message: "cache root must be outside the data root, and renditions must not contain the data root".into(),
            });
        }
        let mut resources = Self::open(data_root)?;
        resources.renditions =
            match RenditionCache::open_on(cache_root, fs, Arc::new(sb_platform::OsRandom)) {
                Ok(cache) => Some(cache),
                Err(RenditionError::Locked) => None,
                Err(e) => return Err(cache_error(e)),
            };
        resources.log = Arc::new(crate::EventLog::open(
            cache_root,
            Arc::clone(&resources.clock),
        ));
        Ok(resources)
    }

    fn acquired_body(&self, message: i64) -> Result<Vec<u8>, StoreError> {
        let acquisition = self
            .read(|tx| crate::best_acquisition(tx, message))?
            .ok_or_else(|| unavailable("body is not acquired"))?;
        self.read_acquisition(&acquisition)
            .map_err(|error| match error {
                StoreError::NotFound { .. } => {
                    unavailable("body is not acquired: acquisition object is missing")
                }
                other => other,
            })
    }

    fn lease_cache(&self) -> Result<&RenditionCache, StoreError> {
        self.renditions
            .as_ref()
            .ok_or_else(|| unavailable("rendition cache is in use or not configured"))
    }

    pub fn publish_attachment(
        &self,
        message: i64,
        part_id: String,
    ) -> Result<PublishedAttachment, StoreError> {
        let bytes = self.acquired_body(message)?;
        let cache = self.lease_cache()?;
        let limits = Limits::default();
        // Extraction rechecks admission and only accepts attachment leaf IDs.
        let decoded =
            extract_attachment(&bytes, &part_id, &limits).map_err(|error| match error {
                AttachmentError::UnknownPart | AttachmentError::BodyPart => StoreError::NotFound {
                    what: "attachment".into(),
                },
                other => unavailable(format!("cannot extract attachment: {other:?}")),
            })?;
        let input = render_input(&bytes, &limits)
            .map_err(|error| unavailable(format!("cannot read attachment metadata: {error:?}")))?;
        let descriptor = input
            .attachments()
            .iter()
            .find(|attachment| attachment.part_id().as_str() == part_id)
            .ok_or_else(|| StoreError::NotFound {
                what: "attachment".into(),
            })?;
        let mut files = cache
            .reserve(&[decoded.len() as u64])
            .map_err(cache_error)?;
        let file_name = attachment_file_name(descriptor.display_name());
        let path = files
            .publish_named(0, &file_name, &decoded, RenditionProtection::Quarantine)
            .map_err(cache_error)?;
        Ok(PublishedAttachment {
            lease: AttachmentLease {
                lease_id: files.token().into(),
                file_path: path_text(&path)?,
                byte_length: decoded.len() as u64,
                part_id,
                display_name: descriptor.display_name().into(),
                media_type: descriptor.media_type().into(),
            },
            files,
        })
    }

    pub fn publish_body(
        &self,
        message: i64,
        preferred: BodyKind,
    ) -> Result<PublishedBody, StoreError> {
        let bytes = self.acquired_body(message)?;
        let cache = self.lease_cache()?;
        let failed_sender = self.failed_sender(message, &bytes)?;
        if preferred == BodyKind::Source {
            let mut files = cache.reserve(&[bytes.len() as u64]).map_err(cache_error)?;
            let path = files
                .publish_named(0, "source.eml", &bytes, RenditionProtection::Internal)
                .map_err(cache_error)?;
            return Ok(PublishedBody {
                lease: BodyLease {
                    lease_id: files.token().into(),
                    kind: BodyKind::Source,
                    file_path: path_text(&path)?,
                    byte_length: bytes.len() as u64,
                    remote_content_blocked: 0,
                    failed_sender,
                    warnings: vec![],
                    manifest_path: None,
                },
                files,
            });
        }
        let input = render_input(&bytes, &Limits::default())
            .map_err(|e| unavailable(format!("cannot render body: {e:?}")))?;
        let preferred = match preferred {
            BodyKind::SanitizedHtml => RenderKind::Html,
            _ => RenderKind::PlainText,
        };
        // The lease's token goes into the rendition's CID URLs, so the
        // lease comes first and is sized from the one rendition before
        // any bytes are written (spec/07). A refusal below drops it.
        let mut files = cache.reserve(&[]).map_err(cache_error)?;
        let rendition = render(&input, files.token(), preferred);
        // spec/07: past a budget the open is Unavailable, not the
        // renderer's placeholder.
        if rendition
            .warnings()
            .iter()
            .any(|warning| warning.code() == RenderWarningCode::RenditionLimit)
        {
            return Err(unavailable("rendition quota: 50,000,000 bytes per file"));
        }
        let manifest = rendition.manifest().to_json();
        if manifest.len() > MAX_MANIFEST_BYTES {
            return Err(unavailable("rendition quota: 4,000,000 bytes per manifest"));
        }
        let mut sizes = vec![rendition.content().len() as u64, manifest.len() as u64];
        sizes.extend(
            rendition
                .manifest()
                .resources()
                .iter()
                .map(|r| r.bytes().len() as u64),
        );
        files.size(&sizes).map_err(cache_error)?;
        let kind = match rendition.kind() {
            RenderKind::Html => BodyKind::SanitizedHtml,
            RenderKind::PlainText => BodyKind::PlainText,
        };
        let name = if kind == BodyKind::SanitizedHtml {
            "body.html"
        } else {
            "body.txt"
        };
        let path = files
            .publish_named(
                0,
                name,
                rendition.content().as_bytes(),
                RenditionProtection::Internal,
            )
            .map_err(cache_error)?;
        for (i, resource) in rendition.manifest().resources().iter().enumerate() {
            files
                .publish_named(
                    i + 2,
                    resource.file(),
                    resource.bytes(),
                    RenditionProtection::Internal,
                )
                .map_err(cache_error)?;
        }
        let manifest_path = files
            .publish_named(
                1,
                "manifest.json",
                manifest.as_bytes(),
                RenditionProtection::Internal,
            )
            .map_err(cache_error)?;
        Ok(PublishedBody {
            lease: BodyLease {
                lease_id: files.token().into(),
                kind,
                file_path: path_text(&path)?,
                byte_length: rendition.content().len() as u64,
                remote_content_blocked: rendition.remote_content_blocked(),
                failed_sender,
                warnings: rendition.warnings().to_vec(),
                manifest_path: Some(path_text(&manifest_path)?),
            },
            files,
        })
    }

    /// The acquired message's plain-text rendition, rendered in memory
    /// without publishing a lease file (spec/05 "Reply and forward
    /// drafts"): a reply quote never creates a cache file. A missing
    /// body is `Unavailable` and a parse failure is `Unavailable`
    /// naming it, like [`Self::publish_body`].
    pub fn acquired_plain_text(&self, message: i64) -> Result<String, StoreError> {
        let bytes = self.acquired_body(message)?;
        let input = render_input(&bytes, &Limits::default())
            .map_err(|e| unavailable(format!("cannot render body: {e:?}")))?;
        // The token only names the in-memory rendition; nothing is
        // published and no lease exists.
        let rendition = render(&input, &"0".repeat(64), RenderKind::PlainText);
        Ok(rendition.content().to_owned())
    }

    /// What a forward carries of an acquired message (spec/05 "Reply and
    /// forward drafts"): its plain-text rendition and every attachment the
    /// reader lists, each published for the draft's first revision. An
    /// attachment that can't be decoded is named, not dropped silently.
    /// Errors are [`Self::acquired_plain_text`]'s.
    pub fn forward_source(&self, message: i64) -> Result<ForwardSource, StoreError> {
        let bytes = self.acquired_body(message)?;
        let limits = Limits::default();
        let input = render_input(&bytes, &limits)
            .map_err(|e| unavailable(format!("cannot render body: {e:?}")))?;
        let rendition = render(&input, &"0".repeat(64), RenderKind::PlainText);
        let mut source = ForwardSource {
            text: rendition.content().to_owned(),
            attachments: Vec::new(),
            unreadable: Vec::new(),
        };
        for descriptor in input.attachments() {
            let filename = descriptor.display_name().to_owned();
            match extract_attachment(&bytes, descriptor.part_id().as_str(), &limits) {
                Ok(decoded) => source.attachments.push(DraftAttachment::New {
                    object: Arc::new(self.publish_draft_attachment(decoded.as_slice())?),
                    filename,
                    media_type: descriptor.media_type().to_owned(),
                    content_id: None,
                }),
                Err(_) => source.unreadable.push(filename),
            }
        }
        Ok(source)
    }

    /// The semantic reading document for one message (spec/08 Reader:
    /// Reading view), or [`DocumentSupport::Unsupported`] for sender
    /// layout. The acquisition lookup, budgets and error mapping are
    /// [`Self::publish_body`]'s: a missing body is `Unavailable`, a
    /// parse failure is `Unavailable` with the failure named, and an
    /// unknown message is `NotFound`.
    pub fn reading_document(&self, message: i64) -> Result<DocumentSupport, StoreError> {
        let bytes = self.acquired_body(message)?;
        mail_document(&bytes, &Limits::default())
            .map_err(|error| unavailable(format!("cannot build reading document: {error:?}")))
    }
}

#[cfg(test)]
mod tests {
    use super::attachment_file_name;

    #[test]
    fn attachment_file_names_are_generated_and_recognizable() {
        for (display_name, generated) in [
            ("Lease agreement.pdf", "Lease-agreement.pdf"),
            ("forward.eml", "forward.eml"),
            ("archive.tar.gz", "archive-tar.gz"),
            (".pdf", "attachment.pdf"),
            ("", "attachment"),
            ("   ", "attachment"),
            ("notes", "notes"),
            ("\u{53d1}\u{7968}.pdf", "attachment.pdf"),
            ("report.PDF", "report.pdf"),
            ("unsafe!.ext!", "unsafe-ext"),
        ] {
            assert_eq!(attachment_file_name(display_name), generated);
        }
    }

    #[test]
    fn attachment_file_names_are_bounded_ascii_components() {
        let long = attachment_file_name(&format!("{}.PDF", "x".repeat(200)));
        assert!(long.len() <= 48 + 1 + 12);
        assert!(long.starts_with(&"x".repeat(48)));
        assert!(long.ends_with(".pdf"));
        assert!(
            long.bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || b".-".contains(&byte))
        );
        assert!(!long.starts_with('.'));
        assert!(!long.contains(".."));
    }
}
