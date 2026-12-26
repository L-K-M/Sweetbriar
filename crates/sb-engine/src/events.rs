//! What the engine writes to the event log (spec/10 "Privacy") besides
//! the account workers' conditions: failed commands, slow passes, panics
//! and the app's own hangs.

use std::sync::{Arc, Mutex, Once, Weak};
use std::time::Duration;

use sb_resources::{EventLog, LogDetail};

use crate::Engine;
use crate::engine::Worker;

/// A sync pass this long is worth a line; most take well under a second.
const SLOW_PASS: Duration = Duration::from_secs(10);

/// The log a panic goes to: the last opened engine's.
static PANIC_LOG: Mutex<Weak<EventLog>> = Mutex::new(Weak::new());
static PANIC_HOOK: Once = Once::new();

/// Note where the core panics from now on, before the hook that was
/// there runs. The message stays out: it may quote what was being read.
pub(crate) fn log_panics(log: &Arc<EventLog>) {
    *PANIC_LOG
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = Arc::downgrade(log);
    PANIC_HOOK.call_once(|| {
        let before = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |panic| {
            let log = PANIC_LOG.try_lock().ok().and_then(|log| log.upgrade());
            if let (Some(log), Some(at)) = (log, panic.location()) {
                log.record_panic(at.file(), at.line());
            }
            before(panic);
        }));
    });
}

/// The method a command's body was written in: `archive_messages` for
/// `sb_engine::filing::<impl Engine>::archive_messages::{{closure}}`.
pub(crate) fn command_name<Body>() -> &'static str {
    std::any::type_name::<Body>()
        .rsplit("::")
        .find(|part| {
            part.bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_')
        })
        .unwrap_or("unknown")
}

/// Note a pass that took long, however it ended.
pub(crate) fn log_slow(worker: &Worker, event: &'static str, account_id: &str, took: Duration) {
    if took < SLOW_PASS {
        return;
    }
    let took = i64::try_from(took.as_millis()).unwrap_or(i64::MAX);
    worker.resources().log().record(
        event,
        &[
            ("account", LogDetail::Account(account_id)),
            ("ms", LogDetail::Number(took)),
        ],
    );
}

impl Engine {
    /// `report_hang(milliseconds)` (spec/07): the shell's main thread
    /// didn't answer for this long.
    pub fn report_hang(&self, milliseconds: u32) {
        self.resources().log().record(
            "app_hang",
            &[("ms", LogDetail::Number(i64::from(milliseconds)))],
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::EngineError;
    use sb_resources::LoggedValue;
    use sb_test_support::{ScratchDir, block_on};

    fn name_of<Body>(_: Body) -> &'static str {
        command_name::<Body>()
    }

    #[test]
    fn a_command_is_named_after_its_method() {
        assert_eq!(name_of(|| ()), "a_command_is_named_after_its_method");
        assert_eq!(
            name_of(|| async { std::future::ready(()).await }),
            "a_command_is_named_after_its_method"
        );
    }

    #[test]
    fn the_log_tells_what_failed_and_that_the_core_closed() {
        let scratch = ScratchDir::new("engine-events");
        let (store, cache) = (scratch.path().join("store"), scratch.path().join("cache"));
        let engine = block_on(Engine::open_with_cache(&store, &cache)).unwrap();
        let failed: Result<(), _> = block_on(engine.command(|_worker| async {
            Err(EngineError::invalid_input(
                "address",
                "owner@example.org isn't one",
            ))
        }));
        failed.unwrap_err();
        engine.report_hang(1_200);
        let log = Arc::clone(engine.resources().log());
        let line = std::thread::spawn(|| panic!("owner@example.org")).join();
        assert!(line.is_err());

        let events = log.tail(100);
        let named: Vec<_> = events.iter().map(|event| event.event.as_str()).collect();
        assert!(
            named.starts_with(&["opened", "command_failed", "app_hang"]),
            "{named:?}"
        );
        assert_eq!(
            events[1].details,
            [
                (
                    "code".to_owned(),
                    LoggedValue::Word("invalid_input".to_owned())
                ),
                (
                    "command".to_owned(),
                    LoggedValue::Word(
                        "the_log_tells_what_failed_and_that_the_core_closed".to_owned()
                    )
                ),
            ]
        );
        let text = std::fs::read_to_string(cache.join("diagnostics/core-events.jsonl")).unwrap();
        assert!(!text.contains("example.org"), "{text}");

        drop(log);
        block_on(engine.shutdown()).unwrap();
        let text = std::fs::read_to_string(cache.join("diagnostics/core-events.jsonl")).unwrap();
        assert!(text.trim_end().ends_with(r#""event":"closed"}"#), "{text}");
    }
}
