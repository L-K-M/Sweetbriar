//! `cargo xtask reader-fidelity`: what a message loses on its way to the
//! reader (spec/11 "Reader fidelity").
//!
//! For each `.eml` the words, numbers, links, tables and images of the
//! chosen HTML body are compared with those of each view the reader
//! offers: the sender's layout after sanitizing, and the reading document
//! where the model supports the message. The report is text, one
//! self-contained line per finding, so that a committed copy is a baseline
//! whose diff a reviewer can read.
//!
//! What the reader withholds on purpose (spec/10 "Rendering": active and
//! embedded elements with their content, and images that aren't part of the
//! message) is counted apart, never as lost.
//!
//! Unlike `reading-corpus`, the report quotes the messages. It is for
//! synthetic or public mail.

use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use html5ever::TokenizerResult;
use html5ever::buffer_queue::BufferQueue;
use html5ever::tendril::StrTendril;
use html5ever::tokenizer::states::RawKind;
use html5ever::tokenizer::{Tag, TagKind, Token, TokenSink, TokenSinkResult, Tokenizer};
use sb_mime::{
    Block, DocumentSupport, ImageReference, Inline, Limits, MailDocument, RenderKind,
    mail_document, render, render_input,
};
use url::Url;

/// Deeper elements join the one at this depth; the walks below recurse.
const MAX_DEPTH: usize = 256;

const VOID: &[&str] = &[
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source",
    "track", "wbr",
];
/// Elements no mail client shows the text of.
const HIDDEN: &[&str] = &["script", "style", "title", "template"];
/// Elements the sanitizer removes with their content (`DROP_CONTENT` in
/// `sb-mime`'s `render.rs`), besides the hidden ones and the empty ones.
const WITHHELD: &[&str] = &[
    "iframe",
    "frameset",
    "object",
    "form",
    "button",
    "select",
    "option",
    "optgroup",
    "textarea",
    "svg",
    "math",
    "noscript",
    "noembed",
    "noframes",
    "xmp",
    "plaintext",
    "audio",
    "video",
    "canvas",
];
/// Elements that don't end a word.
const INLINE: &[&str] = &[
    "a", "abbr", "b", "bdi", "bdo", "big", "cite", "code", "del", "dfn", "em", "font", "i", "img",
    "ins", "kbd", "label", "mark", "q", "s", "samp", "small", "span", "strike", "strong", "sub",
    "sup", "time", "tt", "u", "var", "wbr",
];

/// A link as the reader sees it. `to` is canonical, so that two spellings
/// of one address are equal.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Link {
    text: String,
    to: String,
}

/// Cell texts by row, without those of nested tables.
type Table = Vec<Vec<String>>;

/// What one body or view says.
#[derive(Debug, Clone, Default)]
pub struct Facts {
    words: Vec<String>,
    links: Vec<Link>,
    tables: Vec<Table>,
    /// The alternative text of each image that came with the message.
    images: Vec<String>,
    /// What the reader never shows, and how much of it there is.
    withheld: BTreeMap<String, usize>,
}

impl Facts {
    /// The facts of HTML, as a client that runs no scripts shows it.
    pub fn of_html(html: &str) -> Self {
        let mut facts = Self::default();
        let mut run = String::new();
        facts.read_html(&parse(html), &mut run);
        facts.end_run(&mut run);
        facts
    }

    fn of_document(document: &MailDocument) -> Self {
        let mut facts = Self::default();
        facts.read_blocks(document.blocks());
        facts
    }

