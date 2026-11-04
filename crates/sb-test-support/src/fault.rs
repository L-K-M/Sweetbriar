//! `FaultFs`: a pass-through `Fs` wrapper that fails exactly one
//! chosen operation — the Nth call of it — with a chosen failure shape
//! (spec/11 "I/O faults": short writes, `ENOSPC`, `EIO`, rename and
//! directory-sync failures). Every other call goes to the wrapped `Fs`
//! unchanged, and every operation is counted, so a test can assert what
//! the code under test actually attempted.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use sb_types::fs::{
    ConfinedDir, DirectoryIdentity, FileIdentity, Fs, Lease, Location, LockError, Metadata,
    ReadFile, ReadWriteFile, WriteFile,
};

/// The filesystem operations `FaultFs` can count and fail, named after
/// the `Fs` (or write-handle) method they wrap.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FsOp {
    /// Change the length of a retained read/write file.
    Truncate,
    CreatePrivateDir,
    RestrictDir,
    RemoveDirAll,
    Quarantine,
    ReadDir,
    /// `write` on a file the wrapper handed out.
    Write,
    /// `sync_all` on a file the wrapper handed out.
    SyncFile,
    /// `Fs::sync_dir`.
    SyncDir,
    /// `Fs::rename`.
    Rename,
    /// `Fs::create_dir`.
    CreateDir,
    /// `Fs::create`.
    Create,
    /// `Fs::clone_file`.
    CloneFile,
    /// `Fs::remove`.
    Remove,
    /// `Fs::open`.
    Open,
    /// `Fs::open_regular`.
    OpenRegular,
    /// `Fs::metadata`.
    Metadata,
    /// `read` on a read handle the wrapper handed out.
    Read,
    /// `seek` on a read handle the wrapper handed out.
    Seek,
}

/// The shape of the injected failure.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FaultKind {
    /// Write about half the buffer, then fail: a torn write, as when
    /// space runs out mid-block. Only meaningful on [`FsOp::Write`];
    /// everywhere else it behaves like [`FaultKind::Eio`].
    ShortWrite,
    /// A recursive removal deletes some entries, then fails with EIO.
    PartialRemove,
    /// `ENOSPC`: the filesystem is full.
    NoSpace,
    /// `EIO`: the storage layer failed.
    Eio,
    /// An error of a chosen `io::ErrorKind`, for causes the named kinds
    /// do not cover (e.g. `PermissionDenied`).
    Kind(io::ErrorKind),
}

/// How many calls of each operation have gone through, per kind.
#[derive(Default)]
struct Counts {
    truncate: u64,
    create_private_dir: u64,
    restrict_dir: u64,
    remove_dir_all: u64,
    quarantine: u64,
    read_dir: u64,
    write: u64,
    sync_file: u64,
    sync_dir: u64,
    rename: u64,
    create_dir: u64,
    create: u64,
    clone_file: u64,
    remove: u64,
    open: u64,
    open_regular: u64,
    metadata: u64,
    read: u64,
    seek: u64,
}

impl Counts {
    fn slot(&mut self, op: FsOp) -> &mut u64 {
        match op {
            FsOp::Truncate => &mut self.truncate,
            FsOp::CreatePrivateDir => &mut self.create_private_dir,
            FsOp::RestrictDir => &mut self.restrict_dir,
            FsOp::RemoveDirAll => &mut self.remove_dir_all,
            FsOp::Quarantine => &mut self.quarantine,
            FsOp::ReadDir => &mut self.read_dir,
            FsOp::Write => &mut self.write,
            FsOp::SyncFile => &mut self.sync_file,
            FsOp::SyncDir => &mut self.sync_dir,
            FsOp::Rename => &mut self.rename,
            FsOp::CreateDir => &mut self.create_dir,
            FsOp::Create => &mut self.create,
            FsOp::CloneFile => &mut self.clone_file,
            FsOp::Remove => &mut self.remove,
            FsOp::Open => &mut self.open,
            FsOp::OpenRegular => &mut self.open_regular,
            FsOp::Metadata => &mut self.metadata,
            FsOp::Read => &mut self.read,
            FsOp::Seek => &mut self.seek,
        }
    }
}

