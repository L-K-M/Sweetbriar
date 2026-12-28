//! Header-field extraction shared by the fully-admitted path (upstream
//! `Message` headers) and the partial path (a bounded re-parse of the
//! root header block), plus the bounded snippet decoder for partial
//! input. All upstream types stay private to this crate: everything
//! leaves here as `MessageSummary` fields.

use mail_parser::decoders::base64::base64_decode;
use mail_parser::decoders::charsets::map::charset_decoder;
use mail_parser::decoders::quoted_printable::quoted_printable_decode;
use mail_parser::parsers::preview::preview_text;
use mail_parser::{
    Addr, Address, Header, HeaderName, HeaderValue, Message, MessageParser, PartType,
};

use sb_types::time::Timestamp;

use crate::limits::SNIPPET_BYTES;
use crate::search_document::{HiddenText, html_to_plain_text};
use crate::summary::{MailboxAddress, MessageSummary};
use crate::walk::{Cte, Region, TextExtent};

/// `X-Original-To`: not a `HeaderName` variant, so matched via `Other`.
fn x_original_to() -> HeaderName<'static> {
    HeaderName::from("x-original-to")
}

/// The headers that mark an automatic message: RFC 3834's field, and
/// what responders older than it send.
const AUTO_SUBMITTED: &str = "auto-submitted";
const X_AUTOREPLY: &str = "x-autoreply";
const X_AUTORESPOND: &str = "x-autorespond";
const PRECEDENCE: &str = "precedence";

/// Parser for the summary's header fields (and only those). Used on the
/// bounded root header block in the partial path; the admitted path's
/// upstream `MessageParser` is configured identically so both paths
/// extract the same values.
pub(crate) fn summary_parser() -> MessageParser {
    MessageParser::new()
        .with_minimal_headers()
        .with_message_ids()
        .header_id(HeaderName::ListId)
        .header_address(HeaderName::DeliveredTo)
        .header_address(x_original_to())
        .header_text(HeaderName::from(AUTO_SUBMITTED))
        .header_text(HeaderName::from(X_AUTOREPLY))
        .header_text(HeaderName::from(X_AUTORESPOND))
        .header_text(HeaderName::from(PRECEDENCE))
        .default_header_ignore()
}

/// The first header value named `name`.
fn field<'h>(headers: &'h [Header<'h>], name: HeaderName) -> Option<&'h HeaderValue<'h>> {
    headers.iter().find(|h| h.name == name).map(|h| &h.value)
}

/// All values of headers named `name`.
fn fields<'h>(
    headers: &'h [Header<'h>],
    name: HeaderName,
) -> impl Iterator<Item = &'h HeaderValue<'h>> {
    headers
        .iter()
        .filter(move |h| h.name == name)
        .map(|h| &h.value)
}