    /// `run` is the text since the last break: a word may span elements.
    fn read_html(&mut self, nodes: &[Node], run: &mut String) {
        for node in nodes {
            let (tag, attrs, children) = match node {
                Node::Text(text) => {
                    run.push_str(text);
                    continue;
                }
                Node::Element {
                    tag,
                    attrs,
                    children,
                } => (tag.as_str(), attrs, children),
            };
            if is_hidden(tag, attrs) {
                continue;
            }
            if WITHHELD.contains(&tag) {
                *self.withheld.entry(format!("<{tag}>")).or_default() += 1;
                continue;
            }

            match tag {
                "a" => {
                    if let Some(to) = attr(attrs, "href").and_then(destination) {
                        let text = text_of(children, Nested::Included);
                        self.links.push(Link { text, to });
                    }
                }
                "img" => self.read_image(attrs),
                "table" => {
                    let rows = rows_of(children);
                    // One row or column is layout; its words are read anyway.
                    if rows.len() > 1 && rows.iter().any(|row| row.len() > 1) {
                        self.tables.push(rows);
                    }
                }
                _ => {}
            }

            let breaks = !INLINE.contains(&tag);
            if breaks {
                self.end_run(run);
            }
            self.read_html(children, run);
            if breaks {
                self.end_run(run);
            }
        }
    }

    fn read_image(&mut self, attrs: &[(String, String)]) {
        let source = attr(attrs, "src").unwrap_or_default();
        // The sanitizer gives a message's own images its internal scheme.
        let own = ["cid:", "sweetbriar-cid:"]
            .iter()
            .any(|scheme| source.to_ascii_lowercase().starts_with(scheme));
        if own {
            let alt = attr(attrs, "alt").unwrap_or_default();
            self.images.push(alt.to_owned());
        } else if !source.is_empty() {
            *self
                .withheld
                .entry("remote or linked image".to_owned())
                .or_default() += 1;
        }
    }

    fn read_blocks(&mut self, blocks: &[Block]) {
        for block in blocks {
            match block {
                Block::Paragraph(paragraph) => self.read_line(paragraph.inlines()),
                Block::Heading(heading) => self.read_line(heading.inlines()),
                Block::Quote(quote) => self.read_blocks(quote.blocks()),
                Block::List(list) => {
                    for item in list.items() {
                        self.read_blocks(item.blocks());
                    }
                }
                Block::Preformatted(text) => self.end_run(&mut text.text().to_owned()),
            }
        }
    }

    fn read_line(&mut self, inlines: &[Inline]) {
        let mut run = String::new();
        self.read_inlines(inlines, &mut run);
        self.end_run(&mut run);
    }

    fn read_inlines(&mut self, inlines: &[Inline], run: &mut String) {
        for inline in inlines {
            match inline {
                Inline::Text(text) => run.push_str(text.text()),
                Inline::Emphasis(emphasis) => self.read_inlines(emphasis.inlines(), run),
                Inline::Link(link) => {
                    let start = run.len();
                    self.read_inlines(link.inlines(), run);
                    if let Some(to) = destination(link.destination()) {
                        let text = collapsed(&run[start..]);
                        self.links.push(Link { text, to });
                    }
                }
                Inline::Image(image) => {
                    if !matches!(image.reference(), ImageReference::Remote { .. }) {
                        self.images.push(image.alt().to_owned());
                    }
                }
                Inline::LineBreak(_) => run.push('\n'),
            }
        }
    }

    fn end_run(&mut self, run: &mut String) {
        self.words.extend(run.split_whitespace().map(str::to_owned));
        run.clear();
    }
}

/// Whether a cell's or link's text includes that of tables inside it.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Nested {
    Included,
    LeftOut,
}

fn text_of(nodes: &[Node], nested: Nested) -> String {
    fn read(nodes: &[Node], nested: Nested, out: &mut String) {
        for node in nodes {
            match node {
                Node::Text(text) => out.push_str(text),
                Node::Element {
                    tag,
                    attrs,
                    children,
                } => {
                    let tag = tag.as_str();
                    let skipped = is_hidden(tag, attrs)
                        || WITHHELD.contains(&tag)
                        || (tag == "table" && nested == Nested::LeftOut);
                    if skipped {
                        continue;
                    }
                    let breaks = !INLINE.contains(&tag);
                    if breaks {
                        out.push(' ');
                    }
                    read(children, nested, out);
                    if breaks {
                        out.push(' ');
                    }
                }
            }
        }
    }

    let mut out = String::new();
    read(nodes, nested, &mut out);
    collapsed(&out)
}

