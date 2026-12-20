#!/usr/bin/env python3
"""Start the local mock server on a free port, run `swift test`, and clean up by PID."""

import http.client
import os
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def wait_for_server(
    port: int, proc: subprocess.Popen, timeout: float = 15.0, *, cancelled=lambda: False
) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if cancelled():
            return
        if proc.poll() is not None:
            raise RuntimeError(f"mock server exited early with code {proc.returncode}")
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
        try:
            connection.request("GET", "/System/Info/Public")
            with connection.getresponse() as resp:
                if resp.status == 200:
                    return
        except (http.client.HTTPException, OSError):
            pass
        finally:
            connection.close()
        time.sleep(0.1)
    raise RuntimeError(f"mock server did not respond within {timeout}s")


def stop_pid(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=5.0)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def main() -> int:
    tests_dir = Path(__file__).resolve().parent
    repo_root = tests_dir.parent
    port = find_free_port()
    cancellation = None

    # Raising from a signal handler can interrupt Popen before we own the PID.
    def cancel(signum, frame):
        nonlocal cancellation
        cancellation = signum

    signal.signal(signal.SIGTERM, cancel)
    signal.signal(signal.SIGINT, cancel)

    server = subprocess.Popen([sys.executable, tests_dir / "mock_jellyfin.py", str(port)], cwd=repo_root)
    try:
        wait_for_server(port, server, cancelled=lambda: cancellation is not None)
        if cancellation:
            return 128 + cancellation
        tests = subprocess.Popen(
            ["swift", "test", *sys.argv[1:]], cwd=repo_root,
            env=dict(os.environ, VELE_MOCK_PORT=str(port)),
        )
        try:
            while not cancellation and tests.poll() is None:
                time.sleep(0.05)
            return 128 + cancellation if cancellation else tests.returncode
        finally:
            stop_pid(tests)
    finally:
        stop_pid(server)


if __name__ == "__main__":
    sys.exit(main())
