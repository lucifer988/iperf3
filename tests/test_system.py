"""Simulate sysctl in a private directory. Never write a real Linux setting."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

SYSCTL_MOCK = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
file = Path(os.environ["MOCK_SYSCTL"])
params = json.loads(file.read_text())
op, arg = sys.argv[1:]
if op == "-n":
    if arg not in params:
        sys.exit(1)
    print(params[arg])
elif op in ("-p", "-w"):
    lines = [arg] if op == "-w" else Path(arg).read_text().splitlines()
    failure = False
    for line in lines:
        if line.startswith("net.") and "=" in line:
            key, val = map(str.strip, line.split("=", 1))
            if (os.environ.get("FAIL") and key == "net.ipv4.tcp_sack" and val == "1"):
                failure = True
                continue
            params[key] = val
    file.write_text(json.dumps(params))
    sys.exit(int(failure))
else:
    sys.exit(2)
'''


class SystemProfile(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.path = Path(td.name)
        self.model = self.path / "kernel.json"
        self.original = {
            "net.ipv4.tcp_sack": "0",
            "net.ipv4.tcp_dsack": "0",
            "net.ipv4.tcp_mtu_probing": "0",
            "net.ipv4.tcp_window_scaling": "1",
            "net.ipv4.tcp_moderate_rcvbuf": "1",
            "net.ipv4.tcp_available_congestion_control": "bbr cubic",
            "net.ipv4.tcp_congestion_control": "cubic",
            "net.core.default_qdisc": "fq_codel",
            "net.core.wmem_max": "262144",
            "net.core.rmem_max": "268435456",
            "net.ipv4.tcp_rmem": "4096 131072 6291456",
            "net.ipv4.tcp_wmem": "4096 16384 4194304",
        }
        self.model.write_text(json.dumps(self.original))
        self.conf = self.path / "settings.conf"
        shell = (ROOT / "iperf3-tune.sh").read_text()
        key = 'readonly SYSCTL_FILE="/etc/sysctl.d/99-iperf3-tune.conf"'
        self.assertIn(key, shell)
        shell = shell.replace(key, 'readonly SYSCTL_FILE="$STATE_DIR/settings.conf"')
        (self.path / "local.sh").write_text(shell)
        (self.path / "mock.py").write_text(SYSCTL_MOCK)

    def run_shell(self, command, failure=False):
        body = r'''
source ./local.sh
sysctl() { python3 ./mock.py "$@"; }
require_root() { :; }
systemctl() { return 1; }
parse_args tune --peak
[[ "$SYSCTL_FILE" == "$PWD/settings.conf" ]]
''' + command
        env = dict(os.environ, IPERF3_TUNE_STATE_DIR=str(self.path), MOCK_SYSCTL=str(self.model),
                   FAIL="true" if failure else "")
        return subprocess.run(["bash", "-c", body], env=env, cwd=self.path, timeout=35,
                              capture_output=True, text=True)

    def test_keeps_baseline_and_restores(self):
        proc = self.run_shell("apply_peak_sysctl; apply_peak_sysctl")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        settings = json.loads(self.model.read_text())
        self.assertEqual(settings["net.ipv4.tcp_congestion_control"], "bbr")
        self.assertEqual(settings["net.core.rmem_max"], "268435456")
        self.assertNotIn("tcp_mem", self.conf.read_text())
        self.assertNotIn("rp_filter", self.conf.read_text())
        proc = self.run_shell("cmd_rollback")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(self.model.read_text()), self.original)
        self.assertFalse(self.conf.exists())

    def test_recover_on_partial_failure(self):
        proc = self.run_shell("apply_peak_sysctl", failure=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("已重新加载", proc.stderr)
        self.assertEqual(json.loads(self.model.read_text()), self.original)
        self.assertFalse(self.conf.exists())

    def test_unavailable_cc_keeps_default(self):
        self.original["net.ipv4.tcp_available_congestion_control"] = "reno cubic"
        self.model.write_text(json.dumps(self.original))
        proc = self.run_shell("peak_sysctl")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("tcp_congestion_control = cubic", proc.stdout)

    def test_dry_run_does_not_require_password_or_root(self):
        p = subprocess.run(["bash", str(ROOT/"iperf3-tune.sh"), "optimize", "--peak",
                            "--dry-run", "--server", "127.0.0.1", "--ssh-host", "127.0.0.1",
                            "--ssh-ask-pass", "--bandwidth", "1000"],
                           env=dict(os.environ, IPERF3_TUNE_STATE_DIR=str(self.path/"empty")),
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("单流目标 80%", p.stderr)
        self.assertFalse((self.path/"empty").exists())


if __name__ == "__main__":
    unittest.main()

