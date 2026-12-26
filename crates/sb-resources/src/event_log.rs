//! The event log (spec/10 "Privacy"): what the core did and what went
//! wrong, in two small files under the cache root that never leave this
//! Mac by themselves. The diagnostics package shows its last lines.
//!
//! It can't hold mail: a caller passes words written in the source code
//! and numbers, never a string made at run time. An account appears by
//! the UUID this Mac gave it, a source location by its last path parts.
//!
//! ```text
//!   record(event, details) ─► core-events.jsonl ─(512 KiB)─► core-events.1.jsonl
//!   tail(n) ◄── both files, oldest first
//! ```

use std::fs::{File, OpenOptions};
use std::io::{self, Read as _, Seek as _, Write as _};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};

use serde_json::{Map, Value};

use crate::{Clock, Timestamp};

const DIRECTORY: &str = "diagnostics";
const CURRENT: &str = "core-events.jsonl";
const PREVIOUS: &str = "core-events.1.jsonl";
/// Where `CURRENT` becomes `PREVIOUS`: together at most a megabyte.
const MAX_FILE_BYTES: u64 = 512 * 1024;
/// The last event of a session that ended in order.
const CLOSED: &str = "closed";

/// One value of a recorded event.
#[derive(Debug, Clone, Copy)]
pub enum LogDetail<'a> {
    Number(i64),
    Word(&'static str),
    /// An account's id; anything but a UUID is left out.
    Account(&'a str),
    /// A place in the source, from a panic.
    Source {
        file: &'a str,
        line: u32,
    },
}

/// A recorded event as read back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoggedEvent {
    pub at_ms: i64,
    pub event: String,
    pub details: Vec<(String, LoggedValue)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LoggedValue {
    Number(i64),
    Word(String),
}

/// A log that can't be opened or written loses events and stops nothing.
pub struct EventLog {
    clock: Arc<dyn Clock>,
    sink: Option<Mutex<Sink>>,
}

struct Sink {
    directory: PathBuf,
    file: File,
    bytes: u64,
}

impl EventLog {
    /// Open the log under `cache_root` and note that a session began, and
    /// whether the one before it ended in order.
    pub fn open(cache_root: &Path, clock: Arc<dyn Clock>) -> Self {
        let sink = Sink::open(cache_root.join(DIRECTORY)).ok();
        let log = Self {
            clock,
            sink: sink.map(Mutex::new),
        };
        let before = match log.tail(1).last() {
            None => "none",
            Some(last) if last.event == CLOSED => CLOSED,
            Some(_) => "unfinished",
        };
        log.record(
            "opened",
            &[
                ("before", LogDetail::Word(before)),
                ("version", LogDetail::Word(env!("CARGO_PKG_VERSION"))),
            ],
        );
        log
    }

    /// A log that keeps nothing, for a core without a cache root.
    pub fn off() -> Self {
        Self {
            clock: Arc::new(sb_platform::SystemClock),
            sink: None,
        }
    }

    pub fn record(&self, event: &'static str, details: &[(&'static str, LogDetail<'_>)]) {
        if let Some(sink) = self.lock() {
            self.write(sink, event, details);
        }
    }

    /// [`EventLog::record`] for a panic hook, which may run while this
    /// thread holds the log.
    pub fn record_panic(&self, file: &str, line: u32) {
        let Some(sink) = &self.sink else { return };
        if let Ok(sink) = sink.try_lock() {
            self.write(
                sink,
                "panicked",
                &[("place", LogDetail::Source { file, line })],
            );
        }
    }

    fn write(
        &self,
        mut sink: MutexGuard<'_, Sink>,
        event: &'static str,
        details: &[(&'static str, LogDetail<'_>)],
    ) {
        let line = encode(self.clock.now(), event, details);
        // Nothing to tell a caller: the log is a help, never a duty.
        let _ = sink.append(line.as_bytes());
    }

    /// The last `limit` events, oldest first. A line this version can't
    /// read, or one holding anything a log line may not, is left out.
    pub fn tail(&self, limit: usize) -> Vec<LoggedEvent> {
        let Some(mut sink) = self.lock() else {
            return Vec::new();
        };
        let mut text = std::fs::read_to_string(sink.directory.join(PREVIOUS)).unwrap_or_default();
        if sink.file.rewind().is_ok() {
            let _ = sink.file.read_to_string(&mut text);
        }
        let mut events: Vec<_> = text.lines().rev().filter_map(decode).take(limit).collect();
        events.reverse();
        events
    }

    fn lock(&self) -> Option<MutexGuard<'_, Sink>> {
        // A panic between two writes leaves the sink usable.
        let sink = self.sink.as_ref()?;
        Some(
            sink.lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        )
    }
}

