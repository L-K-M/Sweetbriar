//! `sb-platform` — L5. Secret store, clock, filesystem seams, paths and
//! platform facts: the real implementations of the `sb-types` seam
//! traits. Platform services enter the core only through here.
//!
//! Unsafe code lives only in this crate (spec/01), each block with a
//! `// SAFETY:` comment.
#[cfg(not(any(target_os = "linux", target_os = "macos")))]
compile_error!("sb-platform supports Linux and macOS only");

mod clock;
mod fs;
mod location;
mod random;
mod roots;
#[cfg_attr(target_os = "linux", path = "linux_secret.rs")]
mod secret;
mod version;

pub use clock::SystemClock;
pub use fs::RealFs;
pub use random::OsRandom;
pub use roots::{default_cache_root, default_data_root};
pub use sb_types::secret::{Secret, SecretError, SecretStore, valid_credential_ref};
pub use secret::PlatformSecrets;
pub use version::macos_version;

// Adjacent item exports let resources compose platform seams without a store.
pub use sb_types::fs::{Fs, Lease, Location, LockError, Metadata, ReadFile, WriteFile};
pub use sb_types::random::Random;