fn collapsed(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The rows of a table's children, those of nested tables left out.
fn rows_of(nodes: &[Node]) -> Table {
    let mut rows = Vec::new();
    for node in nodes {
        let Node::Element { tag, children, .. } = node else {
            continue;
        };
        match tag.as_str() {
            "tr" => rows.push(
                children
                    .iter()
                    .filter_map(|cell| match cell {
                        Node::Element { tag, children, .. } if tag == "td" || tag == "th" => {
                            Some(text_of(children, Nested::LeftOut))
                        }
                        _ => None,
                    })
                    .collect(),
            ),
            "thead" | "tbody" | "tfoot" => rows.extend(rows_of(children)),
            _ => {}
        }
    }
    rows
}

fn attr<'a>(attrs: &'a [(String, String)], name: &str) -> Option<&'a str> {
    attrs
        .iter()
        .find(|(key, _)| key == name)
        .map(|(_, value)| value.as_str())
}

fn is_hidden(tag: &str, attrs: &[(String, String)]) -> bool {
    let displays_none = |style: &str| {
        style.split(';').any(|declaration| {
            declaration.split_once(':').is_some_and(|(name, value)| {
                let value = value.trim().to_ascii_lowercase();
                name.trim().eq_ignore_ascii_case("display") && value.starts_with("none")
            })
        })
    };
    HIDDEN.contains(&tag)
        || attr(attrs, "hidden").is_some()
        || attr(attrs, "style").is_some_and(displays_none)
}

/// A link's canonical address, for the schemes the reader opens.
fn destination(href: &str) -> Option<String> {
    let url = Url::parse(href.trim()).ok()?;
    matches!(url.scheme(), "http" | "https" | "mailto").then(|| url.to_string())
}

// ---------------------------------------------------------------------
// Comparing

/// What `view` lost, added or changed of `source`, one line each.
pub fn differences(source: &Facts, view: &Facts) -> Vec<String> {
    let mut lines = Vec::new();

    let (lost, added) = unmatched(&source.words, &view.words);
    for (what, words) in [("lost", lost), ("added", added)] {
        let mut counts: BTreeMap<&str, usize> = BTreeMap::new();
        for word in words {
            *counts.entry(word).or_default() += 1;
        }
        for (word, count) in counts {
            let kind = if word.contains(|c: char| c.is_ascii_digit()) {
                "number"
            } else {
                "word"
            };
            let times = if count > 1 {
                format!(" ({count} times)")
            } else {
                String::new()
            };
            lines.push(format!("{what} {kind} \"{word}\"{times}"));
        }
    }

    let (lost, mut added) = unmatched(&source.links, &view.links);
    for link in lost {
        match added.iter().position(|new| new.text == link.text) {
            Some(at) => {
                let new = added.remove(at);
                lines.push(format!(
                    "changed link \"{}\" from <{}> to <{}>",
                    link.text, link.to, new.to
                ));
            }
            None => lines.push(format!("lost link \"{}\" <{}>", link.text, link.to)),
        }
    }
    for link in added {
        lines.push(format!("added link \"{}\" <{}>", link.text, link.to));
    }

    let (lost, added) = unmatched(&source.tables, &view.tables);
    for table in &lost {
        lines.push(format!("lost table {}", shown(table)));
    }
    for table in &added {
        lines.push(format!("added table {}", shown(table)));
    }

    let (lost, added) = unmatched(&source.images, &view.images);
    for alt in lost {
        lines.push(format!("lost image \"{alt}\""));
    }
    for alt in added {
        lines.push(format!("added image \"{alt}\""));
    }
    lines
}

/// The items of each side without an equal one on the other.
fn unmatched<'a, T: PartialEq>(source: &'a [T], view: &'a [T]) -> (Vec<&'a T>, Vec<&'a T>) {
    let mut added: Vec<&T> = view.iter().collect();
    let mut lost = Vec::new();
    for item in source {
        match added.iter().position(|other| *other == item) {
            Some(at) => {
                added.remove(at);
            }
            None => lost.push(item),
        }
    }
    (lost, added)
}

/// A table on one line: cells between bars, rows between slashes.
fn shown(table: &Table) -> String {
    let rows: Vec<String> = table.iter().map(|row| row.join(" | ")).collect();
    format!("[{}]", rows.join(" / "))
}

