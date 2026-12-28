//! Tests for `sb_mime::parse`: the synthetic `fixtures/eml` corpus with
//! insta snapshots, plus generated inputs for every spec/10 boundary.
//! Giant inputs are generated in memory; fixtures stay reviewable.

use std::path::Path;

use crate::{
    Limits, MAX_DECODED_PART_BYTES, MAX_DEPTH, MAX_HEADER_BYTES, MAX_HEADER_FIELDS,
    MAX_MESSAGE_BYTES, MAX_PARTS, ParseFailure, ParseOutcome, ParseWarning, SNIPPET_BYTES, parse,
};

/// Header-line marker that trips `crate::tripwire` in test builds.
pub(crate) const TRIPWIRE_MARKER: &[u8] = b"X-SbMime-Tripwire: panic";

fn fixture(name: &str) -> Vec<u8> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../fixtures/eml")
        .join(name);
    std::fs::read(&path).unwrap_or_else(|e| panic!("read {path:?}: {e}"))
}

fn assert_parsed(bytes: &[u8]) -> crate::MessageSummary {
    match parse(bytes, &Limits::default()) {
        ParseOutcome::Parsed(s) => s,
        other => panic!("expected Parsed, got {other:?}"),
    }
}

fn assert_partial(bytes: &[u8]) -> (crate::MessageSummary, Vec<ParseWarning>) {
    assert_partial_limits(bytes, &Limits::default())
}

fn assert_partial_limits(
    bytes: &[u8],
    limits: &Limits,
) -> (crate::MessageSummary, Vec<ParseWarning>) {
    match parse(bytes, limits) {
        ParseOutcome::Partial { summary, warnings } => (summary, warnings),
        other => panic!("expected Partial, got {other:?}"),
    }
}

// ---- generated-input builders ----

/// `levels` nested `multipart/mixed` wrappers around a text/plain leaf.
/// The leaf ends up at depth `levels + 1` (root entity = 1).
fn nested_multipart(levels: usize) -> Vec<u8> {
    let mut entity = b"Content-Type: text/plain\r\n\r\nleaf\r\n".to_vec();
    for i in (0..levels).rev() {
        let mut wrapped =
            format!("Content-Type: multipart/mixed; boundary=b{i}\r\n\r\n--b{i}\r\n").into_bytes();
        wrapped.extend_from_slice(&entity);
        wrapped.extend_from_slice(format!("\r\n--b{i}--\r\n").as_bytes());
        entity = wrapped;
    }
    let mut msg = b"Subject: nested\r\n".to_vec();
    msg.extend_from_slice(&entity);
    msg
}

/// One multipart with `leaves` text/plain siblings: total entities =
/// `leaves + 1` (the container counts too).
fn many_parts(leaves: usize) -> Vec<u8> {
    let mut msg = b"Subject: many\r\nContent-Type: multipart/mixed; boundary=bb\r\n\r\n".to_vec();
    for _ in 0..leaves {
        msg.extend_from_slice(b"--bb\r\nContent-Type: text/plain\r\n\r\nx\r\n");
    }
    msg.extend_from_slice(b"--bb--\r\n");
    msg
}

/// Base64-encode (line-folded at 76 cols like a real MUA would emit).
fn b64(bytes: &[u8]) -> Vec<u8> {
    const A: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = Vec::with_capacity(bytes.len() / 3 * 4 + 64);
    let mut col = 0;
    for chunk in bytes.chunks(3) {
        let (b0, b1, b2) = (
            chunk[0] as u32,
            *chunk.get(1).unwrap_or(&0) as u32,
            *chunk.get(2).unwrap_or(&0) as u32,
        );
        let n = (b0 << 16) | (b1 << 8) | b2;
        let chars = [
            A[(n >> 18) as usize & 63],
            A[(n >> 12) as usize & 63],
            if chunk.len() > 1 {
                A[(n >> 6) as usize & 63]
            } else {
                b'='
            },
            if chunk.len() > 2 {
                A[n as usize & 63]
            } else {
                b'='
            },
        ];
        out.extend_from_slice(&chars);
        col += 4;
        if col == 76 {
            out.extend_from_slice(b"\r\n");
            col = 0;
        }
    }
    if col != 0 {
        out.extend_from_slice(b"\r\n");
    }
    out
}

