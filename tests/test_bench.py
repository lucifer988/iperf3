"""Offline fixtures. No external traffic or root privileges required."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import iperf3_bench as b


def fixture(n=1, bw=950, rt=0, seconds=5, cc="cubic"):
    return {
        "start": {"test_start": {"num_streams": n, "protocol": "TCP"}, "version": "iperf 3.17"},
        "intervals": [{"sum": {"omitted": True, "bits_per_second": 0, "seconds": 1}}] +
                     [{"sum": {"bits_per_second": bw*1e6, "seconds": 1}} for _ in range(seconds)],
        "end": {"sum_received": {"bits_per_second": bw*1e6, "seconds": seconds},
                "sum_sent": {"retransmits": rt, "bytes": 1448 * 100000},
                "sender_tcp_congestion": cc},
    }


def sample(**kw):
    return b.parse_sample(fixture(**kw), kw.get("n", 1), 1448)


def opts(tmp, *extra):
    args = ["bench", "--server", "127.0.0.1", "--state-dir", tmp, "--log-dir", tmp,
            "--duration", "5", "--scan-time", "3", "--profile", "peak", "--bandwidth", "1000"]
    with patch.object(sys, "argv", args + list(extra)):
        return b.cli()


class Metrics(unittest.TestCase):
    def setUp(self):
        self.o = opts(".")
        self.cfg = b.Setting(1)

    def summary(self, items, errors=None, reference=None):
        return b.summarize(self.cfg, items, errors or [], self.o, 800, reference)

    def test_omitted_and_partial_tail(self):
        d = fixture()
        d["intervals"].append({"sum": {"seconds": 0.02, "bits_per_second": 0}})
        r = b.parse_sample(d, 1, 1448, seconds=5)
        self.assertEqual((r["p10_mbps"], r["interval_count"]), (950, 5))

    def test_counter_fallback_requires_all_streams(self):
        d = fixture(n=2)
        d["end"].pop("sum_sent")
        parts = [{"sender": {"bytes": 1448000, "retransmits": 1}} for _ in range(2)]
        d["end"]["streams"] = parts
        self.assertEqual(b.parse_sample(d, 2, 1448)["retrans_rate_pct"], 0.1)
        del parts[1]["sender"]["retransmits"]
        self.assertIsNone(b.parse_sample(d, 2, 1448)["retrans_rate_pct"])

    def test_errors_and_wrong_algorithm(self):
        for data in ({"error": "busy"}, fixture(bw=0), fixture(seconds=1), fixture(n=2)):
            with self.assertRaises(ValueError):
                b.parse_sample(data, 1, 1448, seconds=5)
        with self.assertRaises(ValueError):
            b.parse_sample(fixture(), 1, 1448, expected_cc="bbr")

    def test_unknown_not_zero(self):
        for key, value in [("retransmits", None), ("retransmits", -1), ("bytes", 0)]:
            d = fixture()
            d["end"]["sum_sent"][key] = value
            r = self.summary([sample(), b.parse_sample(d, 1, 1448), sample()])
            self.assertIsNone(r["retrans_rate_pct"])
            self.assertEqual(r["verdict"], "inconclusive")

    def test_retrans_gate_not_rounded_or_hidden_by_median(self):
        self.assertEqual(self.summary([sample(rt=100)]*3)["verdict"], "passed")
        r = self.summary([sample(rt=101), sample(), sample()])
        self.assertEqual(r["verdict"], "unmet")
        self.assertEqual(r["retrans_rate_pct"], 0)
        self.assertEqual(r["worst_retrans_pct"], 0.101)

    def test_stall_and_incomplete(self):
        self.assertEqual(self.summary([sample(), sample(), sample(bw=150)])["verdict"], "unmet")
        d = fixture()
        d["intervals"][2]["sum"]["bits_per_second"] = 0
        self.assertEqual(self.summary([b.parse_sample(d, 1, 1448)]*3)["verdict"], "unmet")
        d["intervals"] = []
        self.assertEqual(self.summary([b.parse_sample(d, 1, 1448)]*3)["verdict"], "inconclusive")
        self.assertEqual(self.summary([sample()]*3, ["timeout"])["verdict"], "inconclusive")
        self.assertEqual(self.summary([sample()])["verdict"], "inconclusive")
        self.assertEqual(self.summary([])["verdict"], "failed")

    def test_retention(self):
        r = self.summary([sample(bw=840)]*3, reference=1000)
        self.assertEqual(r["retention_pct"], 84)
        self.assertEqual(r["verdict"], "unmet")

    def test_affinity_direction_and_pacing(self):
        cfg = b.Setting(1, cpu="1", remote_cpu="2", per_stream_bps=50000000)
        cmd = cfg.args(self.o, 5)
        self.assertIn("-R", cmd)
        self.assertEqual(cmd[cmd.index("-A")+1], "1,2")
        self.assertEqual(cmd[cmd.index("-b")+1], "50000000")
        self.o.direction = "forward"
        cmd = b.replace(cfg, streams=4).args(self.o, 5)
        self.assertNotIn("-A", cmd)
        self.assertNotIn("-R", cmd)

    def test_memory_cap_is_per_stream(self):
        with patch.object(b, "read_int", return_value=128*b.MIB), \
             patch.object(b, "memory_available", return_value=512*b.MIB):
            self.assertLessEqual(b.window_cap(32, 96*b.MIB)*4*32, 512*b.MIB*0.12)
            self.assertLess(b.window_cap(32, 96*b.MIB), b.window_cap(8, 96*b.MIB))
            self.assertLessEqual(b.window_cap(1, 256*1024), 256*1024)
        with patch.object(b, "read_int", return_value=212992):
            self.assertEqual(b.window_cap(1, 96*b.MIB), 0)
        self.assertEqual(b.size("1.5M"), 1572864)
        self.assertEqual(b.size("256K"), 262144)
        self.assertEqual(b.size("1234567"), 1234567)

    def test_parallel_limit(self):
        self.assertEqual(b.parallel_steps(1), [])
        self.assertEqual(b.parallel_steps(6), [2, 4, 6])
        self.assertEqual(b.parallel_steps(32), [2, 4, 8, 16, 32])


class Search(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.o = opts(tmp.name)
        for ctx in [patch.object(b.time, "sleep"), patch.object(b, "log")]:
            ctx.start()
            self.addCleanup(ctx.stop)

    def measure(self, fn):
        bench = b.Benchmark(self.o, b.check_baseline(self.o))
        bench.sample = fn
        return bench.run()

    def test_both_even_if_single_hits_target_and_independent_cc(self):
        def scenario(cfg, seconds, omit=2):
            n = cfg.streams
            ok = (n == 1 and cfg.cc == "bbr") or (n == 4 and not cfg.cc)
            return sample(n=n, bw=950 if ok else 1000, rt=0 if ok else 300,
                          cc=cfg.cc or "cubic", seconds=seconds)
        state = self.measure(scenario)
        self.assertEqual(state["status"], "passed")
        self.assertEqual({t["streams"] for t in state["trials"]}, {1, 2, 4, 8})
        self.assertEqual(state["single"]["effective_congestion"], "bbr")
        self.assertEqual(state["multi"]["effective_congestion"], "cubic")
        self.assertEqual(state["multi"]["streams"], 4)
        self.assertEqual(len(state["all"]), 2)
        self.assertEqual(state["single"]["samples"], 3)

    def test_low_retrans_by_pacing_at_correct_total_rate(self):
        def scenario(cfg, seconds, omit=2):
            rate = cfg.per_stream_bps * cfg.streams
            return sample(n=cfg.streams, bw=rate/1e6 if rate else 1000,
                          rt=0 if rate and rate <= 920000000 else 500, seconds=seconds)
        state = self.measure(scenario)
        self.assertEqual(state["status"], "passed")
        for r in state["all"]:
            self.assertEqual(r["settings"]["per_stream_bps"] * r["streams"], 920000000)
        self.o.no_pacing = True
        self.assertEqual(self.measure(scenario)["status"], "unmet")

    def test_single_failure_cannot_be_hidden(self):
        def scenario(cfg, seconds, omit=2):
            return sample(n=cfg.streams, bw=500 if cfg.streams == 1 else 980, seconds=seconds)
        state = self.measure(scenario)
        self.assertEqual(state["status"], "unmet")
        self.assertEqual(state["multi"]["verdict"], "passed")

    def test_congestion_only_in_final_round(self):
        def scenario(cfg, seconds, omit=2):
            bad = seconds == 5 and not cfg.per_stream_bps
            return sample(n=cfg.streams, bw=970 if cfg.per_stream_bps else 1000,
                          rt=300 if bad else 0, seconds=seconds)
        state = self.measure(scenario)
        self.assertEqual(state["status"], "passed")
        self.assertEqual(len(state["all"]), 4)
        self.assertTrue(all(state[k]["settings"]["per_stream_bps"] for k in ["single", "multi"]))

    def test_multiflow_failure_not_success(self):
        def scenario(cfg, seconds, omit=2):
            if cfg.streams > 1:
                raise ValueError("failed")
            return sample(seconds=seconds)
        self.assertEqual(self.measure(scenario)["status"], "failed")

    def test_unverified_capacity(self):
        self.o.bandwidth = 0
        self.o.nic_speed = 10000
        state = self.measure(lambda cfg, seconds, omit=2: sample(n=cfg.streams, seconds=seconds))
        self.assertEqual(state["status"], "inconclusive")
        self.assertEqual(state["optimization"]["target_mbps"], 0)

    def test_baseline_consistency(self):
        state = self.measure(lambda cfg, seconds, omit=2: sample(n=cfg.streams, seconds=seconds))
        file = self.o.state_dir / "normal.json"
        b.atomic(file, state)
        self.o.baseline = str(file)
        self.assertEqual(b.check_baseline(self.o)["status"], "passed")
        for key, val in [("port", 5300), ("direction", "forward"), ("bandwidth", 800), ("max_parallel", 4)]:
            with patch.object(self.o, key, val), self.assertRaises(ValueError):
                b.check_baseline(self.o)

    def test_retest_after_transient(self):
        def scenario(cfg, seconds, omit=2):
            n = cfg.streams
            bw = (990 if seconds == 3 else 700) if n == 2 else 950
            return sample(n=n, bw=bw, seconds=seconds)
        state = self.measure(scenario)
        self.assertEqual(state["status"], "passed")
        self.assertNotEqual(state["multi"]["streams"], 2)
        self.assertEqual(len(state["all"]), 3)

    def test_legacy_scan_decimal_target(self):
        self.o.peak = False
        self.o.scan_cc = True
        self.o.target_utilization = 85.25
        state = self.measure(lambda cfg, seconds, omit=2: sample(n=cfg.streams, seconds=seconds))
        self.assertIsNone(state["multi"])
        self.assertEqual(state["optimization"]["single_target_mbps"], 852.5)
        self.assertEqual(state["status"], "ok")


class Wrapper(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.env = dict(os.environ, PATH=str(self.work)+":"+os.environ["PATH"],
                        IPERF3_TUNE_STATE_DIR=str(self.work / "state"),
                        IPERF3_TUNE_CONFIG_DIR=str(self.work / "cfg"),
                        IPERF3_TUNE_LOG_DIR=str(self.work / "logs"))
        for tool, content in {"ping": "exit 1", "sysctl": 'if [ "$1" = -w ]; then touch "$TMPDIR/sysctl-write"; fi; exit 1',
                              "iperf3": "echo 'not JSON' "}.items():
            cmd = self.work / tool
            cmd.write_text("#!/bin/sh\n" + content + "\n")
            cmd.chmod(0o755)
        self.env["TMPDIR"] = tmp.name

    def call(self, *args):
        return subprocess.run(["bash", str(ROOT / "iperf3-tune.sh"), "bench", "--server", "127.0.0.1",
                               "--json", "--time", "5", "--repeats", "1", *args],
                              env=self.env, capture_output=True, text=True, timeout=25)

    def test_failed_probe(self):
        p = self.call("--peak")
        self.assertEqual(p.returncode, 1)
        self.assertEqual(json.loads(p.stdout)["status"], "failed")
        self.assertEqual(json.loads((self.work/"state/state.json").read_text())["status"], "failed")

    def test_strict_single_and_missing_repeats(self):
        (self.work/"iperf3").write_text("#!/bin/sh\necho '" + json.dumps(fixture(seconds=10)) + "'\n")
        for flags in [("--peak", "--single", "--scan-congestion"), ("--scan-congestion", "--single", "--peak")]:
            p = self.call(*flags)
            self.assertEqual(p.returncode, 3, p.stderr)
            data = json.loads(p.stdout)
            self.assertIsNone(data["multi"])
            self.assertEqual({row["streams"] for row in data["trials"]}, {1})
            self.assertFalse((self.work/"sysctl-write").exists())

    def test_invalid_arguments(self):
        for flag, val in [("--max-parallel", "0"), ("--max-parallel", "3.5"), ("--port", "65536"),
                          ("--mss", "0"), ("--retrans-threshold", "-1"), ("--min-stability", "101"),
                          ("--congestion-list", "bbr,;"), ("--window-max", "oops")]:
            p = self.call("--peak", "--dry-run", flag, val)
            self.assertNotEqual(p.returncode, 0, (flag, p.stderr))

    def test_dry_run_does_not_start_iperf_or_create_state(self):
        p = self.call("--peak", "--bandwidth", "1000", "--dry-run")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertFalse((self.work/"state").exists())


if __name__ == "__main__":
    unittest.main()

