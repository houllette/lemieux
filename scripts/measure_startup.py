#!/usr/bin/env python3
"""Measure an installed lmx on a private Unix PTY without submitting a prompt.

Run e.g. python3 scripts/measure_startup.py ~/.local/bin/lmx --runs 6.
JSON lines contain invocation-relative monotonic milliseconds. Run a second
time with --silent-terminal to include keyboard negotiation timeouts.
"""
import argparse
import errno
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import math
import multiprocessing
import os
from pathlib import Path
import select
import signal
import statistics
import tempfile
import time

MODEL = "gpt-6.2-sol"
# One distinctive printable key. A responsive composer can repaint between
# every keystroke, interleaving a longer probe with cursor and style escapes.
DRAFT = "Ж".encode("utf-8")
NS_PER_MS = 1_000_000


def metadata(channel, delay_seconds):
    """Keep the mock in a separate process so a slow GET cannot delay the timer."""
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_GET(self):
            models = self.path.endswith("/models")
            if models:
                channel.send(time.monotonic_ns())
                time.sleep(delay_seconds)
            data = {"data": [{"id": MODEL, "object": "model", "context_length": 262144,
                              "supports_tools": True, "supports_reasoning": True,
                              "supports_streaming": True}]} if models else {"models": []}
            body = json.dumps(data).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            channel.send("unexpected inference request")
            self.send_error(405)

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        channel.send(f"http://127.0.0.1:{server.server_port}/v1")
        server.serve_forever()


def settings(profile, url):
    provider, model = ("openai", "gpt-4o-mini") if profile == "direct" else ("codex_pooler", MODEL)
    options = {"base_url": url, "api_key": "loopback-fixture"}
    if profile == "xhigh":
        options["effort"] = "xhigh"
    return {"model": f"{provider}:{model}", "providers": {provider: options}}


def populate(directory, cwd, count):
    """New store on each launch. Leave its optional summary index absent."""
    directory.mkdir()
    for number in range(count):
        sid = f"01M{number:023d}"
        rows = [
            ("session", {"cwd": str(cwd), "model": "test:fixture"}),
            ("user", {"text": "Inspect the example"}),
            ("assistant", {"content": [{"type": "text", "text": "x" * 65536}]}),
        ]
        with (directory / (sid + ".jsonl")).open("w") as file:
            for seq, (kind, payload) in enumerate(rows):
                entry = dict(v=2, seq=seq, type=kind, at="2026-01-01T00:00:00Z",
                             id=f"01M{number:022d}{seq}", meta={}, payload=payload, usage=None,
                             parent_id=None if seq == 0 else f"01M{number:022d}{seq - 1}")
                print(json.dumps(entry), file=file)


def record_trace(data, now, times, vm):
    for line in data.splitlines():
        parts = line.split()
        if parts[:1] != [b"lmx-startup"] or len(parts) not in (2, 3):
            continue
        phase = parts[1].decode("ascii")
        times.setdefault(phase, now)
        if len(parts) == 3:
            vm.setdefault(phase, int(parts[2]))


def terminal(data, now, master, times, silent):
    if b"Starting lmx..." in data:
        times.setdefault("feedback", now)
    if b"\x1b[?1049h" in data:
        times.setdefault("alternate", now)
    if b"\x1b[HStarting lmx..." in data:
        times.setdefault("alternate_feedback", now)
    if b"\x1b]11;?" in data and "palette" not in times:
        times["palette"] = now
        if not silent:
            os.write(master, b"\x1b]11;rgb:0000/0000/0000\x07\x1b[?1;2c")
    if b"\x1b[?u" in data and "keyboard" not in times:
        times["keyboard"] = now
        if not silent:
            os.write(master, b"\x1b[?15u\x1b[?1;2c")
    if b"Preparing session" in data and "loading" not in times:
        times["loading"] = now
        times.setdefault("feedback", now)
        # A type-ahead probe with no Enter. It cannot become a submitted turn.
        os.write(master, DRAFT)
    if b"state=idle:app=lemieux" in data:
        times.setdefault("idle", now)
    if "loading" in times and DRAFT in data:
        times.setdefault("composer", now)


def observe(master, trace, silent):
    times, vm, tail, partial = {}, {}, b"", b""
    deadline = time.monotonic() + 25
    while time.monotonic() < deadline:
        available, _, _ = select.select([trace, master], [], [], 1)
        for fd in available:
            try:
                chunk = os.read(fd, 65536)
            except OSError as exc:
                raise RuntimeError("terminal closed before the composer became ready") from exc
            now = time.monotonic_ns()
            if not chunk:
                raise RuntimeError(f"unexpected end of startup after {list(times)}")
            if fd == trace:
                lines, _, partial = (partial + chunk).rpartition(b"\n")
                record_trace(lines, now, times, vm)
            else:
                data = tail + chunk
                terminal(data, now, master, times, silent)
                tail = data[-128:]
        if "composer" in times and "idle" in times:
            return times, vm
    missing = ", ".join(key for key in ("composer", "idle") if key not in times)
    raise TimeoutError(f"startup timed out waiting for {missing} after {list(times)}")


