//! The platform check (spec/01 rule 6): what depends on the system a
//! crate is built for enters through `sb-platform`, so no other layered
//! crate's production code asks for it, except in the files
//! `layers.toml` names with a reason.
//!
//! This one reads source text, unlike the other checks: a `cfg` that is
//! off on the machine at hand leaves no trace in what the toolchain
//! reports. It looks for the predicates by name, on lines that aren't
//! comments, outside test modules and test files.

use std::collections::BTreeSet;
use std::ffi::OsStr;
use std::path::{Path, PathBuf};

use super::config::Config;
use super::meta::Member;
use super::{Class, Error, LAYERS_FILE, Violation};
use crate::rel;

/// The crate the platform differences belong to.
const PLATFORM_CRATE: &str = "sb_platform";

/// The predicates that name a system. `unix` isn't one of them: every
/// system Sweetbriar builds for is.
const PREDICATES: [&str; 2] = ["target_os", "target_vendor"];

pub(crate) fn check(
    root: &Path,
    config: &Config,
    members: &[Member],
) -> Result<Vec<Violation>, Error> {
    let mut out = Vec::new();
    let mut unused: BTreeSet<&PathBuf> = config.platform_files().iter().collect();
    for member in members {
        let layered = matches!(config.classify(&member.krate), Some(Class::Layer(_)));
        if !layered || member.krate == PLATFORM_CRATE {
            continue;
        }
        let mut files = Vec::new();
        sources(&member.dir.join("src"), &mut files)?;
        for path in files {
            let text = std::fs::read_to_string(&path).map_err(|e| unreadable(&path, &e))?;
            let lines = asking_lines(&text);
            let file = rel(&path, root);
            if lines.is_empty() || config.platform_files().contains(&file) {
                if !lines.is_empty() {
                    unused.remove(&file);
                }
                continue;
            }
            out.extend(lines.into_iter().map(|line| {
                Violation::at(
                    file.clone(),
                    line,
                    &member.krate,
                    "asks for the target system; that belongs in sb-platform (or in \
                     layers.toml's [platform_cfg], with a reason)"
                        .to_string(),
                )
            }));
        }
    }
    out.extend(unused.into_iter().map(|file| {
        Violation::at(
            PathBuf::from(LAYERS_FILE),
            1,
            "[platform_cfg]",
            format!("`{}` no longer asks for the target system", file.display()),
        )
    }));
    Ok(out)
}

/// The production `.rs` files under `dir`.
fn sources(dir: &Path, out: &mut Vec<PathBuf>) -> Result<(), Error> {
    if !dir.exists() {
        return Ok(());
    }
    for entry in std::fs::read_dir(dir).map_err(|e| unreadable(dir, &e))? {
        let path = entry.map_err(|e| unreadable(dir, &e))?.path();
        let stem = path.file_stem().and_then(OsStr::to_str).unwrap_or_default();
        if matches!(stem, "tests" | "testing") || stem.ends_with("_tests") {
            continue;
        }
        if path.is_dir() {
            sources(&path, out)?;
        } else if path.extension() == Some(OsStr::new("rs")) {
            out.push(path);
        }
    }
    Ok(())
}

fn unreadable(path: &Path, error: &std::io::Error) -> Error {
    Error::Workspace(format!("{}: {error}", path.display()))
}

/// The 1-based lines that name a system, outside comments and inline
/// `#[cfg(test)]` modules, which end at their unindented brace.
fn asking_lines(text: &str) -> Vec<usize> {
    let mut found = Vec::new();
    let mut lines = text.lines().enumerate().peekable();
    while let Some((index, line)) = lines.next() {
        let opens_tests = line == "#[cfg(test)]"
            && lines
                .peek()
                .is_some_and(|(_, next)| next.starts_with("mod ") && next.ends_with('{'));
        if opens_tests {
            lines.by_ref().find(|(_, line)| *line == "}");
            continue;
        }
        if !line.trim_start().starts_with("//") && PREDICATES.iter().any(|p| line.contains(p)) {
            found.push(index + 1);
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn comments_and_inline_tests_are_left_out() {
        let text = "// target_os\n#[cfg(target_os = \"macos\")]\nfn a() {}\n#[cfg(test)]\n\
                    mod tests {\n    #[cfg(target_os = \"linux\")]\n    fn b() {}\n}\n\
                    const C: bool = cfg!(target_vendor = \"apple\");\n";
        assert_eq!(asking_lines(text), [2, 9]);
    }
}
