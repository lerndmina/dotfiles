#!/usr/bin/env python3
"""Plasma job-view progress for Zipline uploads.

Usage: upload-progress.py UPLOADER_PID < events

Holds one org.kde.JobViewServerV2 job open for the length of an upload, so it
shows up like a Dolphin file transfer. zipline.sh writes one event per line:

    start <total_bytes> <label>   begin; label is a file name or "3 files"
    file <name>                   file now being sent (multi-file runs)
    state <text>                  "Sending request", "Uploading chunk 2/7", ...
    bytes <sent>                  cumulative bytes sent
    done <url>                    success
    fail <message>                failure
    cancelled                     the uploader stopped after a cancel

The job only appears once the upload has run for SHOW_DELAY_MS, so quick
uploads never flash a progress popup. Clicking cancel sends SIGUSR1 to
UPLOADER_PID.

Exit status: 0 if a job was shown (it carries the final state, so the caller
should not send its own notification), 3 if no job was ever shown.
"""

import os
import signal
import sys
import time

import dbus
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

SHOW_DELAY_MS = int(os.environ.get("UPLOAD_PROGRESS_DELAY_MS", "1000"))
DESKTOP_ENTRY = "net.local.zipline-upload"
CAP_KILLABLE = 1
ERR_KILLED = 1  # KJob::KilledJobError: Plasma dismisses the job quietly
ERR_FAILED = 100  # KJob::UserDefinedError

EXIT_SHOWN = 0
EXIT_NOT_SHOWN = 3


class Progress:
    def __init__(self, uploader_pid):
        self.uploader_pid = uploader_pid
        self.loop = GLib.MainLoop()
        self.bus = None
        self.v2 = None
        self.v3 = None
        self.shown = False
        self.finished = False
        self.exit_code = EXIT_NOT_SHOWN
        self.buffer = b""

        self.total = 0
        self.sent = 0
        self.label = ""
        self.file = ""
        self.state = "Sending request"
        self.speed = 0
        self.speed_mark = (time.monotonic(), 0)

    # --- job view -----------------------------------------------------------

    def show(self):
        if self.finished or self.shown:
            return False
        try:
            self.bus = dbus.SessionBus()
            server = dbus.Interface(
                self.bus.get_object("org.kde.JobViewServer", "/JobViewServer"),
                "org.kde.JobViewServerV2",
            )
            path = server.requestView(
                DESKTOP_ENTRY, CAP_KILLABLE, dbus.Dictionary({}, signature="sv")
            )
            view = self.bus.get_object("org.kde.JobViewServer", path)
            self.v2 = dbus.Interface(view, "org.kde.JobViewV2")
            self.v3 = dbus.Interface(view, "org.kde.JobViewV3")
            self.v3.connect_to_signal("cancelRequested", self.on_cancel)
        except dbus.DBusException as exc:
            print(f"upload-progress: no job view: {exc}", file=sys.stderr)
            return False

        self.shown = True
        self.exit_code = EXIT_SHOWN
        self.v3.update(
            dbus.Dictionary({"title": "Uploading to Zipline"}, signature="sv"),
            ignore_reply=True,
        )
        self.push_file()
        self.push_state()
        self.push_bytes()
        return False

    def heading(self):
        # Plasma shows speed only under Details; keep it in the heading too.
        if self.speed > 0 and "Uploading" in self.state:
            return f"{self.state} · {self.speed / 1_000_000:.1f} MB/s"
        return self.state

    def push_state(self):
        if self.shown:
            self.v2.setInfoMessage(self.heading(), ignore_reply=True)

    def push_file(self):
        if self.shown and (self.file or self.label):
            self.v2.setDescriptionField(
                dbus.UInt32(0), "File", self.file or self.label, ignore_reply=True
            )

    def push_bytes(self):
        if not self.shown:
            return
        if self.total > 0:
            self.v2.setTotalAmount(dbus.UInt64(self.total), "bytes", ignore_reply=True)
            self.v2.setProcessedAmount(
                dbus.UInt64(min(self.sent, self.total)), "bytes", ignore_reply=True
            )
            percent = min(100, self.sent * 100 // self.total)
            self.v2.setPercent(dbus.UInt32(percent), ignore_reply=True)

        now = time.monotonic()
        mark_time, mark_bytes = self.speed_mark
        if now - mark_time >= 1.0:
            self.speed = max(0, int((self.sent - mark_bytes) / (now - mark_time)))
            self.v2.setSpeed(dbus.UInt64(self.speed), ignore_reply=True)
            self.speed_mark = (now, self.sent)
            self.push_state()

    def on_cancel(self):
        self.state = "Cancelling"
        self.push_state()
        try:
            os.kill(self.uploader_pid, signal.SIGUSR1)
        except ProcessLookupError:
            self.finish(ERR_KILLED, "Upload cancelled")

    def finish(self, error_code, message):
        if self.finished:
            return
        self.finished = True
        if self.shown:
            self.v3.terminate(
                dbus.UInt32(error_code),
                message,
                dbus.Dictionary({}, signature="sv"),
                ignore_reply=True,
            )
            self.bus.flush()
        self.loop.quit()

    # --- events -------------------------------------------------------------

    def handle(self, line):
        command, _, rest = line.partition(" ")
        if command == "start":
            total, _, label = rest.partition(" ")
            self.total = int(total or 0)
            self.label = label
            self.speed_mark = (time.monotonic(), 0)
            GLib.timeout_add(SHOW_DELAY_MS, self.show)
        elif command == "file":
            self.file = rest
            self.push_file()
        elif command == "state":
            self.state = rest
            self.push_state()
        elif command == "bytes":
            self.sent = int(rest or 0)
            self.push_bytes()
        elif command == "done":
            self.sent = self.total
            self.state = "Upload completed"
            self.push_bytes()
            self.push_state()
            if self.shown and rest:
                self.v2.setDescriptionField(
                    dbus.UInt32(1), "URL", rest, ignore_reply=True
                )
                # Makes the finished notification show the URL as a link.
                self.v2.setDestUrl(rest, ignore_reply=True)
            self.finish(0, "")
        elif command == "fail":
            self.state = "Upload failed"
            self.push_state()
            self.finish(ERR_FAILED, rest or "Upload failed")
        elif command == "cancelled":
            self.finish(ERR_KILLED, "Upload cancelled")

    def on_stdin(self, fd, condition):
        data = b""
        if condition & GLib.IO_IN:
            data = os.read(fd, 65536)
        if data:
            self.buffer += data
            while b"\n" in self.buffer:
                raw, self.buffer = self.buffer.split(b"\n", 1)
                try:
                    self.handle(raw.decode("utf-8", "replace").strip())
                except ValueError as exc:
                    print(f"upload-progress: bad event {raw!r}: {exc}", file=sys.stderr)
                if self.finished:
                    return False
            return True
        # EOF with no final event: the uploader died. Never leave a stuck job.
        self.state = "Upload failed"
        self.push_state()
        self.finish(ERR_FAILED, "Upload stopped unexpectedly")
        return False

    def run(self):
        GLib.io_add_watch(
            sys.stdin.fileno(), GLib.IO_IN | GLib.IO_HUP | GLib.IO_ERR, self.on_stdin
        )
        self.loop.run()
        return self.exit_code


def main():
    if len(sys.argv) != 2 or not sys.argv[1].isdigit():
        print(__doc__, file=sys.stderr)
        return 2
    DBusGMainLoop(set_as_default=True)
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    return Progress(int(sys.argv[1])).run()


if __name__ == "__main__":
    sys.exit(main())