impl Drop for EventLog {
    fn drop(&mut self) {
        // Unwinding from a panic is no orderly end, though it runs this too.
        if !std::thread::panicking() {
            self.record(CLOSED, &[]);
        }
    }
}

impl Sink {
    fn open(directory: PathBuf) -> io::Result<Self> {
        std::fs::create_dir_all(&directory)?;
        let file = open_private(&directory.join(CURRENT))?;
        let bytes = file.metadata()?.len();
        Ok(Self {
            directory,
            file,
            bytes,
        })
    }

    fn append(&mut self, line: &[u8]) -> io::Result<()> {
        if self.bytes + line.len() as u64 > MAX_FILE_BYTES {
            let current = self.directory.join(CURRENT);
            std::fs::rename(&current, self.directory.join(PREVIOUS))?;
            self.file = open_private(&current)?;
            self.bytes = 0;
        }
        self.file.write_all(line)?;
        self.bytes += line.len() as u64;
        Ok(())
    }
}

fn open_private(path: &Path) -> io::Result<File> {
    use std::os::unix::fs::OpenOptionsExt as _;
    OpenOptions::new()
        .create(true)
        .read(true)
        .append(true)
        .mode(0o600)
        .open(path)
}

fn encode(at: Timestamp, event: &'static str, details: &[(&'static str, LogDetail<'_>)]) -> String {
    let mut line = Map::new();
    line.insert("at".to_owned(), at.as_millis().into());
    line.insert("event".to_owned(), event.into());
    for (name, detail) in details {
        let value = match *detail {
            LogDetail::Number(number) => number.into(),
            LogDetail::Word(word) => word.into(),
            LogDetail::Account(id) if is_uuid(id) => id.into(),
            LogDetail::Account(_) => continue,
            LogDetail::Source { file, line } => source(file, line).into(),
        };
        line.insert((*name).to_owned(), value);
    }
    let mut line = Value::Object(line).to_string();
    line.push('\n');
    line
}

fn decode(line: &str) -> Option<LoggedEvent> {
    let Value::Object(mut line) = serde_json::from_str(line).ok()? else {
        return None;
    };
    let at_ms = line.remove("at")?.as_i64()?;
    let event = word(&line.remove("event")?)?;
    let details = line
        .iter()
        .map(|(name, value)| {
            let value = match value.as_i64() {
                Some(number) => LoggedValue::Number(number),
                None => LoggedValue::Word(word(value)?),
            };
            is_word(name).then(|| (name.clone(), value))
        })
        .collect::<Option<Vec<_>>>()?;
    Some(LoggedEvent {
        at_ms,
        event,
        details,
    })
}

fn word(value: &Value) -> Option<String> {
    value
        .as_str()
        .filter(|text| is_word(text))
        .map(str::to_owned)
}

/// What a logged word may hold: too little for an address, a subject or
/// a path under the home folder.
fn is_word(text: &str) -> bool {
    (1..=80).contains(&text.len())
        && !text.starts_with('/')
        && text
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"_-.:/".contains(&byte))
}

fn is_uuid(text: &str) -> bool {
    text.len() == 36
        && text.bytes().enumerate().all(|(at, byte)| match at {
            8 | 13 | 18 | 23 => byte == b'-',
            _ => byte.is_ascii_hexdigit(),
        })
}

