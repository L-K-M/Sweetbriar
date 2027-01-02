"""Private external-editor copies survive only until the next successful cleanup."""
from contextlib import ExitStack, contextmanager
import fcntl
import os
from pathlib import Path
import shutil
import stat
import tempfile

from gi.repository import GLib


@contextmanager
def directory_lock(path):
    descriptor = os.open(path, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY)
    try:
        info = os.fstat(descriptor)
        if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
            raise PermissionError("External edits require a private directory")
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(descriptor)


def staging():
    path = Path(GLib.get_user_runtime_dir()) / "ch.lkmc.Sweetbriar-edits"
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    return path


class WorkingCopy:
    def __init__(self, body, suffix, root=None):
        root = root or staging()
        # Another instance cannot sweep the directory between creation and lock.
        with directory_lock(root):
            self.folder = Path(tempfile.mkdtemp(prefix="draft-", dir=root))
            self.lock = ExitStack()
            self.lock.enter_context(directory_lock(self.folder))
        self.path = self.folder / ("Message" + suffix)
        try:
            fd = os.open(self.path, os.O_CREAT | os.O_WRONLY | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as stream:
                stream.write(body)
        except Exception:
            self.cleanup()
            raise

    def cleanup(self):
        try:
            shutil.rmtree(self.folder)
        finally:
            self.lock.close()


def sweep(root=None):
    """Never read bodies, follow symlinks or delete a live session's files."""
    root = root or staging()
    problem = None
    with directory_lock(root):
        for folder in root.iterdir():
            if not folder.name.startswith("draft-") or folder.is_symlink() or not folder.is_dir():
                continue
            try:
                with directory_lock(folder):
                    shutil.rmtree(folder)
            except (BlockingIOError, FileNotFoundError):
                continue
            except OSError as error:
                problem = error
    if problem:
        raise problem