/// The one fault being injected, shared with the write handles.
struct FaultPlan {
    op: FsOp,
    /// 1-based: fail this call of `op`.
    nth: u64,
    kind: FaultKind,
    counts: Mutex<Counts>,
}

impl FaultPlan {
    /// Count one call of `op` and say how it fails, if it does.
    fn fire(&self, op: FsOp) -> Option<FaultKind> {
        let mut counts = self
            .counts
            .lock()
            .expect("a panicking thread held the fault counters");
        let count = {
            let slot = counts.slot(op);
            *slot += 1;
            *slot
        };
        (op == self.op && count == self.nth).then_some(self.kind)
    }

    fn calls(&self, op: FsOp) -> u64 {
        let mut counts = self
            .counts
            .lock()
            .expect("a panicking thread held the fault counters");
        *counts.slot(op)
    }
}

/// The failure the kind describes, as an `io::Error`.
fn fault_error(kind: FaultKind) -> io::Error {
    match kind {
        FaultKind::NoSpace => io::Error::from_raw_os_error(libc::ENOSPC),
        // `ShortWrite` already wrote its half; the error that ends the
        // write is the same one a failing device would give.
        FaultKind::Eio | FaultKind::ShortWrite | FaultKind::PartialRemove => {
            io::Error::from_raw_os_error(libc::EIO)
        }
        FaultKind::Kind(kind) => io::Error::from(kind),
    }
}

/// An `Fs` that fails the Nth call of one operation (spec/11), passing
/// everything else through to the wrapped `Fs`.
pub struct FaultFs {
    inner: Arc<dyn Fs>,
    plan: Arc<FaultPlan>,
}

impl FaultFs {
    /// Fail the `nth` call (1-based) of `op` with `kind`.
    pub fn new(inner: Arc<dyn Fs>, op: FsOp, nth: u64, kind: FaultKind) -> Self {
        assert!(nth >= 1, "fault points are 1-based");
        Self {
            inner,
            plan: Arc::new(FaultPlan {
                op,
                nth,
                kind,
                counts: Mutex::new(Counts::default()),
            }),
        }
    }

    /// How many calls of `op` have gone through so far.
    pub fn calls(&self, op: FsOp) -> u64 {
        self.plan.calls(op)
    }
}

struct FaultConfinedDir {
    inner: Box<dyn ConfinedDir>,
    plan: Arc<FaultPlan>,
}

