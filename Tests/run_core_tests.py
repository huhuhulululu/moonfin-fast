#!/usr/bin/env python3
"""Start the local mock server on a free port, run `swift test`, and clean up by PID."""

import os
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def wait_for_server(port: int, proc: subprocess.Popen, timeout: float = 15.0) -> None:
    url = f"http://127.0.0.1:{port}/System/Info/Public"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"mock server exited early with code {proc.returncode}")
        try:
            with urllib.request.urlopen(url, timeout=1.0) as resp:
                if resp.status == 200:
                    return
        except (urllib.error.URLError, OSError):
            time.sleep(0.1)
    raise RuntimeError(f"mock server on 127.0.0.1:{port} did not respond within {timeout}s")


def stop_pid(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    pid = proc.pid
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        proc.wait(timeout=5.0)
        return
    except subprocess.TimeoutExpired:
        pass
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    try:
        proc.wait(timeout=5.0)
    except subprocess.TimeoutExpired:
        pass


def main() -> int:
    tests_dir = Path(__file__).resolve().parent
    repo_root = tests_dir.parent
    mock_script = tests_dir / "mock_jellyfin.py"
    port = find_free_port()

    log_fd, log_path = tempfile.mkstemp(prefix="vele_mock_", suffix=".log")
    os.close(log_fd)

    server_env = os.environ.copy()
    server_env["MOCK_LOG"] = log_path
    proc = subprocess.Popen(
        [sys.executable, str(mock_script), str(port)],
        cwd=str(repo_root),
        env=server_env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )

    try:
        wait_for_server(port, proc)
        test_env = os.environ.copy()
        test_env["VELE_MOCK_PORT"] = str(port)
        cmd = ["swift", "test", *sys.argv[1:]]
        result = subprocess.run(cmd, cwd=str(repo_root), env=test_env)
        return result.returncode
    finally:
        stop_pid(proc)
        if proc.stderr is not None:
            proc.stderr.close()
        try:
            os.unlink(log_path)
        except OSError:
            pass


if __name__ == "__main__":
    sys.exit(main())