/// First text value of a header, owned.
pub(crate) fn text_of(headers: &[Header<'_>], name: HeaderName) -> Option<String> {
    field(headers, name)
        .and_then(HeaderValue::as_text)
        .map(str::to_string)
}

/// First id of an id-list header (`as_text_list`), owned.
fn id_of(headers: &[Header<'_>], name: HeaderName) -> Option<String> {
    field(headers, name)
        .and_then(HeaderValue::as_text_list)
        .and_then(|l| l.first().map(|s| s.to_string()))
}

/// Every `Addr` in an `Address`, flattening groups.
fn flatten<'a>(address: &'a Address<'a>) -> Vec<&'a Addr<'a>> {
    match address {
        Address::List(list) => list.iter().collect(),
        Address::Group(groups) => groups.iter().flat_map(|g| g.addresses.iter()).collect(),
    }
}

/// All mailboxes across every occurrence of an address header.
pub(crate) fn mailboxes(headers: &[Header<'_>], name: HeaderName) -> Vec<MailboxAddress> {
    let mut out = Vec::new();
    for value in fields(headers, name) {
        if let Some(address) = value.as_address() {
            out.extend(flatten(address).iter().map(|a| {
                MailboxAddress::new(
                    a.name().map(str::to_string),
                    a.address().map(str::to_string),
                )
            }));
        }
    }
    out
}

/// `Date` → UTC milliseconds. An out-of-range `DateTime` is not a date.
fn date_of(headers: &[Header<'_>]) -> Option<Timestamp> {
    let dt = field(headers, HeaderName::Date)?.as_datetime()?;
    if !dt.is_valid() {
        return None;
    }
    Some(Timestamp::from_millis(
        dt.to_timestamp().checked_mul(1_000)?,
    ))
}

/// Whether a program sent the message by itself, such as an
/// out-of-office reply or a delivery report (RFC 3834). Every
/// `Auto-Submitted` value but `no` says so, whatever parameters or
/// comment follow it; `X-Autoreply` and `X-Autorespond` say so by
/// presence, whatever their value; of `Precedence` only `auto_reply`
/// does, since mailing lists carry the others.
fn is_automatic(headers: &[Header<'_>]) -> bool {
    let first_word = |name: &'static str| {
        let text = text_of(headers, HeaderName::from(name))?;
        let word = text
            .trim_start()
            .split(|c: char| c == ';' || c == '(' || c.is_whitespace())
            .next()?;
        (!word.is_empty()).then(|| word.to_ascii_lowercase())
    };
    first_word(AUTO_SUBMITTED).is_some_and(|word| word != "no")
        || [X_AUTOREPLY, X_AUTORESPOND]
            .into_iter()
            .any(|name| field(headers, HeaderName::from(name)).is_some())
        || first_word(PRECEDENCE).is_some_and(|word| word == "auto_reply")
}

/// Fill a summary's header fields from any parsed header block —
/// `message.parts[0].headers` on the admitted path, or a bounded
/// re-parse of the root block on the partial path.
pub(crate) fn extract_headers(headers: &[Header<'_>], summary: &mut MessageSummary) {
    summary.set_message_id(id_of(headers, HeaderName::MessageId));
    summary.set_subject(text_of(headers, HeaderName::Subject));
    summary.set_from(mailboxes(headers, HeaderName::From).into_iter().next());
    summary.set_reply_to(mailboxes(headers, HeaderName::ReplyTo));
    summary.set_to(mailboxes(headers, HeaderName::To));
    summary.set_cc(mailboxes(headers, HeaderName::Cc));
    summary.set_date(date_of(headers));
    summary.set_in_reply_to(id_of(headers, HeaderName::InReplyTo));
    summary.set_references(
        fields(headers, HeaderName::References)
            .filter_map(HeaderValue::as_text_list)
            .flatten()
            .map(|s| s.to_string())
            .collect(),
    );
    summary.set_list_id(id_of(headers, HeaderName::ListId));
    summary.set_automatic(is_automatic(headers));
    let mut delivered = Vec::new();
    for name in [HeaderName::DeliveredTo, x_original_to()] {
        for value in fields(headers, name) {
            if let Some(address) = value.as_address() {
                delivered.extend(
                    flatten(address)
                        .iter()
                        .filter_map(|a| a.address().map(str::to_string)),
                );
            }
        }
    }
    summary.set_delivered_to(delivered);
}

fn plain_preview(text: &str) -> Option<String> {
    let snippet = preview_text(text.into(), SNIPPET_BYTES);
    (!snippet.is_empty()).then(|| snippet.into_owned())
}

fn html_preview(html: &str) -> Option<String> {
    plain_preview(&html_to_plain_text(html, HiddenText::Kept))
}

/// Preview the body part upstream `Message::body_preview` would choose,
/// with HTML reduced by the bounded block-aware extractor instead of
/// upstream's HTML reducer.
pub(crate) fn body_preview(message: &Message<'_>) -> Option<String> {
    let id = if message.text_body.is_empty() {
        message.html_body.first()?
    } else {
        message.text_body.first()?
    };
    match &message.parts.get(*id as usize)?.body {
        PartType::Text(text) => plain_preview(text.as_ref()),
        PartType::Html(html) => html_preview(html.as_ref()),
        _ => None,
    }
}

/// Bounded plain-text snippet for the partial path: decode the extent
/// (its decoded size was budget-checked at admission), reduce HTML,
/// truncate on a UTF-8 boundary via upstream `preview_text`.
pub(crate) fn extent_snippet(regions: &[Region<'_>], extent: &TextExtent) -> Option<String> {
    let bytes = regions
        .get(extent.region)?
        .bytes()
        .get(extent.range.clone())?;
    let decoded = match extent.cte {
        Cte::Identity => std::borrow::Cow::Borrowed(bytes),
        Cte::Base64 => base64_decode(bytes)?.into(),
        Cte::QuotedPrintable => quoted_printable_decode(bytes)?.into(),
    };
    let text = match extent.charset.as_deref().and_then(charset_decoder) {
        Some(decode) => decode(&decoded),
        None => String::from_utf8_lossy(&decoded).into_owned(),
    };
    if extent.html {
        html_preview(&text)
    } else {
        plain_preview(&text)
    }
}
