//! A panic leaves its place in the event log and nothing of its message
//! (spec/10 "Privacy"). The hook belongs to the process, so this test
//! has one to itself.

use sb_engine::Engine;
use sb_test_support::{ScratchDir, block_on};

#[test]
fn a_panic_is_logged_by_its_place_alone() {
    let scratch = ScratchDir::new("engine-panics");
    let cache = scratch.path().join("cache");
    let engine = block_on(Engine::open_with_cache(
        scratch.path().join("store"),
        &cache,
    ))
    .unwrap();

    std::thread::spawn(|| panic!("owner@example.org"))
        .join()
        .unwrap_err();

    let log = std::fs::read_to_string(cache.join("diagnostics/core-events.jsonl")).unwrap();
    let last = log.lines().last().unwrap();
    assert!(last.contains(r#""event":"panicked""#), "{log}");
    assert!(last.contains("tests/panics.rs:"), "{log}");
    assert!(!log.contains("example.org"), "{log}");
    block_on(engine.shutdown()).unwrap();
}