/// `levels` of base64-encoded `message/rfc822` nesting: each level is an
/// entity whose decoded body is the next message.
fn encoded_nested(levels: usize) -> Vec<u8> {
    let mut inner = b"Subject: innermost\r\nContent-Type: text/plain\r\n\r\nleaf\r\n".to_vec();
    for _ in 0..levels {
        let mut e =
            b"Content-Type: message/rfc822\r\nContent-Transfer-Encoding: base64\r\n\r\n".to_vec();
        e.extend_from_slice(&b64(&inner));
        inner = e;
    }
    let mut msg = b"Subject: encoded-nest\r\n".to_vec();
    msg.extend_from_slice(&inner);
    msg
}

// ---- fixture corpus (insta snapshots) ----

#[test]
fn fixture_corpus() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/eml");
    let mut names: Vec<_> = std::fs::read_dir(&dir)
        .unwrap_or_else(|e| panic!("read_dir {dir:?}: {e}"))
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .filter(|n| n.ends_with(".eml"))
        .collect();
    names.sort();
    assert!(!names.is_empty(), "no fixtures in {dir:?}");
    for name in names {
        let bytes = fixture(&name);
        let outcome = parse(&bytes, &Limits::default());
        insta::assert_debug_snapshot!(name.trim_end_matches(".eml"), outcome);
    }
}

#[test]
fn flowed_fixture_keeps_its_trailing_spaces() {
    // format=flowed depends on literal trailing spaces (RFC 3676 soft
    // breaks) — exactly what editors and whitespace-stripping tools
    // silently remove. Guard the fixture against silent rot.
    let bytes = fixture("format-flowed.eml");
    assert!(
        bytes.windows(2).any(|w| w == b" \n" || w == b" \r"),
        "format-flowed.eml lost its load-bearing trailing spaces"
    );
}

// ---- required summary fields ----

#[test]
fn extracts_all_summary_fields() {
    let s = assert_parsed(&fixture("headers.eml"));
    // Upstream strips the <...> wrappers from id fields.
    assert_eq!(s.message_id(), Some("id-1@example.com"));
    assert_eq!(s.subject(), Some("See attachment"));
    let from = s.from().unwrap();
    assert_eq!(from.name(), Some("Alice Sender"));
    assert_eq!(from.address(), Some("alice@example.com"));
    assert_eq!(s.to().len(), 2);
    assert_eq!(s.cc().len(), 1);
    assert_eq!(s.reply_to().len(), 1);
    assert_eq!(s.in_reply_to(), Some("id-0@example.com"));
    assert_eq!(s.references().len(), 2);
    assert_eq!(s.list_id(), Some("sweetbriar.example.com"));
    assert_eq!(
        s.delivered_to(),
        &["owner@example.com", "alias@example.com"]
    );
    assert!(s.date().is_some());
    assert!(s.snippet().is_some());
}

/// RFC 3834's field, the older spellings and `Precedence` mark a
/// message nobody wrote; a mailing list's `Precedence` and
/// `Auto-Submitted: no` don't.
#[test]
fn automatic_messages_are_told_apart() {
    for (header, automatic) in [
        ("Auto-Submitted: auto-replied", true),
        (
            "AUTO-SUBMITTED: Auto-Replied; owner-email=\"a@example.com\"",
            true,
        ),
        ("Auto-Submitted: auto-generated (delivery report)", true),
        ("Auto-Submitted: auto-notified", true),
        ("Auto-Submitted: no", false),
        ("Auto-Submitted: No; reason=x", false),
        ("Auto-Submitted:", false),
        ("X-Autoreply: yes", true),
        ("X-Autoreply:", true),
        ("X-Autoreply: no", true),
        ("X-Autorespond: Re: Lunch", true),
        ("X-Autorespond:", true),
        ("X-Autorespond: no", true),
        ("Precedence: auto_reply", true),
        ("Precedence: bulk", false),
        ("Precedence: list", false),
        ("X-Other: auto-replied", false),
    ] {
        let message = format!("From: a@example.com\r\n{header}\r\n\r\nAway until Monday.\r\n");
        let summary = assert_parsed(message.as_bytes());
        assert_eq!(summary.automatic(), automatic, "{header}");
    }
}

// ---- spec/10 boundaries (generated inputs) ----

#[test]
fn depth_at_and_over_limit() {
    // leaf at depth MAX_DEPTH: MAX_DEPTH-1 multipart wrappers — admitted.
    let ok = nested_multipart(MAX_DEPTH as usize - 1);
    assert!(matches!(
        parse(&ok, &Limits::default()),
        ParseOutcome::Parsed(_)
    ));
    // leaf at depth MAX_DEPTH+1: Partial + TooDeep.
    let over = nested_multipart(MAX_DEPTH as usize);
    let (_, warnings) = assert_partial(&over);
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::TooDeep { limit } if *limit == MAX_DEPTH)),
        "{warnings:?}"
    );
}

