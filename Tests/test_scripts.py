import http.client
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import uuid

from run_core_tests import find_free_port, wait_for_server


TESTS = Path(__file__).resolve().parent


class ScriptTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.env = dict(os.environ, PATH=f"{self.root}{os.pathsep}{os.environ['PATH']}")

    def stub_swift(self, script):
        swift = self.root / "swift"
        swift.write_text("#!/bin/sh\nset -eu\n" + script)
        swift.chmod(0o755)

    def test_mock_discards_authorization_and_query(self):
        log = self.root / "requests.log"
        port = find_free_port()
        with subprocess.Popen(
            [sys.executable, TESTS / "mock_jellyfin.py", str(port)],
            env=dict(self.env, MOCK_LOG=str(log)),
        ) as server:
            try:
                wait_for_server(port, server)
                connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
                self.addCleanup(connection.close)
                marker = uuid.uuid4().hex
                connection.request(
                    "GET", f"/System/Info/Public?query={marker}",
                    headers={"Authorization": f'DeviceId="fixture-{marker}"'},
                )
                with connection.getresponse() as response:
                    self.assertEqual(response.status, 200)
                    response.read()
                connection.request(
                    "GET", "/System/Info/Public",
                    headers={"Authorization": f'DeviceId="{marker}"'},
                )
                with connection.getresponse() as response:
                    self.assertEqual(response.status, 403)
                self.assertFalse(log.exists() and marker in log.read_text())
            finally:
                server.terminate()

    def test_runner_cleans_up_on_exit_and_cancellation(self):
        self.stub_swift('''
            echo "$VELE_MOCK_PORT" > "$TMPDIR/port.tmp"
            mv "$TMPDIR/port.tmp" "$TMPDIR/port"
            if [ "$1" = test ] && [ "$2" = wait ]; then exec sleep 30; fi
            exit 37
        ''')
        for cancellation in (signal.SIGTERM, signal.SIGINT, None):
            with self.subTest(cancellation=cancellation):
                self.check_runner(cancellation)

    def check_runner(self, cancellation):
        temp_dir = self.root / str(cancellation)
        temp_dir.mkdir()
        marker = temp_dir / "port"
        runner = subprocess.Popen(
            [sys.executable, TESTS / "run_core_tests.py", "wait" if cancellation else "exit"],
            start_new_session=True, env=dict(self.env, TMPDIR=str(temp_dir)),
        )
        try:
            deadline = time.monotonic() + 10
            while not marker.exists() and runner.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(marker.exists(), "test child did not start")
            port = int(marker.read_text())
            if cancellation:
                runner.send_signal(cancellation)
            status = runner.wait(timeout=10)
            with socket.socket() as probe:
                probe.settimeout(1)
                self.assertNotEqual(probe.connect_ex(("127.0.0.1", port)), 0, "mock is still listening")
            self.assertFalse(list(temp_dir.glob("vele_mock_*.log")))
            with self.assertRaises(ProcessLookupError, msg="child process is still running"):
                os.killpg(runner.pid, 0)
            self.assertEqual(status, 128 + cancellation if cancellation else 37)
        finally:
            # A failing runner may have left either child in this isolated group.
            try:
                os.killpg(runner.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            runner.wait(timeout=5)

    def test_bundle_uses_callers_directory_and_rejects_unsafe_outputs(self):
        project = self.root / "project"
        script = project / "scripts" / "bundle.sh"
        script.parent.mkdir(parents=True)
        shutil.copy2(TESTS.parent / "scripts" / "bundle.sh", script)
        caller = self.root / "caller directory"
        caller.mkdir()
        self.stub_swift('pwd\n')
        binary = project / "Vele"
        binary.touch(mode=0o755)

        def bundle(output):
            return subprocess.run(
                [script, "org.vele.app", output], cwd=caller, env=self.env,
                capture_output=True, timeout=10,
            ).returncode

        marker = project / "Test.app" / "marker"
        marker.parent.mkdir()
        marker.touch()
        self.assertEqual(bundle("Test.app"), 0)
        self.assertTrue(marker.exists(), "overwrote a different bundle")
        self.assertTrue((caller / "Test.app/Contents/MacOS/Vele").is_file())
        self.assertEqual(bundle(caller / "Test.app"), 0)
        self.assertTrue((caller / "Test.app/Contents/Info.plist").is_file())
        other = caller / "other"
        other.mkdir()
        link = caller / "Link.app"
        link.symlink_to(other, target_is_directory=True)
        regular = caller / "File.app"
        regular.touch()
        for invalid in (other, link, regular, caller / ".app", "Test.app/.."):
            with self.subTest(invalid=invalid):
                self.assertNotEqual(bundle(invalid), 0)
                self.assertTrue(other.is_dir() and link.is_symlink() and regular.is_file())

    def test_promote_gate_script(self):
        result = subprocess.run(
            ["bash", str(TESTS / "scripts" / "promote_gate_test.sh")],
            cwd=TESTS.parent,
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(
            result.returncode,
            0,
            msg=f"promote_gate_test.sh failed:\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )


if __name__ == "__main__":
    unittest.main()
