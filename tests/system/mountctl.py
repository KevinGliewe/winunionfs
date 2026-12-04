r"""Start, stop and kill winunionfs.exe from a test, always by the PID that the test started.

The crash tests (crash_windows.py) and the random-kill test (random_kill.py) mount and kill the
union many times, so they start the program themselves instead of through tools\mount.ps1.

    m = Mount(exe, "T:", upper, [lowerA, lowerB], log_dir, extra=["--test-crash-at", "rename.after-move"])
    m.start()          # returns when the drive answers and the log says READY
    ...                # use m.root ("T:\\")
    m.kill()           # TerminateProcess on our own child (a hard kill)
    m.stop()           # winunionfs --stop PID, then a kill if it did not end

Standard library only.
"""
import os
import subprocess
import time

CREATE_NO_WINDOW = 0x08000000


class MountError(Exception):
    pass


class Mount:
    def __init__(self, exe, drive, upper, lowers, log_dir, extra=(), name="mount"):
        self.exe = exe
        self.drive = drive.rstrip("\\").upper()
        self.root = self.drive + "\\"
        self.upper = upper
        self.lowers = list(lowers)
        self.log_dir = log_dir
        self.extra = list(extra)
        self.name = name
        self.proc = None
        self.log = None
        self.starts = 0

    @property
    def pid(self):
        return self.proc.pid if self.proc else None

    def wait_drive_free(self, timeout=20.0):
        end = time.monotonic() + timeout
        while os.path.exists(self.root):
            if time.monotonic() > end:
                raise MountError(f"drive {self.drive} is still in use")
            time.sleep(0.02)

    def start(self, extra=None, timeout=30.0, wait=True):
        """Mounts; `extra` replaces the extra options for this start only. With wait=False it
        returns at once after the process started (random_kill.py kills it during the mount-time
        repair)."""
        if self.proc and self.proc.poll() is None:
            raise MountError("already running")
        self.wait_drive_free()
        self.starts += 1
        os.makedirs(self.log_dir, exist_ok=True)
        self.log = os.path.join(self.log_dir, f"{self.name}-{self.starts:04d}.log")
        args = [self.exe, "-m", self.drive, "--rw", self.upper]
        for low in self.lowers:
            args += ["--ro", low]
        args += ["--log", self.log] + list(self.extra if extra is None else extra)
        self.proc = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                     creationflags=CREATE_NO_WINDOW)
        if not wait:
            return self
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if self.proc.poll() is not None:
                raise MountError(f"winunionfs exited with code {self.proc.returncode} at start (log {self.log})")
            if os.path.exists(self.log) and os.path.isdir(self.root):
                with open(self.log, encoding="utf-8", errors="replace") as f:
                    if "READY" in f.read():
                        return self
            time.sleep(0.02)
        self.kill()
        raise MountError(f"the union did not become usable within {timeout} s (log {self.log})")

    def running(self):
        return self.proc is not None and self.proc.poll() is None

    def wait_exit(self, timeout=10.0):
        """Waits for the process to end; returns its exit code, or None when it still runs."""
        if not self.proc:
            return None
        try:
            return self.proc.wait(timeout)
        except subprocess.TimeoutExpired:
            return None

    def kill(self):
        """Hard kill (TerminateProcess) of the process this object started; waits for the drive."""
        if self.proc and self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait(30)
        self.wait_drive_free()

    def stop(self):
        """Clean stop through --stop PID; a hard kill when that does not work within 15 s."""
        if self.proc and self.proc.poll() is None:
            try:
                subprocess.run([self.exe, "--stop", str(self.proc.pid)], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=40, creationflags=CREATE_NO_WINDOW)
            except subprocess.TimeoutExpired:
                pass
            if self.wait_exit(15) is None:
                self.proc.kill()
                self.proc.wait(30)
        self.wait_drive_free()

    def log_text(self):
        try:
            with open(self.log, encoding="utf-8", errors="replace") as f:
                return f.read()
        except (OSError, TypeError):
            return ""

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.stop()
        return False
