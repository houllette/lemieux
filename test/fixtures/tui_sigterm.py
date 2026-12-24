"""Open a terminal UI on a pseudo-terminal, send its VM SIGTERM once it is up,
and report what the terminal received.

    python3 tui_sigterm.py OPEN_SECONDS MARKER [--keys | --log] COMMAND [ARG...]

COMMAND runs as the pseudo-terminal's session leader, in this process's
environment and working directory, and must become the VM itself (`mix`
execs `elixir`, which execs `erl`, which execs the emulator), so that the
signal goes to the VM and not to a wrapper that would forward it. Once
MARKER has been drawn the VM gets SIGTERM and has twenty seconds to exit.
With --log, request a log line after the prompt appears and wait for its
acknowledgment before signaling. The --keys probe exits on its own.

Prints one JSON object with `opened` (whether MARKER was drawn), `logged`
(whether the log probe acknowledged the request), `seconds` (from
the signal to the VM's exit; null if it did not exit), `status` (the exit
status, or minus the signal that ended it), `stopped_at` (where in `output`
the signal was sent, in bytes) and `output` (every byte the terminal
received, in Base64). A VM still running at the end is killed.
"""
import base64
import fcntl
import json
import os
import pty
import select
import signal
import struct
import sys
import termios
import time

open_seconds = float(sys.argv[1])
marker = sys.argv[2].encode()
command = sys.argv[3:]
keys = command[0] == "--keys"
log = command[0] == "--log"
if keys or log:
    command = command[1:]

pid, fd = pty.fork()
if pid == 0:
    os.execvp(command[0], command)

fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
output = bytearray()
status = None
keyboard_query_answered = False


def drain(seconds):
    """Reads what the terminal received for up to SECONDS; False once it is closed."""
    global keyboard_query_answered
    if not select.select([fd], [], [], seconds)[0]:
        return True
    try:
        data = os.read(fd, 65536)
    except OSError:
        return False
    output.extend(data)
    if not keyboard_query_answered and b"\x1b[?u\x1b[c" in output:
        os.write(fd, b"\x1b[?15u\x1b[?1;2c")
        keyboard_query_answered = True
    return bool(data)


def exited():
    global status
    if status is None:
        done, code = os.waitpid(pid, os.WNOHANG)
        if done == pid:
            # os.waitstatus_to_exitcode/1, which Python 3.8 lacks.
            status = os.WEXITSTATUS(code) if os.WIFEXITED(code) else -os.WTERMSIG(code)
    return status is not None


def until(check, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if check():
            return True
        if not drain(0.05):
            time.sleep(0.05)
    return check()


logged = False
seconds = None
stopped_at = len(output)

try:
    opened = until(lambda: marker in output or exited(), open_seconds) and marker in output
    if opened and keys:
        if keyboard_query_answered and not exited():
            os.write(fd, b"first\x1b[13;2:1u\x1b[13;1:3usecond")
        # This probe stops its own screen. SIGTERM could hide a failed exit
        # or race a child already reaped by waitpid.
        until(exited, 20)
    elif opened and not exited():
        if log:
            request = os.path.join(os.environ["HOME"], "log-request")
            with open(request, "x"):
                pass
            until(lambda: not os.path.exists(request) or exited(), 5)
            logged = not os.path.exists(request)

        # The signal handler is installed during boot. The ready prompt
        # appears after the session starts.
        stopped_at = len(output)
        signalled = time.monotonic()
        if not exited():
            os.kill(pid, signal.SIGTERM)
            if until(exited, 20):
                seconds = time.monotonic() - signalled

    # A reaped child can only have buffered output left in the PTY.
    if exited():
        while select.select([fd], [], [], 0)[0] and drain(0):
            pass
finally:
    if not exited():
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
    os.close(fd)

print(json.dumps({
    "opened": opened,
    "logged": logged,
    "seconds": seconds,
    "status": status,
    "stopped_at": stopped_at,
    "output": base64.b64encode(bytes(output)).decode("ascii"),
}))
