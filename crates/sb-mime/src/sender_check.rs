//! What the receiving server found when it checked a message's sender
//! (spec/10 "Trust display"): the DMARC result in the
//! `Authentication-Results` fields it added (RFC 8601).
//!
//! Anyone can write such a field into a message, so only the ones at the
//! top count, and only while the caller trusts the server they name: a
//! server adds its own above everything that arrived.

use crate::limits::MAX_HEADER_BYTES;

const FIELD: &str = "authentication-results";
/// Fields read before giving up; servers write one, or one per method.
const MAX_FIELDS: usize = 8;
/// Characters read of one field, far more than any server writes.
const MAX_FIELD_CHARS: usize = 16 * 1024;

/// Whether the receiving server says the message fails the policy its
/// sender's domain publishes. `trusted` judges the server a field names.
/// A domain that asks for nothing (`p=none`) isn't a failure: ordinary
/// mailing lists break that check all the time.
pub fn sender_failed_dmarc(message: &[u8], trusted: impl Fn(&str) -> bool) -> bool {
    let head = &message[..message.len().min(MAX_HEADER_BYTES)];
    let head = String::from_utf8_lossy(head);
    let mut fields = 0;
    for (name, value) in Fields(&head) {
        if !name.trim_end().eq_ignore_ascii_case(FIELD) {
            continue;
        }
        fields += 1;
        let mut results = split(&value).into_iter();
        // The server's name may be followed by a version.
        let server = results.next().unwrap_or_default().text;
        let server = server.split_whitespace().next().unwrap_or_default();
        if fields > MAX_FIELDS || !trusted(server) {
            return false;
        }
        for result in results {
            let mut words = result.text.split_whitespace();
            let method = words.next().unwrap_or_default();
            let Some((method, outcome)) = method.split_once('=') else {
                continue;
            };
            if method.eq_ignore_ascii_case("dmarc") {
                return outcome.eq_ignore_ascii_case("fail") && !result.asks_nothing();
            }
        }
    }
    false
}

/// The header fields of `0`, unfolded, up to the first empty line.
struct Fields<'a>(&'a str);

impl<'a> Iterator for Fields<'a> {
    type Item = (&'a str, String);

    fn next(&mut self) -> Option<Self::Item> {
        let mut lines = self.0.split_inclusive('\n');
        let first = lines.next()?;
        if first.trim_end_matches(['\r', '\n']).is_empty() {
            return None;
        }
        let mut length = first.len();
        for line in lines {
            if !line.starts_with([' ', '\t']) {
                break;
            }
            length += line.len();
        }
        let (field, rest) = self.0.split_at(length);
        self.0 = rest;
        let (name, value) = field.split_once(':').unwrap_or((field, ""));
        Some((name, value.replace(['\r', '\n'], " ")))
    }
}

/// One `;`-separated part of a field: its text, and its comments apart.
#[derive(Default)]
struct Part {
    text: String,
    comments: String,
}

impl Part {
    /// Servers report the policy in a comment, `(p=REJECT sp=NONE)`, or as
    /// the property `policy.p=none`.
    fn asks_nothing(&self) -> bool {
        let words = self.text.to_ascii_lowercase() + " " + &self.comments.to_ascii_lowercase();
        words
            .split(|c: char| c.is_whitespace() || c == ',' || c == ';')
            .any(|word| matches!(word, "p=none" | "policy.p=none"))
    }
}

/// Split a field's value at its semicolons, outside comments and quoted
/// strings. An unterminated one runs to the end.
fn split(value: &str) -> Vec<Part> {
    let mut parts = vec![Part::default()];
    let (mut depth, mut quoted, mut escaped) = (0_u32, false, false);
    for c in value.chars().take(MAX_FIELD_CHARS) {
        let part = parts.last_mut().expect("there is always a part");
        if escaped {
            escaped = false;
        } else if c == '\\' && (quoted || depth > 0) {
            escaped = true;
            continue;
        } else if c == '"' && depth == 0 {
            quoted = !quoted;
            continue;
        } else if c == '(' && !quoted {
            depth += 1;
            part.comments.push(' ');
            continue;
        } else if c == ')' && depth > 0 {
            depth -= 1;
            part.text.push(' ');
            continue;
        } else if c == ';' && !quoted && depth == 0 {
            parts.push(Part::default());
            continue;
        }
        if depth > 0 {
            part.comments.push(c);
        } else {
            part.text.push(c);
        }
    }
    parts
}

#[cfg(test)]
mod tests {
    use super::*;

    fn failed(header: &str) -> bool {
        let message =
            format!("Received: by mx.example.net\r\n{header}From: a@bank.test\r\n\r\nHi\r\n");
        sender_failed_dmarc(message.as_bytes(), |server| server == "mx.example.net")
    }

    #[test]
    fn the_receiving_server_s_dmarc_failure_counts() {
        for header in [
            "Authentication-Results: mx.example.net; dmarc=fail header.from=bank.test\r\n",
            // As Gmail writes it, folded and commented.
            "Authentication-Results: mx.example.net;\r\n       dkim=pass header.i=@other.test;\r\n \
             spf=pass (mx.example.net: domain of x@other.test; designates 1.2.3.4) smtp.mailfrom=x;\r\n \
             dmarc=fail (p=REJECT sp=REJECT dis=NONE) header.from=bank.test\r\n",
            "authentication-results: mx.example.net 1; DMARC=Fail\r\n",
            // One field for each method.
            "Authentication-Results: mx.example.net; spf=pass\r\n\
             Authentication-Results: mx.example.net; dmarc=fail\r\n",
        ] {
            assert!(failed(header), "{header}");
        }
    }

    #[test]
    fn everything_else_says_nothing() {
        for header in [
            "",
            "Authentication-Results: mx.example.net; none\r\n",
            "Authentication-Results: mx.example.net; dmarc=pass (p=REJECT) header.from=bank.test\r\n",
            "Authentication-Results: mx.example.net; dmarc=temperror\r\n",
            "Authentication-Results: mx.example.net; spf=fail; dkim=fail\r\n",
            // The domain asks receivers to do nothing about it.
            "Authentication-Results: mx.example.net; dmarc=fail (p=NONE sp=NONE dis=NONE)\r\n",
            "Authentication-Results: mx.example.net; dmarc=fail policy.p=none\r\n",
            // Words inside a comment or a quoted string are no result.
            "Authentication-Results: mx.example.net; spf=pass (x; dmarc=fail)\r\n",
            "Authentication-Results: mx.example.net; spf=pass reason=\"x; dmarc=fail\"\r\n",
        ] {
            assert!(!failed(header), "{header}");
        }
    }

    #[test]
    fn a_field_under_another_server_s_is_the_sender_s_own() {
        assert!(!failed(
            "Authentication-Results: relay.test; dmarc=fail\r\n"
        ));
        assert!(!failed(
            "Authentication-Results: relay.test; spf=pass\r\n\
             Authentication-Results: mx.example.net; dmarc=fail\r\n"
        ));
        // Nor does one in the body count.
        let body =
            b"From: a@bank.test\r\n\r\nAuthentication-Results: mx.example.net; dmarc=fail\r\n";
        assert!(!sender_failed_dmarc(body, |_| true));
    }

    #[test]
    fn hostile_fields_end() {
        let open = format!(
            "Authentication-Results: mx.example.net; {}",
            "(\\".repeat(50_000)
        );
        assert!(!failed(&(open + "\r\n")));
        assert!(!sender_failed_dmarc(b"", |_| true));
        assert!(!sender_failed_dmarc(b"no colon", |_| true));
    }
}
