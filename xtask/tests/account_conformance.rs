//! The table in spec/11 "Account conformance" names a test for each
//! promise and kind of account; this keeps those names true.

use std::fs;
use std::path::{Path, PathBuf};

const HEADING: &str = "## Account conformance";
/// The kinds of account, one column each after the promise.
const KINDS: usize = 3;

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("xtask lives in the workspace")
        .to_owned()
}

/// Every Rust source under `directory`, joined.
fn sources(directory: &Path, into: &mut String) {
    for entry in fs::read_dir(directory).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            sources(&path, into);
        } else if path.extension().is_some_and(|extension| extension == "rs") {
            into.push_str(&fs::read_to_string(&path).unwrap());
        }
    }
}

#[test]
fn every_promise_names_a_test_for_every_kind_of_account() {
    let spec = fs::read_to_string(root().join("spec/11-testing.md")).unwrap();
    let section = spec.split_once(HEADING).expect("the section exists").1;
    let section = section.split("\n## ").next().unwrap();
    let mut code = String::new();
    sources(&root().join("crates"), &mut code);

    let mut promises = 0;
    for row in section.lines().filter(|line| line.starts_with("| ")) {
        let cells: Vec<&str> = row.trim_matches('|').split('|').map(str::trim).collect();
        if cells[0] == "Promise" {
            continue;
        }
        promises += 1;
        assert_eq!(cells.len(), KINDS + 1, "{row}");
        for cell in &cells[1..] {
            if *cell == "Read-only" {
                continue;
            }
            let name = cell
                .strip_prefix('`')
                .and_then(|name| name.strip_suffix('`'))
                .unwrap_or_else(|| panic!("no test named for: {}", cells[0]));
            assert!(code.contains(&format!("fn {name}(")), "no test {name}");
        }
    }
    assert!(promises > 0, "the table has rows");
}