impl ConfinedDir for FaultConfinedDir {
    fn visit_children(
        &self,
        visitor: &mut dyn FnMut(&Path) -> io::Result<std::ops::ControlFlow<()>>,
    ) -> io::Result<std::ops::ControlFlow<()>> {
        if let Some(kind) = self.plan.fire(FsOp::ReadDir) {
            return Err(fault_error(kind));
        }
        self.inner.visit_children(&mut |name| {
            if let Some(kind) = self.plan.fire(FsOp::Read) {
                return Err(fault_error(kind));
            }
            visitor(name)
        })
    }
    fn set_ownership(&self, bytes: &[u8]) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::Write) {
            return Err(fault_error(kind));
        }
        self.inner.set_ownership(bytes)
    }
    fn ownership(&self) -> io::Result<Vec<u8>> {
        if let Some(kind) = self.plan.fire(FsOp::Read) {
            return Err(fault_error(kind));
        }
        self.inner.ownership()
    }
    fn identity(&self) -> io::Result<DirectoryIdentity> {
        if let Some(kind) = self.plan.fire(FsOp::Open) {
            return Err(fault_error(kind));
        }
        self.inner.identity()
    }
    fn open_dir(&self, name: &Path) -> io::Result<Box<dyn ConfinedDir>> {
        if let Some(kind) = self.plan.fire(FsOp::Open) {
            return Err(fault_error(kind));
        }
        Ok(Box::new(Self {
            inner: self.inner.open_dir(name)?,
            plan: self.plan.clone(),
        }))
    }
    fn create_private_dir(&self, name: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::CreatePrivateDir) {
            return Err(fault_error(kind));
        }
        self.inner.create_private_dir(name)
    }
    fn create(&self, name: &Path) -> io::Result<Box<dyn WriteFile>> {
        if let Some(kind) = self.plan.fire(FsOp::Create) {
            return Err(fault_error(kind));
        }
        Ok(Box::new(FaultWrite {
            inner: self.inner.create(name)?,
            plan: self.plan.clone(),
        }))
    }
    fn create_read_write(&self, name: &Path) -> io::Result<Box<dyn ReadWriteFile>> {
        if let Some(kind) = self.plan.fire(FsOp::Create) {
            return Err(fault_error(kind));
        }
        Ok(Box::new(FaultReadWrite {
            inner: self.inner.create_read_write(name)?,
            plan: self.plan.clone(),
        }))
    }
    fn remove_file(&self, name: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::Remove) {
            return Err(fault_error(kind));
        }
        self.inner.remove_file(name)
    }
    fn remove_empty_dir(&self, name: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::RemoveDirAll) {
            return Err(fault_error(kind));
        }
        self.inner.remove_empty_dir(name)
    }
    fn sync(&self) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::SyncDir) {
            return Err(fault_error(kind));
        }
        self.inner.sync()
    }
    fn open_regular(&self, path: &Path) -> io::Result<(Box<dyn ReadFile>, Metadata)> {
        if let Some(kind) = self.plan.fire(FsOp::Open) {
            return Err(fault_error(kind));
        }
        let (inner, metadata) = self.inner.open_regular(path)?;
        Ok((
            Box::new(FaultRead {
                inner,
                plan: self.plan.clone(),
            }),
            metadata,
        ))
    }
    fn open_regular_identified(
        &self,
        path: &Path,
    ) -> io::Result<(Box<dyn ReadFile>, Metadata, FileIdentity)> {
        if let Some(kind) = self.plan.fire(FsOp::Open) {
            return Err(fault_error(kind));
        }
        let (inner, metadata, identity) = self.inner.open_regular_identified(path)?;
        Ok((
            Box::new(FaultRead {
                inner,
                plan: self.plan.clone(),
            }),
            metadata,
            identity,
        ))
    }
}

impl Fs for FaultFs {
    fn open_confined_dir(&self, path: &Path) -> io::Result<Box<dyn ConfinedDir>> {
        if let Some(kind) = self.plan.fire(FsOp::Open) {
            return Err(fault_error(kind));
        }
        Ok(Box::new(FaultConfinedDir {
            inner: self.inner.open_confined_dir(path)?,
            plan: self.plan.clone(),
        }))
    }

    fn open_no_follow(&self, path: &Path) -> io::Result<Box<dyn sb_types::fs::ReadFile>> {
        if let Some(kind) = self.plan.fire(FsOp::Open) {
            return Err(fault_error(kind));
        }
        Ok(Box::new(FaultRead {
            inner: self.inner.open_no_follow(path)?,
            plan: self.plan.clone(),
        }))
    }
    fn create(&self, path: &Path) -> io::Result<Box<dyn WriteFile>> {
        if let Some(kind) = self.plan.fire(FsOp::Create) {
            return Err(fault_error(kind));
        }
        let inner = self.inner.create(path)?;
        Ok(Box::new(FaultWrite {
            inner,
            plan: self.plan.clone(),
        }))
    }