#[test]
fn parts_at_and_over_limit() {
    // 9,999 leaves + container = 10,000 parts: admitted.
    let ok = many_parts(MAX_PARTS as usize - 1);
    assert!(matches!(
        parse(&ok, &Limits::default()),
        ParseOutcome::Parsed(_)
    ));
    // One more leaf: Partial + TooManyParts.
    let over = many_parts(MAX_PARTS as usize);
    let (_, warnings) = assert_partial(&over);
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::TooManyParts { limit } if *limit == MAX_PARTS)),
        "{warnings:?}"
    );
}

#[test]
fn message_bytes_ceiling() {
    // Cheap path: a lowered budget hits the same check.
    let limits = Limits::default().with_max_message_bytes(64);
    let over = fixture("headers.eml");
    match parse(&over, &limits) {
        ParseOutcome::Partial { warnings, .. } => assert!(
            warnings
                .iter()
                .any(|w| matches!(w, ParseWarning::MessageTooLarge { limit: 64 })),
            "{warnings:?}"
        ),
        other => panic!("expected Partial, got {other:?}"),
    }
    // Real ceiling: 17 header bytes + MAX_MESSAGE_BYTES of body.
    let mut big = b"Subject: big\r\n\r\n".to_vec();
    big.extend(std::iter::repeat_n(b'x', MAX_MESSAGE_BYTES));
    let (_, warnings) = assert_partial(&big);
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::MessageTooLarge { limit } if *limit == MAX_MESSAGE_BYTES as u64)),
        "{warnings:?}"
    );
}

#[test]
fn decoded_part_ceiling() {
    // MAX_DECODED_PART_BYTES+1 of text in one part: over the decoded
    // cap, under the message cap. Bound check fires before decode.
    let mut big = b"Subject: big part\r\nContent-Type: text/plain\r\n\r\n".to_vec();
    big.extend(std::iter::repeat_n(
        b'x',
        MAX_DECODED_PART_BYTES as usize + 1,
    ));
    let (_, warnings) = assert_partial(&big);
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::PartTooLarge { limit } if *limit == MAX_DECODED_PART_BYTES)),
        "{warnings:?}"
    );
}

#[test]
fn encoded_part_bound_before_decode() {
    // A 40 MB blob base64-encodes to ~53 MB and decodes back to 40 MB
    // > cap: the bound must trip from the *encoded* extent, without
    // materializing the decode.
    let raw = vec![b'x'; 40_000_000];
    let encoded = b64(&raw);
    let mut msg =
        b"Subject: big b64\r\nContent-Type: application/octet-stream\r\nContent-Transfer-Encoding: base64\r\n\r\n"
            .to_vec();
    msg.extend_from_slice(&encoded);
    let (_, warnings) = assert_partial(&msg);
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::PartTooLarge { .. })),
        "{warnings:?}"
    );
    // And a lowered budget does it cheaply.
    let small = Limits::default().with_max_decoded_part_bytes(64);
    let mut over = b"Content-Type: text/plain\r\n\r\n".to_vec();
    over.extend(std::iter::repeat_n(b'x', 100));
    let (_, warnings) = match parse(&over, &small) {
        ParseOutcome::Partial { summary, warnings } => (summary, warnings),
        other => panic!("expected Partial, got {other:?}"),
    };
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::PartTooLarge { limit: 64 })),
        "{warnings:?}"
    );
}

#[test]
fn header_byte_and_count_ceilings() {
    // One header block over the byte budget: the field body alone
    // exceeds it, so the block trips under any counting contract.
    let mut msg = b"Subject: ".to_vec();
    msg.extend(std::iter::repeat_n(b'x', MAX_HEADER_BYTES + 1));
    msg.extend_from_slice(b"\r\n\r\nbody");
    let (_, warnings) = assert_partial(&msg);
    assert!(
        warnings.iter().any(
            |w| matches!(w, ParseWarning::HeaderBlockTooLarge { limit } if *limit == MAX_HEADER_BYTES as u64)
        ),
        "{warnings:?}"
    );

    // MAX_HEADER_FIELDS + 1 fields.
    let mut msg = Vec::new();
    for i in 0..=MAX_HEADER_FIELDS {
        msg.extend_from_slice(format!("X-Fill-{i}: v\r\n").as_bytes());
    }
    msg.extend_from_slice(b"\r\nbody");
    let (_, warnings) = assert_partial(&msg);
    assert!(
        warnings.iter().any(
            |w| matches!(w, ParseWarning::TooManyHeaderFields { limit } if *limit == MAX_HEADER_FIELDS as u64)
        ),
        "{warnings:?}"
    );
}