// ---------------------------------------------------------------------
// Reporting

/// The report over every `.eml` under `directory`, in path order.
pub fn report(directory: &Path) -> Result<String, String> {
    let mut paths = Vec::new();
    collect(directory, &mut paths)?;
    paths.sort();

    let mut out = String::new();
    for path in &paths {
        let bytes =
            fs::read(path).map_err(|error| format!("cannot read {}: {error}", path.display()))?;
        let name = path.strip_prefix(directory).unwrap_or(path).display();
        for line in message_lines(&bytes) {
            writeln!(out, "{name}: {line}").expect("a string takes every write");
        }
    }
    Ok(out)
}

/// One message's findings, or why there are none.
pub fn message_lines(bytes: &[u8]) -> Vec<String> {
    let limits = Limits::default();
    let Ok(input) = render_input(bytes, &limits) else {
        return vec!["cannot be parsed".to_owned()];
    };
    let Some(html) = input.html() else {
        return vec!["has no HTML body".to_owned()];
    };
    let source = Facts::of_html(html.text());
    let mut lines: Vec<String> = source
        .withheld
        .iter()
        .map(|(what, count)| format!("withheld {count} {what}"))
        .collect();

    let layout = render(&input, "fidelity", RenderKind::Html);
    let layout = differences(&source, &Facts::of_html(layout.content()));
    lines.extend(view_lines("sender layout", layout));

    match mail_document(bytes, &limits) {
        Ok(DocumentSupport::Supported(document)) => {
            let reading = differences(&source, &Facts::of_document(&document));
            lines.extend(view_lines("reading document", reading));
        }
        _ => lines.push("reading document: not offered".to_owned()),
    }
    lines
}

fn view_lines(view: &str, differences: Vec<String>) -> Vec<String> {
    if differences.is_empty() {
        return vec![format!("{view}: complete")];
    }
    differences
        .into_iter()
        .map(|line| format!("{view}: {line}"))
        .collect()
}

/// How `report` differs from `baseline`: `-` lines it no longer has and
/// `+` lines that are new. Better is a change too: the baseline is then
/// written again.
pub fn changes(baseline: &str, report: &str) -> Vec<String> {
    let old: Vec<&str> = baseline.lines().collect();
    let new: Vec<&str> = report.lines().collect();
    let (gone, added) = unmatched(&old, &new);
    gone.iter()
        .map(|line| format!("- {line}"))
        .chain(added.iter().map(|line| format!("+ {line}")))
        .collect()
}