    fn clone_file(&self, from: &Path, to: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::CloneFile) {
            return Err(fault_error(kind));
        }
        self.inner.clone_file(from, to)
    }

    fn open(&self, path: &Path) -> io::Result<Box<dyn sb_types::fs::ReadFile>> {
        if let Some(kind) = self.plan.fire(FsOp::Open) {
            return Err(fault_error(kind));
        }
        Ok(Box::new(FaultRead {
            inner: self.inner.open(path)?,
            plan: self.plan.clone(),
        }))
    }

    fn open_regular(&self, path: &Path) -> io::Result<(Box<dyn sb_types::fs::ReadFile>, Metadata)> {
        if let Some(kind) = self.plan.fire(FsOp::OpenRegular) {
            return Err(fault_error(kind));
        }
        let (file, metadata) = self.inner.open_regular(path)?;
        Ok((
            Box::new(FaultRead {
                inner: file,
                plan: self.plan.clone(),
            }),
            metadata,
        ))
    }

    fn metadata(&self, path: &Path) -> io::Result<Option<Metadata>> {
        if let Some(kind) = self.plan.fire(FsOp::Metadata) {
            return Err(fault_error(kind));
        }
        self.inner.metadata(path)
    }

    fn read_dir(&self, path: &Path) -> io::Result<Vec<PathBuf>> {
        if let Some(kind) = self.plan.fire(FsOp::ReadDir) {
            return Err(fault_error(kind));
        }
        self.inner.read_dir(path)
    }

    fn create_dir(&self, path: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::CreateDir) {
            return Err(fault_error(kind));
        }
        self.inner.create_dir(path)
    }

    fn create_private_dir(&self, path: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::CreatePrivateDir) {
            return Err(fault_error(kind));
        }
        self.inner.create_private_dir(path)
    }

    fn restrict_dir(&self, path: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::RestrictDir) {
            return Err(fault_error(kind));
        }
        self.inner.restrict_dir(path)
    }

    fn remove_dir_all(&self, path: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::RemoveDirAll) {
            if matches!(kind, FaultKind::PartialRemove) {
                for name in [".sweetbriar-owner", "state.sqlite"] {
                    match self.inner.remove(&path.join(name)) {
                        Ok(()) => {}
                        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                        Err(e) => return Err(e),
                    }
                }
            }
            return Err(fault_error(kind));
        }
        self.inner.remove_dir_all(path)
    }

    fn quarantine(&self, path: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::Quarantine) {
            return Err(fault_error(kind));
        }
        self.inner.quarantine(path)
    }

    /// Backup exclusion protects no bytes, so it is not a fault point:
    /// the callers ignore its failure anyway, and counting it would move
    /// every later fault plan.
    fn exclude_from_backup(&self, path: &Path) -> io::Result<()> {
        self.inner.exclude_from_backup(path)
    }

    fn sync_dir(&self, path: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::SyncDir) {
            return Err(fault_error(kind));
        }
        self.inner.sync_dir(path)
    }

    fn rename(&self, from: &Path, to: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::Rename) {
            return Err(fault_error(kind));
        }
        self.inner.rename(from, to)
    }

    fn remove(&self, path: &Path) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::Remove) {
            return Err(fault_error(kind));
        }
        self.inner.remove(path)
    }

    fn canonicalize(&self, path: &Path) -> io::Result<PathBuf> {
        self.inner.canonicalize(path)
    }

    fn lock_exclusive(&self, path: &Path) -> Result<Box<dyn Lease>, LockError> {
        self.inner.lock_exclusive(path)
    }

    fn location(&self, path: &Path) -> io::Result<Location> {
        self.inner.location(path)
    }
}

/// A write handle whose `write` and `sync_all` count (and can fail)
/// like any other operation.
struct FaultReadWrite {
    inner: Box<dyn ReadWriteFile>,
    plan: Arc<FaultPlan>,
}

