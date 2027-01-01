"""No-privilege regression fixture for TrafficHelper's embedded zsh lease."""

import json
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys
import tempfile
import textwrap
import unittest
from contextlib import contextmanager


MAC = Path(__file__).resolve().parents[1]
SOURCE = MAC / "Sources" / "TrafficHelper.swift"
MOCK = r'''#!__PYTHON__
import json
import os
from pathlib import Path
import sys

name = Path(sys.argv[0]).name
args = sys.argv[1:]
data = sys.stdin.read() if name == "pfctl" and args[-2:] == ["-f", "-"] else ""
with open(os.environ["MOCK_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps({"tool": name, "args": args, "stdin": data}) + "\n")

fail = os.environ.get("MOCK_FAIL_ON")
if name == "pfctl":
    if args == ["-s", "dummynet"]:
        print('dummynet-anchor "com.apple/*"')
    elif args == ["-E"]:
        print("Token: 42")
    elif "-f" in args and data and fail == "pf-install":
        sys.exit(1)
    elif "-f" in args and not data and fail == "pf-clear":
        sys.exit(1)
elif name == "dnctl":
    if args == ["pipe", "list"] and os.environ.get("MOCK_PIPE_CONFLICT") == "1":
        print("99999: 1.0Mbit/s 50 ms 0 0")
    elif len(args) == 3 and args[:2] == ["pipe", "list"]:
        print(f"{args[2]}: 1.5Mbit/s 50 ms 0 0")
elif name == "mkdir":
    try:
        os.mkdir(args[-1], int(args[1], 8))
    except OSError:
        sys.exit(1)
elif name == "rmdir":
    try:
        os.rmdir(args[-1])
    except OSError:
        sys.exit(1)
'''


class TemporaryLimitTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source = SOURCE.read_text(encoding="utf-8")
        match = re.search(r'static let limiter = #"""\n(.*?)\n\s*"""#', source, re.S)
        if not match:
            raise AssertionError("could not find the TrafficHelper limiter literal")
        cls.original = textwrap.dedent(match.group(1))

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="quant-limit-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.tools = self.root / "mocks"
        self.tools.mkdir()
        self.lock = self.root / "private runtime" / "lease"
        self.lock.parent.mkdir()
        self.log = self.root / "calls.jsonl"
        mock = MOCK.replace("__PYTHON__", sys.executable)
        for name in ("pfctl", "dnctl", "mkdir", "rmdir"):
            path = self.tools / name
            path.write_text(mock, encoding="utf-8")
            path.chmod(0o700)

    def script(self):
        # Never let this fixture run with privilege, even if a caller changes it.
        if os.geteuid() == 0:
            raise RuntimeError("this no-privilege fixture refuses to run as uid 0")
        script = self.original
        for real, mock in (
            ("/sbin/pfctl", self.tools / "pfctl"),
            ("/usr/sbin/dnctl", self.tools / "dnctl"),
            ("/bin/mkdir", self.tools / "mkdir"),
            ("/bin/rmdir", self.tools / "rmdir"),
        ):
            self.assertIn(real, script)
            script = script.replace(real, shlex.quote(str(mock)))
        old_lock = "/private/var/run/org.quant-community.mac.temporary-limit"
        self.assertIn(old_lock, script)
        script = script.replace(old_lock, shlex.quote(str(self.lock)))
        self.assertEqual(script.count("$EUID == 0"), 1)
        script = script.replace("$EUID == 0", f"$EUID == {os.geteuid()}")
        for forbidden in ("/sbin/", "/usr/sbin/", "/bin/", "/private/var/"):
            self.assertNotIn(forbidden, script)
        return script

    @contextmanager
    def running(self, mode, fail=None, pipe_conflict=False, protocol="once"):
        sock_path = self.root / "lease.sock"
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(sock_path))
        listener.listen(1)
        listener.settimeout(3)
        env = {
            "PATH": "/usr/bin:/bin",
            "LC_ALL": "C",
            "MOCK_LOG": str(self.log),
            "MOCK_FAIL_ON": fail or "",
            "MOCK_PIPE_CONFLICT": "1" if pipe_conflict else "",
        }
        process = subprocess.Popen(
            ["/bin/zsh", "-f", "-c", self.script(), "quant-limiter",
             str(sock_path), mode, "100000", "23456", "abcdef12", protocol],
            env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        connection, _ = listener.accept()
        connection.settimeout(3)
        try:
            yield connection, process
        finally:
            connection.close()
            if process.poll() is None:
                process.communicate(timeout=3)
            listener.close()
            sock_path.unlink(missing_ok=True)

    @staticmethod
    def send(connection, line, expect_ack=True):
        connection.sendall((line + "\n").encode())
        if not expect_ack:
            return None
        answer = b""
        while not answer.endswith(b"\n"):
            chunk = connection.recv(32)
            if not chunk:
                raise AssertionError("socket closed before the mock helper replied")
            answer += chunk
        return answer.decode().strip()

    def output(self, process):
        stdout, stderr = process.communicate(timeout=3)
        self.assertEqual(stderr, "")
        return stdout.strip()

    def calls(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_mac_scope_and_stop_clean_up_lease(self):
        with self.running("mac") as (connection, process):
            self.assertEqual(self.send(connection, "ALL"), "ok")
            self.send(connection, "STOP", expect_ack=False)
            self.assertEqual(self.output(process), "stopped")
        rules = [call["stdin"] for call in self.calls()
                 if call["tool"] == "pfctl" and "-f" in call["args"]]
        self.assertEqual(len(rules), 2)
        self.assertEqual(
            " ".join(rules[0].split()),
            "dummynet in quick on ! lo0 proto { tcp udp } from any to any pipe 23456",
        )
        self.assertNotIn("port {", rules[0])
        self.assertEqual(rules[1], "")
        self.assertTrue(any(c["tool"] == "dnctl" and "delete" in c["args"]
                            for c in self.calls()))
        self.assertTrue(any(c["tool"] == "pfctl" and "-X" in c["args"]
                            for c in self.calls()))
        self.assertFalse(self.lock.exists())

    def test_app_ports_and_empty_scope_never_install_mac_wide_rule(self):
        with self.running("app") as (connection, process):
            self.assertEqual(self.send(connection, "NONE"), "ok")
            self.assertEqual(self.calls(), [])
            self.assertEqual(self.send(connection, "80 443|5050"), "ok")
            self.assertEqual(self.send(connection, "|5050"), "ok")
            self.assertEqual(self.send(connection, "80|"), "ok")
            self.assertEqual(self.send(connection, "NONE"), "ok")
            self.send(connection, "STOP", expect_ack=False)
            self.assertEqual(self.output(process), "stopped")
        rules = [call["stdin"] for call in self.calls()
                 if call["tool"] == "pfctl" and "-f" in call["args"]]
        self.assertIn("proto tcp from any to any port { 80 443 }", rules[0])
        self.assertIn("proto udp from any to any port { 5050 }", rules[0])
        self.assertNotIn("proto tcp", rules[1])
        self.assertNotIn("proto udp", rules[2])
        self.assertEqual(rules[3:], [""])
        self.assertTrue(all(not rule or "port {" in rule for rule in rules))

    def test_session_can_pause_and_restart_with_new_scope_and_rate(self):
        with self.running("app", protocol="session") as (connection, process):
            self.assertEqual(self.calls(), [])
            self.assertEqual(self.send(connection, "NONE"), "ok")
            self.assertEqual(self.calls(), [])
            self.assertEqual(self.send(connection, "80|"), "ok")
            self.assertTrue(self.lock.exists())
            self.assertEqual(self.send(connection, "PAUSE"), "ok")
            self.assertFalse(self.lock.exists())

            calls_before_restart = len(self.calls())
            self.assertEqual(self.send(connection, "START mac 8000000"), "ok")
            self.assertEqual(len(self.calls()), calls_before_restart)
            self.assertFalse(self.lock.exists())
            self.assertEqual(self.send(connection, "ALL"), "ok")
            self.assertTrue(self.lock.exists())
            self.assertEqual(self.send(connection, "PAUSE"), "ok")
            self.assertFalse(self.lock.exists())
            self.send(connection, "STOP", expect_ack=False)
            self.assertEqual(self.output(process), "stopped")

        calls = self.calls()
        configurations = [c["args"] for c in calls
                          if c["tool"] == "dnctl" and "config" in c["args"]]
        self.assertEqual(configurations, [
            ["pipe", "23456", "config", "bw", "100000bit/s"],
            ["pipe", "23456", "config", "bw", "8000000bit/s"],
        ])
        rules = [c["stdin"] for c in calls
                 if c["tool"] == "pfctl" and "-f" in c["args"]]
        self.assertEqual(len(rules), 4)
        self.assertIn("proto tcp from any to any port { 80 }", rules[0])
        self.assertEqual(rules[1], "")
        self.assertEqual(
            " ".join(rules[2].split()),
            "dummynet in quick on ! lo0 proto { tcp udp } from any to any pipe 23456",
        )
        self.assertEqual(rules[3], "")
        self.assertEqual(sum(
            c["tool"] == "dnctl" and "delete" in c["args"] for c in calls
        ), 2)
        self.assertEqual(sum(
            c["tool"] == "pfctl" and "-X" in c["args"] for c in calls
        ), 2)
        self.assertFalse(self.lock.exists())

    def test_invalid_protocol_transitions_fail_closed(self):
        cases = (
            ("once", (), "PAUSE", 0),
            ("session", (), "START mac 200000", 0),
            ("session", ("PAUSE",), "ALL", 0),
            ("session", ("PAUSE",), "START app 99999", 0),
            ("session", ("PAUSE",), "START mac 2000000001", 0),
            ("session", ("PAUSE",), "START unsupported 200000", 0),
            ("session", ("80|",), "START mac 8000000", 1),
        )
        for protocol, setup, invalid, expected_configurations in cases:
            with self.subTest(protocol=protocol, setup=setup, invalid=invalid):
                self.log.write_text("", encoding="utf-8")
                with self.running("app", protocol=protocol) as (connection, process):
                    for message in setup:
                        self.assertEqual(self.send(connection, message), "ok")
                    self.send(connection, invalid, expect_ack=False)
                    self.assertEqual(self.output(process), "failed")
                    self.assertEqual(connection.recv(32), b"")
                calls = self.calls()
                configurations = [c["args"] for c in calls
                                  if c["tool"] == "dnctl" and "config" in c["args"]]
                self.assertEqual(len(configurations), expected_configurations)
                if expected_configurations:
                    self.assertEqual(
                        configurations,
                        [["pipe", "23456", "config", "bw", "100000bit/s"]],
                    )
                    rules = [c["stdin"] for c in calls
                             if c["tool"] == "pfctl" and "-f" in c["args"]]
                    self.assertIn("port { 80 }", rules[0])
                    self.assertEqual(rules[-1], "")
                else:
                    self.assertEqual(calls, [])
                self.assertFalse(self.lock.exists())

    def test_pause_cleanup_failure_exits_without_ack_and_releases_lock(self):
        with self.running("app", fail="pf-clear", protocol="session") as (
            connection, process,
        ):
            self.assertEqual(self.send(connection, "80|"), "ok")
            self.send(connection, "PAUSE", expect_ack=False)
            self.assertEqual(self.output(process), "cleanup")
            self.assertEqual(connection.recv(32), b"")

        calls = self.calls()
        clears = [c for c in calls
                  if c["tool"] == "pfctl" and "-f" in c["args"] and not c["stdin"]]
        self.assertGreaterEqual(len(clears), 2)
        self.assertTrue(any(c["tool"] == "pfctl" and "-X" in c["args"]
                            for c in calls))
        self.assertFalse(any(c["tool"] == "dnctl" and "delete" in c["args"]
                             for c in calls))
        self.assertFalse(self.lock.exists())

    def test_quit_while_idle_releases_the_helper_without_touching_network(self):
        with self.running("mac", protocol="session") as (connection, process):
            self.assertEqual(self.send(connection, "PAUSE"), "ok")
            connection.close()
            self.assertEqual(self.output(process), "disconnected")
        self.assertEqual(self.calls(), [])

    def test_existing_lock_reports_conflict_without_touching_mocked_pf_or_dnctl(self):
        self.lock.mkdir()
        with self.running("mac") as (connection, process):
            self.send(connection, "ALL", expect_ack=False)
            self.assertEqual(self.output(process), "conflict")
        self.assertEqual([call["tool"] for call in self.calls()], ["mkdir"])

    def test_existing_pipe_reports_conflict_before_allocating_or_activating(self):
        with self.running("mac", pipe_conflict=True) as (connection, process):
            self.send(connection, "ALL", expect_ack=False)
            self.assertEqual(self.output(process), "conflict")
        calls = self.calls()
        self.assertTrue(any(c["tool"] == "dnctl" and c["args"] == ["pipe", "list"]
                            for c in calls))
        self.assertFalse(any(c["tool"] == "dnctl" and "config" in c["args"]
                             for c in calls))
        self.assertFalse(any(c["tool"] == "pfctl" and "-E" in c["args"]
                             for c in calls))
        self.assertFalse(self.lock.exists())

    def test_malformed_port_refuses_to_activate(self):
        with self.running("app") as (connection, process):
            self.send(connection, "0|", expect_ack=False)
            self.assertEqual(self.output(process), "failed")
        self.assertEqual(self.calls(), [])
        self.assertFalse(self.lock.exists())

    def test_disconnect_cleans_up_active_lease(self):
        with self.running("mac") as (connection, process):
            self.assertEqual(self.send(connection, "ALL"), "ok")
            connection.close()
            self.assertEqual(self.output(process), "disconnected")
        self.assertFalse(self.lock.exists())
        self.assertTrue(any(call["tool"] == "dnctl" and "delete" in call["args"]
                            for call in self.calls()))

    def test_mocked_pf_failure_removes_allocated_resources(self):
        with self.running("app", fail="pf-install") as (connection, process):
            self.send(connection, "80|", expect_ack=False)
            self.assertEqual(self.output(process), "failed")
        calls = self.calls()
        self.assertTrue(any(c["tool"] == "dnctl" and "delete" in c["args"] for c in calls))
        self.assertTrue(any(c["tool"] == "pfctl" and "-X" in c["args"] for c in calls))
        self.assertFalse(self.lock.exists())

    def test_failed_rule_removal_keeps_its_pipe_and_reports_uncertainty(self):
        with self.running("mac", fail="pf-clear") as (connection, process):
            self.assertEqual(self.send(connection, "ALL"), "ok")
            self.send(connection, "STOP", expect_ack=False)
            self.assertEqual(self.output(process), "cleanup")
        calls = self.calls()
        self.assertFalse(any(c["tool"] == "dnctl" and "delete" in c["args"] for c in calls))
        self.assertTrue(any(c["tool"] == "pfctl" and "-X" in c["args"] for c in calls))


if __name__ == "__main__":
    unittest.main()
