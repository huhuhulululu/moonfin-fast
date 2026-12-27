import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
import zlib

from run_core_tests import find_free_port, wait_for_server


TESTS = Path(__file__).resolve().parent


def make_valid_png(width: int = 1, height: int = 1) -> bytes:
    def chunk(chunk_type: bytes, data: bytes) -> bytes:
        body = chunk_type + data
        crc = zlib.crc32(body) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + body + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    raw = b"".join(b"\x00" + (b"\x00\x80\xff\xff" * width) for _ in range(height))
    idat = zlib.compress(raw)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", idat)
        + chunk(b"IEND", b"")
    )


VALID_PNG_HEX = make_valid_png().hex()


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

    def test_accept_layout_and_binary_identity(self):
        app = self.root / "Next.app"
        binary = app / "Contents/MacOS/Vele"
        binary.parent.mkdir(parents=True)
        candidate = self.root / "candidate"
        candidate.write_text(f'''#!/usr/bin/env python3
import hashlib, json, os, pathlib, sys
assert sys.argv[1] == "--selftest" and sys.argv[3] == "--snapshot"
pathlib.Path(sys.argv[4]).write_bytes(bytes.fromhex("{VALID_PNG_HEX}"))
pathlib.Path(sys.argv[2]).write_text(json.dumps({{
    "pid": os.getpid(),
    "binarySha256": os.getenv("REPORT_SHA") or hashlib.sha256(pathlib.Path(__file__).read_bytes()).hexdigest(),
    "window": {{"visible": True}}, "home": {{"rows": [{{"failedImages": 0}}], "refreshFailures": []}}
}}))
''')
        candidate.chmod(0o755)
        shutil.copy(candidate, binary)
        run_accept = r'''
            function /usr/bin/log {
                local pid
                pid=$(python3 -c 'import json; print(json.load(open("selftest.json"))["pid"])')
                [[ "$*" == *"processID == $pid AND"* ]] || return 1
                printf '%s\n' '{"eventMessage":"Unable to simultaneously satisfy constraints"}'
            }
            function date {
                if [[ "$SWAP" == 1 ]]; then cp candidate "$VELE_NEXT_APP/Contents/MacOS/Vele"; fi
                command date "$@"
            }
            source "$1"
        '''
        cases = [
            (0, False, "", False),
            (1, False, "", True),
            (1, False, "0" * 64, False),
            (1, True, "", False),
        ]
        for limit, swap, report_sha, passed in cases:
            with self.subTest(limit=limit, swap=swap, report_sha=report_sha):
                if swap:
                    binary.write_text("#!/bin/sh\nexit 9\n")
                result = subprocess.run(
                    ["bash", "-c", run_accept, "bash", TESTS.parent / "scripts/accept.sh"],
                    cwd=self.root, capture_output=True, text=True, timeout=10,
                    env=dict(
                        PATH=self.env["PATH"], VELE_NEXT_APP=str(app), VELE_ACCEPT_DIR=str(self.root),
                        MAX_LAYOUT_CONFLICTS=str(limit), SWAP=str(int(swap)), REPORT_SHA=report_sha,
                    ),
                )
                self.assertEqual(result.returncode, int(not passed), result.stdout + result.stderr)
                report = json.loads((self.root / "accept-result.json").read_text())
                self.assertIs(report["pass"], passed)
                self.assertIn("conflicts=1", result.stdout)
                if passed:
                    self.assertEqual(report["binarySha256"], hashlib.sha256(candidate.read_bytes()).hexdigest())
                if swap or report_sha:
                    self.assertIn("FAIL binarySha256", result.stdout)

    def make_candidate_app(self, name: str, script_body: str, executable: bool = True) -> Path:
        app = self.root / name
        binary = app / "Contents/MacOS/Vele"
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.write_text(script_body)
        binary.chmod(0o755 if executable else 0o644)
        return app

    def run_accept_script(
        self,
        app: Path,
        accept_dir: Path,
        *,
        extra_env=None,
        timeout: float = 10.0,
        mock_log: bool = True,
    ):
        env = dict(
            PATH=self.env["PATH"],
            VELE_NEXT_APP=str(app),
            VELE_ACCEPT_DIR=str(accept_dir),
        )
        if extra_env:
            env.update(extra_env)
        if mock_log:
            runner = r'''
                function /usr/bin/log {
                    return 0
                }
                source "$1"
            '''
            cmd = ["bash", "-c", runner, "bash", str(TESTS.parent / "scripts/accept.sh")]
        else:
            cmd = ["bash", str(TESTS.parent / "scripts/accept.sh")]
        return subprocess.run(
            cmd,
            cwd=self.root,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
        )

    def test_accept_requires_snapshot_a1(self):
        app = self.make_candidate_app(
            "NoSnapshot.app",
            '''#!/usr/bin/env python3
import hashlib, json, os, pathlib, sys
assert sys.argv[1] == "--selftest" and sys.argv[3] == "--snapshot"
pathlib.Path(sys.argv[2]).write_text(json.dumps({
    "pid": os.getpid(),
    "binarySha256": hashlib.sha256(pathlib.Path(__file__).read_bytes()).hexdigest(),
    "window": {"visible": True, "width": 800, "height": 600},
    "home": {"rows": [{"failedImages": 0}]},
}))
''',
        )
        accept_dir = self.root / "accept-a1"
        accept_dir.mkdir()
        result = self.run_accept_script(app, accept_dir)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        report = json.loads((accept_dir / "accept-result.json").read_text())
        self.assertIs(report["pass"], False)

    def test_accept_rejects_empty_malformed_and_stale_snapshots_a2(self):
        valid_png = make_valid_png()
        corrupt_crc_png = bytearray(valid_png)
        corrupt_crc_png[-15] ^= 0xFF
        truncated_png = valid_png[:20]

        def selftest_snippet() -> str:
            return (
                'pathlib.Path(sys.argv[2]).write_text(json.dumps({'
                '"pid": os.getpid(), '
                '"binarySha256": hashlib.sha256(pathlib.Path(__file__).read_bytes()).hexdigest(), '
                '"window": {"visible": True, "width": 800, "height": 600}, '
                '"home": {"rows": [{"failedImages": 0}]}'
                '}))\n'
            )

        outside_png = self.root / "outside-fresh.png"
        outside_png.write_bytes(valid_png)

        cases = [
            (
                "empty",
                'pathlib.Path(sys.argv[4]).write_bytes(b"")\n',
                False,
            ),
            (
                "malformed_text",
                'pathlib.Path(sys.argv[4]).write_bytes(b"not a png image")\n',
                False,
            ),
            (
                "malformed_truncated",
                f'pathlib.Path(sys.argv[4]).write_bytes(bytes.fromhex("{truncated_png.hex()}"))\n',
                False,
            ),
            (
                "malformed_bad_crc",
                f'pathlib.Path(sys.argv[4]).write_bytes(bytes.fromhex("{bytes(corrupt_crc_png).hex()}"))\n',
                False,
            ),
            (
                "stale_leftover",
                "",
                True,
            ),
            (
                "stale_old_mtime",
                (
                    f'snap = pathlib.Path(sys.argv[4])\n'
                    f'snap.write_bytes(bytes.fromhex("{VALID_PNG_HEX}"))\n'
                    f'old = time.time() - 60\n'
                    f'os.utime(snap, (old, old))\n'
                ),
                False,
            ),
            (
                "symlink_snapshot",
                f'os.symlink({str(outside_png)!r}, sys.argv[4])\n',
                False,
            ),
        ]

        for name, snap_action, seed_prior in cases:
            with self.subTest(case=name):
                app = self.make_candidate_app(
                    f"A2-{name}.app",
                    "#!/usr/bin/env python3\n"
                    "import hashlib, json, os, pathlib, sys, time\n"
                    + snap_action
                    + selftest_snippet(),
                )
                accept_dir = self.root / f"accept-a2-{name}"
                accept_dir.mkdir()
                if seed_prior:
                    prior = accept_dir / "snapshot.png"
                    prior.write_bytes(valid_png)
                    old = time.time() - 60
                    os.utime(prior, (old, old))
                result = self.run_accept_script(app, accept_dir)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                report = json.loads((accept_dir / "accept-result.json").read_text())
                self.assertIs(report["pass"], False)
                self.assertTrue(outside_png.is_file())

    def test_accept_early_failure_and_owned_cleanup_a3(self):
        valid_png = make_valid_png()

        def seed_old_artifacts(accept_dir: Path):
            accept_dir.mkdir(parents=True, exist_ok=True)
            (accept_dir / "accept-result.json").write_text(
                json.dumps({"pass": True, "binarySha256": "a" * 64}) + "\n"
            )
            (accept_dir / "selftest.json").write_text(
                json.dumps({"pid": 1, "window": {"visible": True}}) + "\n"
            )
            (accept_dir / "snapshot.png").write_bytes(valid_png)
            keep = accept_dir / "keep.txt"
            keep.write_text("unrelated-owned-dir-file\n")
            return keep

        outside_dir = self.root / "outside-a3"
        outside_dir.mkdir()
        outside_keep = outside_dir / "protected.json"
        outside_keep.write_text('{"keep": true}\n')

        # 1. Missing binary with old artifacts present
        missing_app = self.root / "Missing.app"
        missing_app.mkdir()
        dir_missing = self.root / "accept-a3-missing"
        keep_missing = seed_old_artifacts(dir_missing)
        res_missing = self.run_accept_script(missing_app, dir_missing)
        self.assertNotEqual(res_missing.returncode, 0)
        res_file = dir_missing / "accept-result.json"
        self.assertTrue(
            not res_file.exists() or json.loads(res_file.read_text()).get("pass") is False,
            "stale pass must not remain after missing binary",
        )
        self.assertFalse((dir_missing / "snapshot.png").exists(), "stale snapshot must be removed")
        self.assertFalse((dir_missing / "selftest.json").exists(), "stale selftest must be removed")
        self.assertEqual(keep_missing.read_text(), "unrelated-owned-dir-file\n")
        self.assertEqual(outside_keep.read_text(), '{"keep": true}\n')

        # 2. Non-executable binary with old artifacts present
        nonexec_app = self.make_candidate_app(
            "NonExec.app", "#!/bin/sh\nexit 0\n", executable=False
        )
        dir_nonexec = self.root / "accept-a3-nonexec"
        keep_nonexec = seed_old_artifacts(dir_nonexec)
        res_nonexec = self.run_accept_script(nonexec_app, dir_nonexec)
        self.assertNotEqual(res_nonexec.returncode, 0)
        res_file = dir_nonexec / "accept-result.json"
        self.assertTrue(
            not res_file.exists() or json.loads(res_file.read_text()).get("pass") is False,
            "stale pass must not remain after non-executable binary",
        )
        self.assertFalse((dir_nonexec / "snapshot.png").exists(), "stale snapshot must be removed")
        self.assertFalse((dir_nonexec / "selftest.json").exists(), "stale selftest must be removed")
        self.assertEqual(keep_nonexec.read_text(), "unrelated-owned-dir-file\n")

        # 3. Output paths outside VELE_ACCEPT_DIR or through symlinks are never deleted or followed
        dir_escape = self.root / "accept-a3-escape"
        keep_escape = seed_old_artifacts(dir_escape)
        escape_link = dir_escape / "escape-dir"
        escape_link.symlink_to(outside_dir, target_is_directory=True)
        outside_snap = outside_dir / "protected.png"
        outside_snap.write_bytes(valid_png)

        for label, extra in (
            ("outside_result", {"VELE_ACCEPT_RESULT": str(outside_keep)}),
            ("outside_snapshot", {"VELE_SNAPSHOT_PNG": str(outside_snap)}),
            ("symlink_dir_snapshot", {"VELE_SNAPSHOT_PNG": str(escape_link / "protected.png")}),
        ):
            with self.subTest(escape=label):
                res = self.run_accept_script(missing_app, dir_escape, extra_env=extra)
                self.assertNotEqual(res.returncode, 0)
                self.assertEqual(outside_keep.read_text(), '{"keep": true}\n')
                self.assertEqual(outside_snap.read_bytes(), valid_png)
                self.assertEqual(keep_escape.read_text(), "unrelated-owned-dir-file\n")
                if label != "outside_result":
                    rfile = dir_escape / "accept-result.json"
                    self.assertTrue(
                        not rfile.exists() or json.loads(rfile.read_text()).get("pass") is False,
                        "stale owned pass must not remain",
                    )

        # 4. Symlinked VELE_ACCEPT_DIR itself is rejected without touching its target
        linked_accept_dir = self.root / "linked-accept-dir"
        linked_accept_dir.symlink_to(outside_dir, target_is_directory=True)
        outside_result = outside_dir / "accept-result.json"
        outside_result.write_text('{"pass": true}\n')
        res_linked = self.run_accept_script(missing_app, linked_accept_dir)
        self.assertNotEqual(res_linked.returncode, 0)
        self.assertEqual(outside_result.read_text(), '{"pass": true}\n')

    def test_accept_bounded_timeout_and_child_only_cleanup_a4(self):
        pid_file = self.root / "hanging-child.pid"
        app = self.make_candidate_app(
            "Hang.app",
            f'''#!/usr/bin/env python3
import os, pathlib, signal, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
pathlib.Path({str(pid_file)!r}).write_text(str(os.getpid()))
time.sleep(60)
''',
        )
        accept_dir = self.root / "accept-a4"
        accept_dir.mkdir()
        decoy = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
        try:
            start = time.monotonic()
            result = self.run_accept_script(
                app,
                accept_dir,
                extra_env={"SELFTEST_TIMEOUT": "1"},
                timeout=8.0,
            )
            elapsed = time.monotonic() - start
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertLess(elapsed, 6.0, f"timeout wait was not bounded: {elapsed:.2f}s")
            report = json.loads((accept_dir / "accept-result.json").read_text())
            self.assertIs(report["pass"], False)
            self.assertTrue(pid_file.is_file(), "hanging candidate did not start")
            child_pid = int(pid_file.read_text().strip())
            with self.assertRaises(ProcessLookupError, msg="timed-out candidate child is still running"):
                os.kill(child_pid, 0)
            self.assertIsNone(decoy.poll(), "unrelated sibling process was killed")
        finally:
            if pid_file.is_file():
                try:
                    os.kill(int(pid_file.read_text().strip()), signal.SIGKILL)
                except (ProcessLookupError, ValueError):
                    pass
            if decoy.poll() is None:
                decoy.terminate()
                try:
                    decoy.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    decoy.kill()
                    decoy.wait()

    def test_accept_valid_png_control_a5(self):
        app = self.make_candidate_app(
            "Valid.app",
            f'''#!/usr/bin/env python3
import hashlib, json, os, pathlib, sys
assert sys.argv[1] == "--selftest" and sys.argv[3] == "--snapshot"
pathlib.Path(sys.argv[4]).write_bytes(bytes.fromhex("{VALID_PNG_HEX}"))
pathlib.Path(sys.argv[2]).write_text(json.dumps({{
    "pid": os.getpid(),
    "binarySha256": hashlib.sha256(pathlib.Path(__file__).read_bytes()).hexdigest(),
    "window": {{"visible": True, "width": 800, "height": 600}},
    "home": {{"rows": [{{"failedImages": 0}}], "refreshFailures": []}},
}}))
''',
        )
        accept_dir = self.root / "accept-a5"
        accept_dir.mkdir()
        result = self.run_accept_script(app, accept_dir)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        report = json.loads((accept_dir / "accept-result.json").read_text())
        self.assertIs(report["pass"], True)
        expected_sha = hashlib.sha256((app / "Contents/MacOS/Vele").read_bytes()).hexdigest()
        self.assertEqual(report["binarySha256"], expected_sha)

    def test_accept_home_refresh_check(self):
        good_rows = [
            {
                "id": "latest-0",
                "items": 2,
                "realPosters": 2,
                "placeholders": 0,
                "failedImages": 0,
            }
        ]
        cases = [
            ("views_failure", {"rows": good_rows, "refreshFailures": ["views"]}, None, False),
            ("resume_failure", {"rows": good_rows, "refreshFailures": ["resume"]}, None, False),
            ("latest0_failure", {"rows": good_rows, "refreshFailures": ["latest-0"]}, None, False),
            ("empty_list", {"rows": good_rows, "refreshFailures": []}, None, True),
            ("missing_field", {"rows": good_rows}, None, False),
            ("null_field", {"rows": good_rows, "refreshFailures": None}, None, False),
            ("string_field", {"rows": good_rows, "refreshFailures": ""}, None, False),
            ("dict_field", {"rows": good_rows, "refreshFailures": {}}, None, False),
            ("int_field", {"rows": good_rows, "refreshFailures": 0}, None, False),
            (
                "refresh_failed_images_failed_1",
                {"rows": good_rows, "refreshFailures": ["latest-0"]},
                {"memory": 0, "disk": 0, "network": 2, "failed": 1, "placeholder": 0},
                False,
            ),
            (
                "refresh_ok_images_failed_1",
                {"rows": good_rows, "refreshFailures": []},
                {"memory": 0, "disk": 0, "network": 2, "failed": 1, "placeholder": 0},
                True,
            ),
        ]

        for name, home_payload, images_payload, expected_pass in cases:
            with self.subTest(case=name):
                home_json = json.dumps(home_payload)
                images_json = json.dumps(images_payload)
                app = self.make_candidate_app(
                    f"HomeRefresh-{name}.app",
                    f'''#!/usr/bin/env python3
import hashlib, json, os, pathlib, sys
assert sys.argv[1] == "--selftest" and sys.argv[3] == "--snapshot"
pathlib.Path(sys.argv[4]).write_bytes(bytes.fromhex("{VALID_PNG_HEX}"))
payload = {{
    "pid": os.getpid(),
    "binarySha256": hashlib.sha256(pathlib.Path(__file__).read_bytes()).hexdigest(),
    "window": {{"visible": True, "width": 800, "height": 600}},
    "home": json.loads({home_json!r}),
}}
images = json.loads({images_json!r})
if images is not None:
    payload["images"] = images
pathlib.Path(sys.argv[2]).write_text(json.dumps(payload))
''',
                )
                accept_dir = self.root / f"accept-home-refresh-{name}"
                accept_dir.mkdir()
                result = self.run_accept_script(app, accept_dir)
                self.assertEqual(
                    result.returncode,
                    0 if expected_pass else 1,
                    result.stdout + result.stderr,
                )
                report = json.loads((accept_dir / "accept-result.json").read_text())
                self.assertIs(report["pass"], expected_pass)
                home_checks = [c for c in report["checks"] if c["name"] == "home refresh"]
                self.assertEqual(len(home_checks), 1)
                self.assertIs(home_checks[0]["pass"], expected_pass)
                failed_img_checks = [c for c in report["checks"] if c["name"] == "failedImages <= 0"]
                self.assertEqual(len(failed_img_checks), 1)
                self.assertIs(failed_img_checks[0]["pass"], True)

    def test_promote_gate_script(self):
        backup = self.root / "ExistingBackup.app"
        backup.mkdir()
        marker = backup / "marker"
        marker.touch()
        result = subprocess.run(
            ["bash", str(TESTS / "scripts" / "promote_gate_test.sh")],
            cwd=TESTS.parent,
            env=dict(self.env, VELE_PREV_APP=str(backup)),
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertTrue(marker.is_file())
        self.assertEqual(
            result.returncode,
            0,
            msg=f"promote_gate_test.sh failed:\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )


if __name__ == "__main__":
    unittest.main()