impl ReadWriteFile for FaultReadWrite {
    fn read_at(&self, bytes: &mut [u8], offset: u64) -> io::Result<usize> {
        if let Some(kind) = self.plan.fire(FsOp::Read) {
            return Err(fault_error(kind));
        }
        self.inner.read_at(bytes, offset)
    }
    fn write_at(&self, bytes: &[u8], offset: u64) -> io::Result<usize> {
        match self.plan.fire(FsOp::Write) {
            Some(FaultKind::ShortWrite) => {
                let len = bytes.len().div_ceil(2);
                if len > 0 {
                    self.inner.write_at(&bytes[..len], offset)?;
                }
                Err(fault_error(FaultKind::ShortWrite))
            }
            Some(kind) => Err(fault_error(kind)),
            None => self.inner.write_at(bytes, offset),
        }
    }
    fn set_len(&self, len: u64) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::Truncate) {
            return Err(fault_error(kind));
        }
        self.inner.set_len(len)
    }
    fn len(&self) -> io::Result<u64> {
        if let Some(kind) = self.plan.fire(FsOp::Read) {
            return Err(fault_error(kind));
        }
        self.inner.len()
    }
    fn sync_all(&self) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::SyncFile) {
            return Err(fault_error(kind));
        }
        self.inner.sync_all()
    }
    fn identity(&self) -> io::Result<FileIdentity> {
        if let Some(kind) = self.plan.fire(FsOp::Open) {
            return Err(fault_error(kind));
        }
        self.inner.identity()
    }
}

struct FaultWrite {
    inner: Box<dyn WriteFile>,
    plan: Arc<FaultPlan>,
}

impl io::Write for FaultWrite {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self.plan.fire(FsOp::Write) {
            // A torn write: about half the buffer lands, then the
            // failure — the caller cannot know how much was written.
            Some(FaultKind::ShortWrite) => {
                let keep = buf.len().div_ceil(2);
                if keep > 0 {
                    self.inner.write_all(&buf[..keep])?;
                }
                Err(fault_error(FaultKind::ShortWrite))
            }
            Some(kind) => Err(fault_error(kind)),
            None => self.inner.write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

impl WriteFile for FaultWrite {
    fn sync_all(&mut self) -> io::Result<()> {
        if let Some(kind) = self.plan.fire(FsOp::SyncFile) {
            return Err(fault_error(kind));
        }
        self.inner.sync_all()
    }
}

/// A read handle whose `read` counts (and can fail) like any other
/// operation, and so does `seek`; the rest pass through.
struct FaultRead {
    inner: Box<dyn sb_types::fs::ReadFile>,
    plan: Arc<FaultPlan>,
}

impl io::Read for FaultRead {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if let Some(kind) = self.plan.fire(FsOp::Read) {
            return Err(fault_error(kind));
        }
        self.inner.read(buf)
    }
}

impl io::Seek for FaultRead {
    fn seek(&mut self, position: io::SeekFrom) -> io::Result<u64> {
        if let Some(kind) = self.plan.fire(FsOp::Seek) {
            return Err(fault_error(kind));
        }
        self.inner.seek(position)
    }
}

#[cfg(test)]
mod tests {
    use std::io::Write as _;
    use std::path::Path;

    use super::*;
    use crate::SimFs;

    /// A scratch in-memory root: the sim needs no disk and counts as
    /// `Local` everywhere.
    fn scratch_fs() -> (Arc<SimFs>, PathBuf) {
        let fs = Arc::new(SimFs::new());
        fs.create_dir(Path::new("/x")).unwrap();
        (fs, PathBuf::from("/x"))
    }

    #[test]
    fn confined_enumeration_propagates_faults_and_retries() {
        use std::ops::ControlFlow;
        let (inner, dir) = scratch_fs();
        inner.create(&dir.join("a")).unwrap();
        inner.create(&dir.join("b")).unwrap();
        for (op, nth) in [(FsOp::ReadDir, 1), (FsOp::Read, 2)] {
            let fs = FaultFs::new(inner.clone(), op, nth, FaultKind::Eio);
            let root = fs.open_confined_dir(&dir).unwrap();
            assert!(
                root.visit_children(&mut |_| Ok(ControlFlow::Continue(())))
                    .is_err()
            );
            let mut count = 0;
            assert_eq!(
                root.visit_children(&mut |_| {
                    count += 1;
                    Ok(ControlFlow::Continue(()))
                })
                .unwrap(),
                ControlFlow::Continue(())
            );
            assert_eq!(count, 2);
        }
    }

