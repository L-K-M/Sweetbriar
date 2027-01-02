"""Simulate a delayed cancel and a failed status query on a known job."""
from unittest.mock import Mock

import ui
import sb_ffi as sb
from importer import Import


def check_import():
    win = ui.Adw.Window()
    win.core, win.run, win.error = Mock(), Mock(), Mock()
    panel = Import(win, "/test.eml")
    panel.started(Mock(job_id="test"))
    inventory = Mock(state=sb.ImportJobState.AWAITING_CONFIRMATION, sources=[], problems=[])
    panel.update(inventory)
    panel.stop()
    panel.submit()
    win.core.confirm_import.assert_not_called()
    panel.error(RuntimeError())
    assert not panel.dialog.get_can_close()
    assert panel.retry.get_visible() and panel.cancel.get_sensitive()
    panel.retry.emit("clicked")
    panel.update(inventory)
    assert panel.accept.get_visible()
    panel.submit()
    panel.stop()
    win.core.cancel_job.assert_called_once()
    panel.dialog.force_close()
    win.destroy()


if __name__ == "__main__":
    ui.Adw.init()
    check_import()
