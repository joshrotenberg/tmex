"""Check a pane attach command in a private PTY and detach its client."""

import contextlib
import fcntl
import os
import pty
import signal
import struct
import subprocess
import sys
import termios
import time

tmux, socket, pane, command = sys.argv[1:]


def control(*args):
    return subprocess.check_output(
        [tmux, "-S", socket, "-f", "/dev/null", "-N", *args], text=True, timeout=3
    ).strip()


def drain(fd):
    with contextlib.suppress(OSError):
        os.read(fd, 65_536)


pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    os.execl("/bin/sh", "sh", "-c", "exec " + command)

try:
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    os.set_blocking(fd, False)
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        drain(fd)
        clients = control("list-clients", "-F", "#{client_pid} #{client_name} #{client_readonly}")
        matches = [line.split() for line in clients.splitlines() if line.startswith(f"{pid} ")]
        if matches:
            [(_, client, readonly)] = matches
            assert readonly == "1", readonly
            selected = control("display-message", "-p", "-c", client, "#{pane_id}")
            assert selected == pane, (selected, pane)
            control("detach-client", "-t", client)
            break
        time.sleep(0.03)
    else:
        raise AssertionError(f"No client attached to {pane}")

    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        drain(fd)
        stopped, status = os.waitpid(pid, os.WNOHANG)
        if stopped:
            assert os.waitstatus_to_exitcode(status) == 0, status
            break
        time.sleep(0.03)
    else:
        raise AssertionError("The client stayed attached")
finally:
    os.close(fd)
    with contextlib.suppress(ChildProcessError, ProcessLookupError):
        if os.waitpid(pid, os.WNOHANG)[0] == 0:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
