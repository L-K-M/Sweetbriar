//! Header text upstream decodes with losses (spec/02 `d_message_summary`).
//!
//! Upstream decodes each RFC 2047 encoded word alone and reads raw header
//! bytes as UTF-8. Two kinds of real mail lose letters that way: a letter
//! split across two neighbouring words, which RFC 2047 forbids and some
//! senders write anyway, and unencoded text in the message's own charset.
//! Both leave U+FFFD in the decoded value, so only a field holding one is
//! rebuilt here, as UTF-8 with whole encoded words, and parsed again.

use std::borrow::Cow;

use encoding_rs::{Encoding, UTF_8, WINDOWS_1252};
use mail_parser::decoders::base64::base64_decode;
use mail_parser::parsers::MessageStream;
use mail_parser::{Address, Header, HeaderName, HeaderValue, Message, MimeHeaders};

use crate::extract::summary_parser;

const LOST: char = '\u{fffd}';

/// Read `headers` with `read`, after rebuilding the fields that lost
/// letters. `data` is what the headers' offsets point into. `charset` is
/// the message's declared one, for raw bytes that aren't UTF-8.
pub(crate) fn with_whole_text<T>(
    headers: &[Header<'_>],
    data: &[u8],
    charset: Option<&str>,
    read: impl FnOnce(&[Header<'_>]) -> T,
) -> T {
    if !headers.iter().any(|header| lost_text(&header.value)) {
        return read(headers);
    }

    let raw = raw_encoding(charset);
    let mut block = Vec::new();
    for header in headers {
        let name = header.offset_field as usize..header.offset_start as usize;
        let value = header.offset_start as usize..header.offset_end as usize;
        let (Some(name), Some(value)) = (data.get(name), data.get(value)) else {
            // Offsets into another buffer: keep what upstream decoded.
            return read(headers);
        };
        block.extend_from_slice(name);
        if lost_text(&header.value) {
            block.extend_from_slice(whole_words(&utf8(value, raw)).as_bytes());
        } else {
            block.extend_from_slice(value);
        }
        if !block.ends_with(b"\n") {
            block.extend_from_slice(b"\r\n");
        }
    }
    block.extend_from_slice(b"\r\n");

    let mut again = Vec::new();
    MessageStream::new(&block).parse_headers(&summary_parser(), &mut again);
    read(&again)
}

/// The charset the message declares: its own, else its first text part's.
pub(crate) fn declared_charset<'m>(message: &'m Message<'_>) -> Option<&'m str> {
    message
        .parts
        .iter()
        .find_map(|part| part.content_type()?.attribute("charset"))
}

/// The charset a header block's own `Content-Type` declares.
pub(crate) fn block_charset<'h>(headers: &'h [Header<'_>]) -> Option<&'h str> {
    headers
        .iter()
        .find(|header| header.name == HeaderName::ContentType)?
        .value
        .as_content_type()?
        .attribute("charset")
}

fn lost_text(value: &HeaderValue<'_>) -> bool {
    let lost = |text: &Option<Cow<'_, str>>| text.as_deref().is_some_and(|t| t.contains(LOST));
    match value {
        HeaderValue::Text(text) => text.contains(LOST),
        HeaderValue::Address(Address::List(list)) => {
            list.iter().any(|a| lost(&a.name) || lost(&a.address))
        }
        HeaderValue::Address(Address::Group(groups)) => groups.iter().any(|group| {
            lost(&group.name)
                || group
                    .addresses
                    .iter()
                    .any(|a| lost(&a.name) || lost(&a.address))
        }),
        _ => false,
    }
}

/// How to read raw header bytes that aren't UTF-8: the declared charset
/// where ASCII keeps its meaning, else windows-1252, as browsers do.
fn raw_encoding(charset: Option<&str>) -> &'static Encoding {
    charset
        .and_then(|label| Encoding::for_label(label.as_bytes()))
        .filter(|encoding| encoding.is_ascii_compatible() && *encoding != UTF_8)
        .unwrap_or(WINDOWS_1252)
}

fn utf8<'v>(value: &'v [u8], raw: &'static Encoding) -> Cow<'v, str> {
    match std::str::from_utf8(value) {
        Ok(text) => Cow::Borrowed(text),
        Err(_) => raw.decode_without_bom_handling(value).0,
    }
}

/// One encoded word, `=?charset?encoding?text?=`.
struct Word<'v> {
    charset: &'v str,
    bytes: Vec<u8>,
    /// Where the word ends in the text it was read from.
    end: usize,
}

/// Join each run of neighbouring words whose bytes only decode together.
fn whole_words(text: &str) -> String {
    let mut whole = String::with_capacity(text.len());
    let mut at = 0;
    while let Some(found) = text[at..].find("=?") {
        let start = at + found;
        whole.push_str(&text[at..start]);
        let run = run_at(text, start);
        let Some(last) = run.last() else {
            whole.push_str("=?");
            at = start + 2;
            continue;
        };
        match joined(&run) {
            Some(decoded) => {
                whole.push_str("=?utf-8?B?");
                whole.push_str(&base64(decoded.as_bytes()));
                whole.push_str("?=");
            }
            None => whole.push_str(&text[start..last.end]),
        }
        at = last.end;
    }
    whole.push_str(&text[at..]);
    whole
}

/// The words of one charset from `start`, with only white space between.
fn run_at(text: &str, start: usize) -> Vec<Word<'_>> {
    let mut run: Vec<Word<'_>> = Vec::new();
    let mut at = start;
    while let Some(word) = word_at(text, at) {
        if run
            .first()
            .is_some_and(|first| !first.charset.eq_ignore_ascii_case(word.charset))
        {
            break;
        }
        let rest = &text[word.end..];
        at = word.end + (rest.len() - rest.trim_start_matches([' ', '\t', '\r', '\n']).len());
        run.push(word);
    }
    run
}

fn word_at(text: &str, start: usize) -> Option<Word<'_>> {
    let body = text[start..].strip_prefix("=?")?;
    let (charset, rest) = body.split_once('?')?;
    let (encoding, rest) = rest.split_once('?')?;
    let (encoded, rest) = rest.split_once("?=")?;
    if charset.is_empty() || !charset.bytes().all(|b| b.is_ascii_graphic()) {
        return None;
    }
    let bytes = match encoding {
        "B" | "b" => base64_decode(encoded.as_bytes())?,
        "Q" | "q" => q_decode(encoded)?,
        _ => return None,
    };
    Some(Word {
        // RFC 2231 lets a language follow the charset.
        charset: charset.split('*').next().unwrap_or(charset),
        bytes,
        end: text.len() - rest.len(),
    })
}