    #[test]
    fn confined_directory_operations_obey_open_and_read_faults() {
        let (inner, dir) = scratch_fs();
        inner
            .create(&dir.join("file"))
            .unwrap()
            .write_all(b"data")
            .unwrap();
        let fs = FaultFs::new(inner.clone(), FsOp::Open, 2, FaultKind::Eio);
        let root = fs.open_confined_dir(&dir).unwrap();
        assert!(root.open_regular(Path::new("file")).is_err());
        assert!(root.open_regular(Path::new("file")).is_ok());
        let fs = FaultFs::new(inner, FsOp::Read, 1, FaultKind::Eio);
        let root = fs.open_confined_dir(&dir).unwrap();
        let mut file = root.open_regular(Path::new("file")).unwrap().0;
        assert!(std::io::Read::read(&mut file, &mut [0; 4]).is_err());
    }

    /// Only the Nth call of the chosen operation fails — exactly once —
    /// and the counts see every call, handle writes included.
    #[test]
    fn the_nth_call_of_one_operation_fails_once() {
        let (inner, dir) = scratch_fs();
        let fs = FaultFs::new(inner, FsOp::SyncFile, 2, FaultKind::Eio);
        let path = dir.join("only");
        let mut file = fs.create(&path).unwrap();
        file.write_all(b"bytes").unwrap();
        // The first sync passes, the second is the fault, and the
        // fault is spent: a third call passes again (a retry works).
        file.sync_all().unwrap();
        assert_eq!(file.sync_all().unwrap_err().raw_os_error(), Some(libc::EIO));
        file.sync_all().unwrap();
        drop(file);
        assert_eq!(fs.calls(FsOp::SyncFile), 3);
        assert_eq!(fs.calls(FsOp::Write), 1);
        assert_eq!(fs.calls(FsOp::Create), 1);
        assert_eq!(fs.calls(FsOp::SyncDir), 0);
    }

    /// A short write lands part of the buffer and then fails, as
    /// running out of space mid-block would.
    #[test]
    fn a_short_write_tears_the_buffer() {
        let (inner, dir) = scratch_fs();
        let fs = FaultFs::new(inner, FsOp::Write, 1, FaultKind::ShortWrite);
        let mut file = fs.create(&dir.join("torn")).unwrap();
        let err = file.write_all(b"0123456789").unwrap_err();
        assert_eq!(err.raw_os_error(), Some(libc::EIO));
        drop(file);
        let len = fs.metadata(&dir.join("torn")).unwrap().unwrap().len();
        assert_eq!(len, 5, "about half the buffer was written");
    }

    /// `NoSpace` is `ENOSPC`, and everything but the chosen call
    /// passes through untouched.
    #[test]
    fn no_space_is_enospc_and_the_rest_passes_through() {
        let (inner, dir) = scratch_fs();
        let fs = FaultFs::new(inner.clone(), FsOp::Rename, 1, FaultKind::NoSpace);
        let file = dir.join("f");
        let mut write = fs.create(&file).unwrap();
        write.write_all(b"kept").unwrap();
        write.sync_all().unwrap();
        drop(write);
        assert_eq!(
            fs.rename(&file, &dir.join("g")).unwrap_err().raw_os_error(),
            Some(libc::ENOSPC)
        );
        fs.sync_dir(&dir).unwrap();
        // The pass-through rename reaches the wrapped fs.
        fs.rename(&file, &dir.join("g")).unwrap();
        assert!(inner.metadata(&dir.join("g")).unwrap().is_some());
    }
}