fn collect(directory: &Path, paths: &mut Vec<PathBuf>) -> Result<(), String> {
    let cannot_read =
        |error: std::io::Error| format!("cannot read {}: {error}", directory.display());
    for entry in fs::read_dir(directory).map_err(cannot_read)? {
        let entry = entry.map_err(cannot_read)?;
        // Not followed: a symlink could leave the corpus or cycle.
        let kind = entry.file_type().map_err(cannot_read)?;
        let path = entry.path();
        if kind.is_dir() {
            collect(&path, paths)?;
        } else if kind.is_file() && path.extension().is_some_and(|ext| ext == "eml") {
            paths.push(path);
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------
// HTML

#[derive(Debug, Clone)]
enum Node {
    Element {
        tag: String,
        attrs: Vec<(String, String)>,
        children: Vec<Node>,
    },
    Text(String),
}

/// An open element.
struct Open {
    tag: String,
    attrs: Vec<(String, String)>,
    children: Vec<Node>,
}

/// A tree over html5ever's tokens. The end tags HTML lets a sender leave
/// out are implied for table parts and list items, whose nesting the facts
/// depend on.
struct Tree {
    /// The first entry holds the roots and never closes.
    open: RefCell<Vec<Open>>,
    too_deep: Cell<usize>,
}

impl Tree {
    fn append(&self, node: Node) {
        let mut open = self.open.borrow_mut();
        let children = &mut open.last_mut().expect("the roots stay").children;
        // The tokenizer splits text at character references.
        if let (Node::Text(more), Some(Node::Text(text))) = (&node, children.last_mut()) {
            text.push_str(more);
            return;
        }
        children.push(node);
    }

    /// Close the innermost element that `matches`, and those inside it,
    /// without leaving the element `within`.
    fn close(&self, matches: &[&str], within: &[&str]) {
        let found = {
            let open = self.open.borrow();
            open.iter()
                .enumerate()
                .skip(1)
                .rev()
                .take_while(|(_, element)| {
                    matches.contains(&element.tag.as_str())
                        || !within.contains(&element.tag.as_str())
                })
                .find(|(_, element)| matches.contains(&element.tag.as_str()))
                .map(|(at, _)| at)
        };
        if let Some(at) = found {
            self.close_from(at);
        }
    }

    fn close_from(&self, at: usize) {
        while self.open.borrow().len() > at.max(1) {
            let element = self.open.borrow_mut().pop().expect("checked above");
            self.append(Node::Element {
                tag: element.tag,
                attrs: element.attrs,
                children: element.children,
            });
        }
    }

    fn start(&self, tag: &Tag) -> TokenSinkResult<()> {
        let name = tag.name.to_string();
        let attrs = tag
            .attrs
            .iter()
            .map(|attr| (attr.name.local.to_string(), attr.value.to_string()))
            .collect();
        match name.as_str() {
            "td" | "th" => self.close(&["td", "th"], &["table"]),
            "tr" => self.close(&["tr"], &["table"]),
            "thead" | "tbody" | "tfoot" => self.close(&["thead", "tbody", "tfoot"], &["table"]),
            "li" => self.close(&["li"], &["ul", "ol", "table"]),
            _ => {}
        }
        if VOID.contains(&name.as_str()) {
            self.append(Node::Element {
                tag: name,
                attrs,
                children: Vec::new(),
            });
            return TokenSinkResult::Continue;
        }
        let content = match name.as_str() {
            "script" => TokenSinkResult::RawData(RawKind::ScriptData),
            "style" | "xmp" | "iframe" | "noembed" | "noframes" => {
                TokenSinkResult::RawData(RawKind::Rawtext)
            }
            "title" | "textarea" => TokenSinkResult::RawData(RawKind::Rcdata),
            "plaintext" => TokenSinkResult::Plaintext,
            _ => TokenSinkResult::Continue,
        };
        if self.open.borrow().len() < MAX_DEPTH {
            self.open.borrow_mut().push(Open {
                tag: name,
                attrs,
                children: Vec::new(),
            });
        } else {
            self.too_deep.set(self.too_deep.get() + 1);
        }
        content
    }

    fn end(&self, name: &str) {
        if VOID.contains(&name) {
            return;
        }
        if self.too_deep.get() > 0 {
            self.too_deep.set(self.too_deep.get() - 1);
            return;
        }
        match name {
            "table" => self.close(&["table"], &[]),
            // A stray end tag in a cell doesn't end the table around it.
            _ => self.close(&[name], &["table"]),
        }
    }
}

impl TokenSink for Tree {
    type Handle = ();

    fn process_token(&self, token: Token, _line: u64) -> TokenSinkResult<()> {
        match token {
            Token::TagToken(tag) if tag.kind == TagKind::StartTag => return self.start(&tag),
            Token::TagToken(tag) => self.end(&tag.name),
            Token::CharacterTokens(text) => self.append(Node::Text(text.to_string())),
            _ => {}
        }
        TokenSinkResult::Continue
    }
}

fn parse(html: &str) -> Vec<Node> {
    let roots = Open {
        tag: String::new(),
        attrs: Vec::new(),
        children: Vec::new(),
    };
    let tokenizer = Tokenizer::new(
        Tree {
            open: RefCell::new(vec![roots]),
            too_deep: Cell::new(0),
        },
        Default::default(),
    );
    let input = BufferQueue::default();
    input.push_back(StrTendril::from_slice(html));
    while !matches!(tokenizer.feed(&input), TokenizerResult::Done) {}
    tokenizer.end();
    let tree = tokenizer.sink;
    tree.close_from(1);
    let mut open = tree.open.into_inner();
    open.pop().expect("the roots stay").children
}