/// The run's text, if some word fails alone and the run as a whole does
/// not. Anything else stays as upstream reads it.
fn joined(run: &[Word<'_>]) -> Option<String> {
    let encoding = Encoding::for_label(run.first()?.charset.as_bytes())?;
    let decode = |bytes: &[u8]| {
        encoding
            .decode_without_bom_handling_and_without_replacement(bytes)
            .map(Cow::into_owned)
    };
    if run.iter().all(|word| decode(&word.bytes).is_some()) {
        return None;
    }
    let bytes: Vec<u8> = run.iter().flat_map(|word| &word.bytes).copied().collect();
    decode(&bytes)
}

fn q_decode(encoded: &str) -> Option<Vec<u8>> {
    let mut bytes = encoded.bytes();
    let mut decoded = Vec::with_capacity(encoded.len());
    while let Some(byte) = bytes.next() {
        decoded.push(match byte {
            b'_' => b' ',
            b'=' => {
                let mut digit = || char::from(bytes.next()?).to_digit(16);
                (digit()? * 16 + digit()?) as u8
            }
            other => other,
        });
    }
    Some(decoded)
}

fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut encoded = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let group = chunk
            .iter()
            .fold(0u32, |group, &byte| group << 8 | u32::from(byte))
            << (8 * (3 - chunk.len()));
        for index in 0..4 {
            encoded.push(if index <= chunk.len() {
                char::from(ALPHABET[(group >> (18 - 6 * index) & 63) as usize])
            } else {
                '='
            });
        }
    }
    encoded
}

#[cfg(test)]
mod tests;