#[test]
fn folded_lines_count_as_one_field() {
    // 3 RFC fields but 7 content lines: a line-based count would trip
    // max_header_fields(3); the RFC-field count (upstream semantics)
    // admits it.
    let mut msg = Vec::new();
    msg.extend_from_slice(b"Received: hop1\r\n\twith continuation\r\n\tand more\r\n");
    msg.extend_from_slice(b"Received: hop2\r\n\tfolded too\r\n");
    msg.extend_from_slice(b"Subject: folded\r\n\r\nbody");
    let limits = Limits::default().with_max_header_fields(3);
    match parse(&msg, &limits) {
        ParseOutcome::Parsed(s) => assert_eq!(s.subject(), Some("folded")),
        other => panic!("expected Parsed, got {other:?}"),
    }
}

#[test]
fn encoded_nesting_bound() {
    // 3 encoded rfc822 levels decode fine.
    let ok = encoded_nested(3);
    assert!(matches!(
        parse(&ok, &Limits::default()),
        ParseOutcome::Parsed(_)
    ));
    // The 4th stays an opaque attachment: NestedTooDeep + upstream's
    // own encoding flag → Malformed.
    let over = encoded_nested(4);
    let (_, warnings) = assert_partial(&over);
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::NestedTooDeep { .. })),
        "{warnings:?}"
    );
}

#[test]
fn nested_unencoded_rfc822_parsed() {
    let s = assert_parsed(&fixture("rfc822-forward.eml"));
    assert!(s.has_attachments());
}

// ---- malformed / hostile recovery ----

#[test]
fn empty_fails_garbage_is_lenient() {
    // Nothing parseable at all → Failed(Unparseable).
    match parse(b"", &Limits::default()) {
        ParseOutcome::Failed(ParseFailure::Unparseable) => (),
        other => panic!("expected Failed(Unparseable), got {other:?}"),
    }
    // Upstream is best-effort: colon-less lines drop to a body-only
    // message rather than failing — Parsed with an empty summary.
    match parse(
        b"not a message\r\nno colon anywhere\r\n\r\nbody",
        &Limits::default(),
    ) {
        ParseOutcome::Parsed(s) => assert_eq!(s.snippet(), Some("body")),
        other => panic!("expected Parsed, got {other:?}"),
    }
}

#[test]
fn malformed_is_partial() {
    // Declared boundary never occurs: recovered as text, Malformed
    // warning, Partial.
    let (_, warnings) = assert_partial(&fixture("malformed-structure.eml"));
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::Malformed { .. })),
        "{warnings:?}"
    );
    // Bad base64 in a part: upstream flags an encoding problem.
    let (_, warnings) = assert_partial(&fixture("malformed-encoding.eml"));
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::Malformed { .. })),
        "{warnings:?}"
    );
}

#[test]
fn unterminated_entity_is_dropped_like_upstream() {
    // A part whose header block runs to EOF is truncated damage, not
    // an entity: upstream drops it, so the walk counts one Malformed —
    // not a second for the phantom entity's empty body.
    let mut msg = b"Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nbody\r\n--b\r\n".to_vec();
    msg.extend_from_slice(b"Content-Type: text/plain");
    let (_, warnings) = assert_partial(&msg);
    assert_eq!(
        warnings
            .iter()
            .filter(|w| matches!(w, ParseWarning::Malformed { .. }))
            .count(),
        1,
        "{warnings:?}"
    );
}

#[test]
fn alternative_siblings_are_not_attachments() {
    // multipart/alternative's sibling text leaves are body variants
    // (upstream routes them to text_body/html_body): a Partial from
    // unrelated damage must not report attachments.
    let msg = b"Content-Type: multipart/alternative; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nplain body\r\n--b\r\nContent-Type: text/html\r\n\r\n<p>html</p>\r\n--b--\r\n".to_vec();
    // Drop the last byte: truncation makes it Partial but both text
    // leaves are still walked inside the alternative container.
    let limits = Limits::default().with_max_message_bytes(msg.len() - 1);
    let (s, _) = assert_partial_limits(&msg, &limits);
    assert!(!s.has_attachments());
}

// ---- snippet ----

