use super::*;
use crate::{Limits, ParseOutcome, parse, search_inputs};

fn summary(message: &[u8]) -> crate::MessageSummary {
    match parse(message, &Limits::default()) {
        ParseOutcome::Parsed(summary) | ParseOutcome::Partial { summary, .. } => summary,
        other => panic!("{other:?}"),
    }
}

fn subject(field: &str) -> String {
    let message = format!("From: a@example.org\r\nSubject: {field}\r\n\r\nx\r\n");
    summary(message.as_bytes()).subject().unwrap().to_owned()
}

/// "Ειδοποίηση Απουσιών" with its ώ split between two words.
const SPLIT: &str = "=?UTF-8?B?zpXOuc60zr/PgM6/zq/Ot8+DzrcgzpHPgM6/z4XPg865zw==?=\r\n \
                     =?utf-8?B?js69?=";
const WHOLE: &str = "Ειδοποίηση Απουσιών";

#[test]
fn a_letter_split_across_encoded_words_is_read_whole() {
    assert_eq!(subject(SPLIT), WHOLE);
    // Q encoding, a language tag, and text on both sides.
    assert_eq!(
        subject("Re: =?utf-8*el?Q?a=CF?= =?utf-8?Q?=8E_b?= end"),
        "Re: aώ b end"
    );
    // A multi-byte charset other than UTF-8: 日 split in Shift_JIS.
    assert_eq!(subject("=?Shift_JIS?Q?=93?= =?Shift_JIS?Q?=FA?="), "日");
}

#[test]
fn a_split_letter_in_a_name_keeps_the_address_and_its_neighbours() {
    let message = format!(
        "From: {SPLIT} <school@example.org>\r\n\
         To: =?utf-8?B?0JA=?= <a@example.org>, \"Doe, J\" <j@example.org>\r\n\
         Subject: plain\r\n\r\nx\r\n"
    );
    let summary = summary(message.as_bytes());
    let from = summary.from().unwrap();
    assert_eq!(from.name(), Some(WHOLE));
    assert_eq!(from.address(), Some("school@example.org"));
    let to: Vec<_> = summary
        .to()
        .iter()
        .map(|m| (m.name(), m.address()))
        .collect();
    assert_eq!(
        to,
        [
            (Some("А"), Some("a@example.org")),
            (Some("Doe, J"), Some("j@example.org"))
        ]
    );
}

/// A comma or bracket inside a rebuilt word is text, not syntax.
#[test]
fn a_rebuilt_name_cannot_add_an_address() {
    let message = b"From: =?utf-8?Q?x=CF?= =?utf-8?Q?=8E=3Cevil=40example=2Ecom=3E=2C?= \
                    <real@example.org>\r\nSubject: s\r\n\r\nx\r\n";
    let summary = summary(message);
    let from = summary.from().unwrap();
    assert_eq!(from.address(), Some("real@example.org"));
    assert_eq!(from.name(), Some("xώ<evil@example.com>,"));
}

#[test]
fn raw_bytes_are_read_in_the_declared_charset() {
    let greek = b"From: a@example.org\r\nContent-Type: text/plain; charset=iso-8859-7\r\n\
                  Subject: \xc5\xe9\xe4\xef\xf0\xef\xdf\xe7\xf3\xe7\r\n\r\nx\r\n";
    assert_eq!(summary(greek).subject(), Some("Ειδοποίηση"));
    // The first part that declares one decides for a multipart message.
    let multipart = b"From: a@example.org\r\n\
        Content-Type: multipart/mixed; boundary=b\r\nSubject: \xc5\xe9\r\n\r\n\
        --b\r\nContent-Type: text/plain; charset=iso-8859-7\r\n\r\nx\r\n--b--\r\n";
    assert_eq!(summary(multipart).subject(), Some("Ει"));
}

#[test]
fn raw_bytes_without_a_usable_charset_are_windows_1252() {
    for declared in [
        "",
        "Content-Type: text/plain; charset=utf-8\r\n",
        "Content-Type: text/plain; charset=utf-16\r\n",
        "Content-Type: text/plain; charset=nonsense\r\n",
    ] {
        let mut message = format!("From: a@example.org\r\n{declared}Subject: ").into_bytes();
        message.extend_from_slice(b"Gr\xfc\xdfe\r\n\r\nx\r\n");
        assert_eq!(summary(&message).subject(), Some("Grüße"), "{declared:?}");
    }
}

/// Raw UTF-8 and well-formed words never enter the repair.
#[test]
fn sound_fields_are_left_to_the_parser() {
    assert_eq!(subject("Grüße"), "Grüße");
    assert_eq!(subject("=?utf-8?Q?Gr=C3=BC?= =?utf-8?Q?=C3=9Fe?="), "Grüße");
    assert_eq!(
        whole_words("a =?utf-8?Q?Gr=C3=BC?= b"),
        "a =?utf-8?Q?Gr=C3=BC?= b"
    );
}

/// Bytes no reading can decode stay replaced, and malformed words stay
/// as written: nothing is dropped and nothing panics.
#[test]
fn undecodable_input_stays_visible() {
    assert!(subject("=?utf-8?Q?a=FF?= =?utf-8?Q?=FFb?=").contains(LOST));
    for broken in [
        "=?",
        "=?utf-8?",
        "=?utf-8?X?a?=",
        "=?utf-8?Q?=Z?=",
        "=??Q?a?=",
    ] {
        assert_eq!(whole_words(broken), broken);
    }
}

#[test]
fn search_reads_the_same_text() {
    let message = format!("From: {SPLIT} <a@example.org>\r\nSubject: {SPLIT}\r\n\r\nx\r\n");
    let inputs = search_inputs(message.as_bytes(), &Limits::default()).unwrap();
    assert_eq!(inputs.subject(), WHOLE);
    assert!(
        inputs.from_text().starts_with(WHOLE),
        "{:?}",
        inputs.from_text()
    );
}

#[test]
fn base64_pads_each_length() {
    assert_eq!(
        ["", "f", "fo", "foo"].map(|s| base64(s.as_bytes())),
        ["", "Zg==", "Zm8=", "Zm9v"]
    );
}