def shutdown(pid, master):
    # Also reap a broken or hung fixture. Never press Enter, even on failure.
    for sig in (None, signal.SIGTERM, signal.SIGKILL):
        try:
            if sig is None:
                os.write(master, b"\x03\x03")
            else:
                os.kill(pid, sig)
        except OSError as exc:
            if exc.errno not in (errno.EIO, errno.ESRCH):
                raise
        limit = time.monotonic() + 4
        while time.monotonic() < limit:
            done, status = os.waitpid(pid, os.WNOHANG)
            if done:
                return os.waitstatus_to_exitcode(status)
            if select.select([master], [], [], 0.05)[0]:
                try:
                    os.read(master, 65536)
                except OSError:
                    pass
    raise TimeoutError("could not reap launcher")


def run(exe, env, cwd, silent, channel):
    import fcntl
    import pty
    import struct
    import termios

    read_fd, write_fd = os.pipe()
    started = time.monotonic_ns()
    pid, master = pty.fork()
    if pid == 0:
        try:
            os.dup2(write_fd, 2)
            os.chdir(cwd)
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 34, 125, 0, 0))
            os.execve(exe, [exe], env)
        finally:
            os._exit(127)
    os.close(write_fd)
    try:
        times, vm = observe(master, read_fd, silent)
    finally:
        try:
            status = shutdown(pid, master)
        finally:
            os.close(master)
            os.close(read_fd)
    if status:
        raise RuntimeError(f"launcher exited with status {status}")
    while channel.poll():
        event = channel.recv()
        if not isinstance(event, int):
            raise RuntimeError(event)
        times.setdefault("metadata", event)
    if "launcher" in times:
        # Anchor the VM clock to the first application marker. A single pipe
        # read may deliver several lines, so use the internal deltas for them.
        if vm["preparation"] < vm["first_frame"]:
            raise RuntimeError("session preparation ran before the first frame")
        if "alternate_feedback" not in times or times["feedback"] > times["alternate"]:
            raise RuntimeError("missing feedback before the loading frame")
        origin = times["application"] - vm["application"] * 1000
        times["vm_start_estimate"] = origin
        times.update({k: origin + v * 1000 for k, v in vm.items()})
    return {key: round((value - started) / NS_PER_MS, 3) for key, value in times.items()}


def benchmark(args, root, url, channel):
    state = root / ".lmx"
    state.mkdir(mode=0o700)
    cwd = root / "workspace"
    cwd.mkdir()
    # Do not inherit the operator's provider credentials, home or lmx settings.
    env = dict(HOME=str(root), LMX_HOME=str(state), PATH=os.environ["PATH"],
               TERM="xterm-256color", LANG="en_US.UTF-8", TMPDIR=str(root),
               LMX_STARTUP_TRACE="1", LMX_CHECK_UPDATES="0", LMX_AUTO_UPDATE="0",
               OLLAMA_HOST=url.removesuffix("/v1"))
    if args.interactive:
        env["RELEASE_MODE"] = "interactive"
    profiles = ["xhigh", "default", "direct"]
    samples = {profile: [] for profile in profiles}
    for index in range(args.runs):
        for profile in profiles:
            config = state / "config.json"
            config.write_text(json.dumps(settings(profile, url)))
            config.chmod(0o600)
            with tempfile.TemporaryDirectory(dir=root) as temp:
                store = Path(temp) / "sessions"
                populate(store, cwd, args.history)
                env["LMX_SESSIONS_DIR"] = str(store)
                elapsed = run(args.binary.resolve(), env, cwd, args.silent_terminal, channel)
            print(json.dumps(dict(run=index + 1, profile=profile, ms=elapsed)), flush=True)
            samples[profile].append(elapsed)
        profiles.reverse()
    for profile, runs in samples.items():
        totals = {}
        for key in sorted(set.intersection(*(set(row) for row in runs))):
            values = sorted(row[key] for row in runs)
            totals[key] = {"median": round(statistics.median(values), 3),
                           "p95": values[math.ceil(len(values) * 0.95) - 1]}
        print(json.dumps(dict(profile=profile, runs=len(runs), summary_ms=totals)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--runs", type=int, default=4, help="launches per profile")
    parser.add_argument("--history", type=int, default=0, help="synthetic 64 KiB transcripts")
    parser.add_argument("--delay-ms", type=int, default=0, help="loopback metadata delay")
    parser.add_argument("--silent-terminal", action="store_true", help="ignore terminal queries")
    parser.add_argument("--interactive", action="store_true", help="diagnostic lazy OTP loading")
    args = parser.parse_args()
    if os.name != "posix" or not args.binary.is_file() or not os.access(args.binary, os.X_OK):
        parser.error("requires an executable Unix lmx release")
    if args.runs < 1 or args.delay_ms < 0 or not 0 <= args.history <= 1000:
        parser.error("use positive runs, a nonnegative delay and 0–1000 history entries")
    context = multiprocessing.get_context("spawn")
    receiver, sender = context.Pipe(duplex=False)
    server = context.Process(target=metadata, args=(sender, args.delay_ms / 1000), daemon=True)
    server.start()
    sender.close()
    try:
        with tempfile.TemporaryDirectory(prefix="lmx-startup-") as temp:
            benchmark(args, Path(temp), receiver.recv(), receiver)
    finally:
        server.terminate()
        server.join()
        receiver.close()


if __name__ == "__main__":
    main()