#[test]
fn html_only_snippet_separates_blocks_and_keeps_inline_text_joined() {
    let msg = b"Content-Type: text/html; charset=utf-8\r\n\r\n<h2>This week</h2><p><span>Co</span><b>vers</b> caf&eacute; \xE6\x9D\xB1\xE4\xBA\xAC &copy 2026</p>";
    let s = assert_parsed(msg);
    assert_eq!(s.snippet(), Some("This week\n\nCovers café 東京 © 2026"));
}

#[test]
fn malformed_html_snippet_keeps_repaired_blocks_separate() {
    let msg = b"Content-Type: text/html; charset=utf-8\r\n\r\n<div>one<p>two";
    let s = assert_parsed(msg);
    assert_eq!(s.snippet(), Some("one\n\ntwo"));
}

#[test]
fn partial_html_snippet_separates_blocks_before_truncation() {
    let mut msg =
        b"Content-Type: text/html; charset=utf-8\r\n\r\n<h2>This week</h2><p>Covers".to_vec();
    let admitted_len = msg.len();
    msg.extend_from_slice(b" trailing bytes beyond the admission cutoff");
    let limits = Limits::default().with_max_message_bytes(admitted_len);
    let (s, warnings) = assert_partial_limits(&msg, &limits);
    assert!(
        warnings
            .iter()
            .any(|w| matches!(w, ParseWarning::MessageTooLarge { .. })),
        "{warnings:?}"
    );
    assert_eq!(s.snippet(), Some("This week\n\nCovers"));
}

#[test]
fn snippet_is_bounded_and_unicode_safe() {
    // 600 copies of a 6-byte pair ("é😀" = 2+4 UTF-8 bytes), ~3.6 KB —
    // well past the 512-byte budget and across char boundaries.
    let mut msg = b"Content-Type: text/plain; charset=utf-8\r\n\r\n".to_vec();
    for _ in 0..600 {
        msg.extend_from_slice("é😀".as_bytes());
    }
    let s = assert_parsed(&msg);
    let snippet = s.snippet().expect("snippet");
    assert!(snippet.len() <= SNIPPET_BYTES, "len {}", snippet.len());
    assert!(snippet.ends_with("..."));
}

// ---- panic containment ----

#[test]
fn panic_inside_boundary_is_contained() {
    // Requires panic = "unwind" (the default for test builds; the
    // workspace doesn't override it): under panic = "abort" the
    // tripwire aborts the harness rather than being contained.
    // The marker header trips `crate::tripwire` mid-walk, inside the
    // `catch_unwind` boundary — the actual containment path.
    let mut msg = TRIPWIRE_MARKER.to_vec();
    msg.extend_from_slice(b"\r\n");
    msg.extend_from_slice(&fixture("headers.eml"));
    match parse(&msg, &Limits::default()) {
        ParseOutcome::Failed(ParseFailure::Panic) => (),
        other => panic!("expected Failed(Panic), got {other:?}"),
    }
    // The parser still works afterwards (no poisoned state).
    assert_parsed(&fixture("headers.eml"));
}

// ---- upstream regressions ----

#[test]
fn corrupted_nested_rfc822_does_not_panic() {
    // mail-parser 0.11.9 trips `debug_assert!("Invalid part ID")` on
    // this fuzz-minimized input (truncated nested message/rfc822
    // headers); its release build recovers instead. sb-mime compiles
    // the dep to release semantics in every profile so contained
    // upstream panics stay fuzz findings rather than appearing only
    // in assert-enabled builds — see Cargo.toml `[profile.*.package]`.
    let outcome = parse(&fixture("fuzz-rfc822-partid.eml"), &Limits::default());
    assert!(
        !matches!(outcome, ParseOutcome::Failed(ParseFailure::Panic)),
        "upstream panic leaked into outcome: {outcome:?}"
    );
}

// ---- limits can't be raised ----

#[test]
fn ceilings_cannot_be_raised() {
    let limits = Limits::default()
        .with_max_depth(u32::MAX)
        .with_max_parts(u64::MAX)
        .with_max_message_bytes(usize::MAX)
        .with_max_decoded_part_bytes(u64::MAX)
        .with_max_header_bytes(usize::MAX)
        .with_max_header_fields(usize::MAX);
    assert_eq!(limits.max_depth(), crate::MAX_DEPTH);
    assert_eq!(limits.max_parts(), MAX_PARTS);
    assert_eq!(limits.max_message_bytes(), MAX_MESSAGE_BYTES);
    assert_eq!(limits.max_decoded_part_bytes(), MAX_DECODED_PART_BYTES);
    assert_eq!(limits.max_header_bytes(), MAX_HEADER_BYTES);
    assert_eq!(limits.max_header_fields(), MAX_HEADER_FIELDS);
}
