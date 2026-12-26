//! `cargo xtask reader-fidelity`: what counts as a fact, how two bodies
//! are compared, and the committed baseline over `fixtures/fidelity`.

use std::fs;
use std::path::Path;

use xtask::reader_fidelity::{Facts, changes, differences, message_lines, report};

fn compare(source: &str, view: &str) -> Vec<String> {
    differences(&Facts::of_html(source), &Facts::of_html(view))
}

#[test]
fn a_changed_price_is_a_lost_and_an_added_number() {
    assert_eq!(
        compare(
            "<p>Total: 49.99 EUR, order SB-1042</p>",
            "<p>Total: 39.99 EUR, order SB-1042</p>",
        ),
        [r#"lost number "49.99""#, r#"added number "39.99""#]
    );
}

#[test]
fn a_word_may_span_elements_and_character_references() {
    assert_eq!(
        compare(
            "<p>caf&eacute; <b>un</b>changed&nbsp;12&euro;</p><p>next</p>",
            "<div>café unchanged 12€<br>next</div>",
        ),
        [""; 0]
    );
}

#[test]
fn a_moved_table_cell_is_found_though_every_word_is_there() {
    let source = "<table><tr><td>Book</td><td>12.00</td></tr>\
                  <tr><td>Pen</td><td>3.50</td></tr></table>";
    let moved = "<table><tr><td>Book</td><td>3.50</td></tr>\
                 <tr><td>Pen</td><td>12.00</td></tr></table>";
    assert_eq!(
        compare(source, moved),
        [
            "lost table [Book | 12.00 / Pen | 3.50]",
            "added table [Book | 3.50 / Pen | 12.00]",
        ]
    );
}

#[test]
fn a_lost_table_leaves_the_others_matched() {
    let prices =
        "<table><tr><td>Pen</td><td>3.50</td></tr><tr><td>Ink</td><td>2.00</td></tr></table>";
    let dates =
        "<table><tr><td>Sent</td><td>Monday</td></tr><tr><td>Due</td><td>Friday</td></tr></table>";
    let flat = "<p>Pen</p><p>3.50</p><p>Ink</p><p>2.00</p>";
    assert_eq!(
        compare(&format!("{prices}{dates}"), &format!("{flat}{dates}")),
        ["lost table [Pen | 3.50 / Ink | 2.00]"]
    );
}

#[test]
fn table_end_tags_may_be_left_out_and_nested_tables_count_once() {
    let written = "<table><tr><td>a<td>b<tr><td>c<td>\
                   <table><tr><td>1<td>2<tr><td>3<td>4</table></table>";
    let complete = "<table><tbody><tr><td>a</td><td>b</td></tr><tr><td>c</td><td>\
                    <table><tr><td>1</td><td>2</td></tr><tr><td>3</td><td>5</td></tr></table>\
                    </td></tr></tbody></table>";
    assert_eq!(
        compare(written, complete),
        [
            r#"lost number "4""#,
            r#"added number "5""#,
            "lost table [1 | 2 / 3 | 4]",
            "added table [1 | 2 / 3 | 5]",
        ]
    );
}

#[test]
fn links_are_compared_by_address_and_label() {
    let changed = compare(
        r#"<a href="https://example.org/old">Open</a> <a href="https://example.org/a">View</a>
           <a href="https://example.org/b">View</a>"#,
        r#"<a href="https://example.org/new">Open</a> <a href="https://example.org/a">View</a> View"#,
    );
    assert_eq!(
        changed,
        [
            r#"changed link "Open" from <https://example.org/old> to <https://example.org/new>"#,
            r#"lost link "View" <https://example.org/b>"#,
        ]
    );
    // One address in two spellings.
    assert_eq!(
        compare(
            r#"<a href="HTTPS://Example.ORG">x</a>"#,
            r#"<a href="https://example.org/">x</a>"#
        ),
        [""; 0]
    );
}

#[test]
fn what_no_client_shows_is_no_fact() {
    assert_eq!(
        compare(
            r#"<head><title>Mail 1</title><style>p{color:red}</style><body>
               <div style="color:red; DISPLAY : none!important">preheader 42</div><div hidden>77</div>
               <!--[if mso]><a href="https://example.org/">Reset 99</a><![endif]--><p>hello</p>"#,
            "<p>hello</p>",
        ),
        [""; 0]
    );
}

#[test]
fn what_the_reader_withholds_is_counted_apart() {
    let message = b"Content-Type: text/html; charset=utf-8\r\n\r\n\
        <p>Rate us</p><form><button>Send 5 stars</button></form>\
        <img src=\"https://example.org/open.gif\" width=1 height=1>";
    let lines = message_lines(message);
    assert_eq!(
        lines[..3],
        [
            "withheld 1 <form>",
            "withheld 1 remote or linked image",
            "sender layout: complete",
        ],
        "{lines:?}"
    );
}

#[test]
fn a_baseline_differs_both_ways() {
    assert_eq!(changes("a\nb\n", "a\nb\n"), [""; 0]);
    assert_eq!(changes("a\nb\n", "a\na\n"), ["- b", "+ a"]);
}

#[test]
fn the_fixtures_read_as_the_committed_baseline_says() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("the workspace holds xtask");
    let corpus = root.join("fixtures/fidelity");
    let baseline = fs::read_to_string(corpus.join("baseline.txt")).expect("a committed baseline");
    let changes = changes(&baseline, &report(&corpus).expect("the corpus reads"));
    assert!(
        changes.is_empty(),
        "the reader shows these messages differently. If that is meant, run\n\
         cargo xtask reader-fidelity fixtures/fidelity --out fixtures/fidelity/baseline.txt\n{}",
        changes.join("\n")
    );
}