/// `src/event_log.rs:12`: the last three path parts name the place; what
/// comes before them can name a user.
fn source(file: &str, line: u32) -> String {
    let parts: Vec<&str> = file.rsplit(['/', '\\']).take(3).collect();
    let parts: Vec<&str> = parts.into_iter().rev().collect();
    let place = format!("{}:{line}", parts.join("/"));
    if is_word(&place) {
        place
    } else {
        format!("unknown:{line}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use sb_test_support::ScratchDir;

    struct At(i64);

    impl Clock for At {
        fn now(&self) -> Timestamp {
            Timestamp::from_millis(self.0)
        }
    }

    const ACCOUNT: &str = "0191b7a4-3f0e-7c55-9a1b-2f6d0c1e8a77";

    fn open(root: &Path) -> EventLog {
        EventLog::open(root, Arc::new(At(1_700)))
    }

    fn names(log: &EventLog) -> Vec<String> {
        log.tail(100).into_iter().map(|event| event.event).collect()
    }

    fn detail(event: &LoggedEvent, name: &str) -> Option<LoggedValue> {
        let found = event.details.iter().find(|(key, _)| key == name)?;
        Some(found.1.clone())
    }

    #[test]
    fn events_come_back_in_order_with_their_details() {
        let scratch = ScratchDir::new("event-log");
        let log = open(scratch.path());
        log.record(
            "account_offline",
            &[
                ("account", LogDetail::Account(ACCOUNT)),
                ("retry_ms", LogDetail::Number(5_000)),
            ],
        );
        let events = log.tail(100);
        assert_eq!(names(&log), ["opened", "account_offline"]);
        assert_eq!(events[1].at_ms, 1_700);
        assert_eq!(
            events[1].details,
            [
                ("account".to_owned(), LoggedValue::Word(ACCOUNT.to_owned())),
                ("retry_ms".to_owned(), LoggedValue::Number(5_000)),
            ]
        );
        assert_eq!(log.tail(1).len(), 1);
    }

    #[test]
    fn an_opening_says_how_the_last_session_ended() {
        let scratch = ScratchDir::new("event-log-sessions");
        let before = |log: &EventLog| detail(log.tail(1).last().unwrap(), "before").unwrap();
        let word = |text: &str| LoggedValue::Word(text.to_owned());

        let first = open(scratch.path());
        assert_eq!(before(&first), word("none"));
        drop(first);
        let second = open(scratch.path());
        assert_eq!(before(&second), word("closed"));
        // A process that was killed runs no destructor.
        std::mem::forget(second);
        let third = open(scratch.path());
        assert_eq!(before(&third), word("unfinished"));

        let root = scratch.path().to_owned();
        drop(third);
        std::thread::spawn(move || {
            let _log = open(&root);
            panic!("synthetic");
        })
        .join()
        .unwrap_err();
        assert_eq!(before(&open(scratch.path())), word("unfinished"));
    }

    #[test]
    fn a_full_log_keeps_its_newest_events_in_bounded_space() {
        let scratch = ScratchDir::new("event-log-full");
        let log = open(scratch.path());
        for number in 0..30_000 {
            log.record("step", &[("number", LogDetail::Number(number))]);
        }
        let directory = scratch.path().join(DIRECTORY);
        let size = |name: &str| std::fs::metadata(directory.join(name)).unwrap().len();
        assert!(size(CURRENT) <= MAX_FILE_BYTES);
        assert!(size(PREVIOUS) <= MAX_FILE_BYTES);
        let events = log.tail(5_000);
        assert_eq!(events.len(), 5_000);
        assert_eq!(
            detail(&events[0], "number"),
            Some(LoggedValue::Number(25_000))
        );
        assert_eq!(
            detail(&events[4_999], "number"),
            Some(LoggedValue::Number(29_999))
        );
    }

    #[test]
    fn nothing_personal_is_written_or_read_back() {
        let scratch = ScratchDir::new("event-log-private");
        let log = open(scratch.path());
        log.record(
            "account_offline",
            &[("account", LogDetail::Account("owner@example.org"))],
        );
        log.record_panic("/Users/someone/src/sb-engine/src/engine.rs", 12);
        let path = scratch.path().join(DIRECTORY).join(CURRENT);
        let written = std::fs::read_to_string(&path).unwrap();
        assert!(!written.contains("example.org"), "{written}");
        assert!(!written.contains("someone"), "{written}");
        assert_eq!(
            detail(log.tail(1).last().unwrap(), "place"),
            Some(LoggedValue::Word("sb-engine/src/engine.rs:12".to_owned()))
        );

        // Lines something else put there.
        let mut file = OpenOptions::new().append(true).open(&path).unwrap();
        for line in [
            r#"{"at":1,"event":"x","who":"owner@example.org"}"#,
            r#"{"at":1,"event":"a subject line"}"#,
            r#"{"at":1,"event":"x","path":"/Users/someone"}"#,
            r#"{"at":1,"event":"x","deep":{"a":1}}"#,
            "not json",
        ] {
            writeln!(file, "{line}").unwrap();
        }
        assert_eq!(names(&log), ["opened", "account_offline", "panicked"]);
    }

    #[test]
    fn only_the_owner_can_read_the_log() {
        use std::os::unix::fs::PermissionsExt as _;
        let scratch = ScratchDir::new("event-log-mode");
        let _log = open(scratch.path());
        let path = scratch.path().join(DIRECTORY).join(CURRENT);
        let mode = std::fs::metadata(path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    #[test]
    fn a_log_that_cant_be_opened_stops_nothing() {
        let scratch = ScratchDir::new("event-log-blocked");
        std::fs::write(scratch.path().join(DIRECTORY), b"a file").unwrap();
        let log = open(scratch.path());
        log.record("step", &[]);
        assert!(log.tail(10).is_empty());
        EventLog::off().record("step", &[]);
    }
}
