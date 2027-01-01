"""No system writes, real credentials or external network; two independent kernel models."""
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import iperf3_bench as b
import iperf3_optimize as a
from test_bench import opts, sample
from test_system import SYSCTL_MOCK


def defaults():
    return {**{k: '0' for k in a.BOOL}, a.CC: 'bbr', a.AVAILABLE: 'bbr cubic',
            a.QDISC: 'fq_codel', **{k: '262144' if k.endswith('max') else '4096 131072 6291456'
                                     for k in a.BUFFERS}}


class Model(a.Host):
    def __init__(self, folder):
        folder.mkdir()
        super().__init__('a'*32, folder, folder/'sysctl.conf')
        self.kernel = defaults()
        self.fault = False

    def read(self, key):
        return self.kernel[key]

    def put(self, wanted):
        self.kernel.update(wanted)

    def save(self, data):
        result = super().save(data)
        if self.fault:
            raise OSError('fake disk failure')
        return result


class Adaptive(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.left, self.right = Model(self.tmp/'A'), Model(self.tmp/'B')
        self.o = opts(tmp.name, '--max-parallel', '2')
        self.o.preferred = 'bbr'
        self.o.dual = True
        self.o.run_id = 'a'*32
        self.o.sysctl_file = str(self.left.conf)
        for ctx in [patch.object(a, 'ram_limit', return_value=32*a.MIB),
                    patch.object(b.time, 'sleep'), contextlib.redirect_stderr(io.StringIO())]:
            ctx.start() if hasattr(ctx, 'start') else ctx.__enter__()
            self.addCleanup(ctx.stop if hasattr(ctx, 'stop') else lambda c=ctx: c.__exit__(None,None,None))

    def scenario(self, custom=None):
        bench = b.Benchmark(self.o, {})
        def fake(cfg, seconds, omit=2):
            # No per-socket overrides are allowed to hide an incorrect kernel setting.
            self.assertFalse(cfg.cc or cfg.window or cfg.per_stream_bps)
            kernel = self.right.kernel if self.o.direction == 'reverse' else self.left.kernel
            cc = kernel[a.CC]
            tuned = self.left.kernel[a.BOOL[0]] == '1'
            if custom:
                return custom(cfg, seconds, cc, tuned, bench.progress['stage'])
            high = tuned and cc == 'cubic'
            return sample(n=cfg.streams, seconds=seconds, cc=cc,
                          bw=512 if high else 593, rt=155 if high else 9458)
        bench.sample = fake
        with patch.object(a, 'Host', return_value=self.left), patch.object(a,'Remote',return_value=self.right):
            return a.run(self.o, bench, b)

    def test_unmet_persists_best_remote_despite_slower_speed(self):
        data = self.scenario()
        self.assertEqual(data['status'], 'unmet')
        self.assertEqual(data['deployment']['action'], 'applied')
        self.assertEqual(self.left.kernel[a.CC], 'bbr')
        self.assertEqual(self.right.kernel[a.CC], 'cubic')
        self.assertIn(a.CC+' = cubic', self.right.conf.read_text())
        self.assertIn(a.CC+' = bbr', self.right.backup.read_text())
        self.assertEqual(data['deployment']['settings']['server'], self.right.current(a.KEYS))
        self.assertTrue((self.tmp/'best-system.json').exists())
        self.assertFalse(self.right.journal.exists())
        self.assertFalse(self.left.journal.exists())

    def test_upload_sender_is_local(self):
        self.o.direction, self.o.dual = 'forward', False
        data = self.scenario()
        self.assertEqual(data['deployment']['scope'], 'client')
        self.assertEqual(self.left.kernel[a.CC], 'cubic')
        self.assertFalse(self.right.conf.exists())

    def test_download_no_ssh_receiver_only(self):
        self.o.dual = False
        data = self.scenario(lambda cfg, sec, cc, tuned, st:
                             sample(n=cfg.streams, bw=550 if tuned else 410, seconds=sec, cc='cubic'))
        self.assertFalse(data['deployment']['sender_managed'])
        self.assertEqual(data['deployment']['action'], 'applied')
        self.assertEqual(self.left.kernel[a.CC], 'bbr')
        self.assertEqual(self.right.kernel, defaults())

    def test_hard_failure_restores_both_and_preserves_previous_good_record(self):
        old = self.tmp/'best-system.json'
        old.write_text('older')
        def scenario(cfg, seconds, cc, tuned, stage):
            if stage != '连接探测':
                raise ValueError('busy')
            return sample(cc=cc)
        data = self.scenario(scenario)
        self.assertEqual(data['deployment']['action'], 'no_valid_result')
        self.assertEqual(data['status'], 'failed')
        self.assertEqual(old.read_text(), 'older')
        for h in (self.left,self.right):
            self.assertEqual(h.kernel, defaults())
            self.assertFalse(h.conf.exists())

    def test_mismatched_algorithm_must_not_win(self):
        data = self.scenario(lambda cfg, sec, cc, tuned, st:
                             sample(n=cfg.streams, bw=990 if cc=='cubic' else 410, seconds=sec, cc='bbr'))
        self.assertEqual(data['deployment']['action'], 'kept_original')
        self.assertEqual(self.right.kernel, defaults())

    def test_failed_commit_restores_both_previous_files_and_values(self):
        self.right.fault = True
        self.left.conf.write_text('# prior\n')
        self.left.backup.write_text(a.CC+' = reno\n')
        data = self.scenario()
        self.assertEqual(data['status'], 'failed')
        self.assertFalse(data['deployment']['verified'])
        self.assertEqual(self.left.conf.read_text(), '# prior\n')
        self.assertEqual(self.left.backup.read_text(), a.CC+' = reno\n')
        for h in (self.left, self.right):
            self.assertEqual(h.kernel, defaults())
            self.assertFalse(h.journal.exists())
        self.assertFalse(self.right.conf.exists())

    def test_recheck_drop_returns_to_original(self):
        self.o.max_rounds = 2
        def fn(cfg, sec, cc, tuned, stage):
            bw = 500 if not tuned else 930 if cc=='cubic' and stage!='上线复核' else 240
            return sample(n=cfg.streams, bw=bw, seconds=sec, cc=cc)
        data = self.scenario(fn)
        self.assertEqual(data['deployment']['action'], 'kept_original')
        self.assertTrue(data['deployment']['notes'])
        self.assertEqual(self.right.kernel, defaults())

    def test_budget_preserves_completed_unmet_winner(self):
        self.o.budget_mib = 12450
        self.o.preferred = 'cubic'
        data = self.scenario()
        self.assertEqual(data['status'], 'unmet')
        self.assertIn('预算', data['optimization']['stop_reason'])
        self.assertEqual(data['deployment']['action'], 'applied')
        self.assertEqual(self.right.kernel[a.CC], 'cubic')

    def test_deadline_check_before_probe(self):
        self.o.max_seconds = 1
        data = self.scenario()
        self.assertEqual(data['status'], 'failed')
        self.assertEqual(self.left.kernel, defaults())

    def test_single_passed_and_recovers_first_ever_backup(self):
        self.o.max_parallel = 1
        self.left.conf.write_text('net.core.somaxconn = 777\n')
        self.left.backup.write_text(a.CC+' = reno\n')
        data = self.scenario(lambda cfg, sec, cc, tuned, st:
                             sample(n=1, seconds=sec, cc=cc, bw=950 if cc=='cubic' else 505))
        self.assertEqual(data['status'], 'passed')
        self.assertIsNone(data['multi'])
        self.assertIn(a.CC+' = reno', self.left.backup.read_text())
        self.assertIn('net.core.somaxconn = 777', self.left.conf.read_text())
        self.assertEqual(self.left.backup.read_text().count(a.CC+' ='), 1)

    def test_interruption_journal_recover(self):
        h = self.left
        h.call('begin', 'send')
        h.call('trial','cubic','12')
        h.call('save')
        with self.assertRaises(RuntimeError):
            h.call('begin', 'send')
        h.call('recover')
        self.assertEqual(h.kernel, defaults())
        self.assertFalse(h.conf.exists())
        self.assertFalse(h.backup.exists())
        self.assertFalse(h.journal.exists())

    def test_partial_success_can_still_be_applied(self):
        def partial(cfg, sec, cc, tuned, stage):
            if cfg.streams > 1:
                raise ValueError("multi not available")
            return sample(n=1, seconds=sec, cc=cc, bw=560 if cc=='cubic' else 280)
        data = self.scenario(partial)
        self.assertEqual(data['status'], 'failed')
        self.assertEqual(data['deployment']['action'], 'applied')
        self.assertEqual(self.right.kernel[a.CC], 'cubic')
        self.assertEqual(data['multi']['samples'], 0)

    def test_existing_inflight_run_is_not_replaced(self):
        self.left.call('begin', 'send')
        self.left.call('trial', 'cubic', '12')
        other = a.Host('b'*32, self.left.root, self.left.conf)
        with self.assertRaises(RuntimeError):
            other.call('begin', 'send')
        with self.assertRaises(RuntimeError):
            other.call('abort')
        self.assertTrue(self.left.journal.exists())
        self.assertEqual(self.left.kernel[a.CC], 'cubic')
        self.left.call('abort')

    def test_baseline_can_win_when_all_candidates_worse(self):
        def worse(cfg, sec, cc, tuned, stage):
            return sample(n=cfg.streams, seconds=sec, cc=cc, bw=250 if tuned else 530)
        data = self.scenario(worse)
        self.assertEqual(data['status'], 'unmet')
        self.assertEqual(data['deployment']['action'], 'kept_original')
        self.assertEqual(self.left.kernel, defaults())
        self.assertEqual(self.right.kernel, defaults())

    def test_cap_and_peak(self):
        v = a.profile(defaults(),'receive','keep', 9, 64*a.MIB)
        self.assertEqual(int(v['net.ipv4.tcp_rmem'].split()[2]), 9*a.MIB)
        self.assertEqual(int(v['net.ipv4.tcp_wmem'].split()[2]), 64*a.MIB)
        self.assertEqual(a.cap_mib(self.o, {'bandwidth_mbps': 1000}), 12)


class CommandLine(unittest.TestCase):
    """Full CLI on two fake sysctl backends with real Bash RPC and subprocesses."""
    def test_ssh_bridge_unmet_json_status_and_rollback(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            for host in ['A','B']:
                (work/host).mkdir()
                (work/host/'kernel').write_text(json.dumps(defaults()))
            # All executable paths are temporary. The only remote action is the local mock below.
            for name in ('iperf3_bench.py', 'iperf3_optimize.py','iperf3-tune.sh'):
                shutil.copy(ROOT/name, work/name)
            sh = work/'iperf3-tune.sh'
            sh.write_text(sh.read_text().replace('readonly SYSCTL_FILE="/etc/sysctl.d/99-iperf3-tune.conf"',
                                                  'readonly SYSCTL_FILE="$STATE_DIR/settings.conf"'))
            fake = work/'iperf3_optimize.py'
            fake.write_text(fake.read_text().replace("require(os.geteuid() == 0, '需要 root')",
                                                     "require(os.environ.get('TEST_ONLY') == 'yes', 'test')"))
            for tool, content in [('sysctl',SYSCTL_MOCK),('ping','#!/bin/sh\nexit 1'),
                                  ('iperf3',TEST_IPERF)]:
                f=work/tool
                f.write_text(content)
                f.chmod(0o700)
            env=dict(os.environ, PATH=tmp+':'+os.environ['PATH'], IPERF3_TUNE_STATE_DIR=str(work/'A'),
                     IPERF3_TUNE_CONFIG_DIR=tmp+'/config', IPERF3_TUNE_LOG_DIR=tmp+'/log',
                     TEST_ONLY='yes', MOCK_SYSCTL=tmp+'/A/kernel')
            proc=subprocess.run(['bash','-c',TEST_BRIDGE],env=env,cwd=work,timeout=150,
                                capture_output=True,text=True)
            self.assertEqual(proc.returncode,2,proc.stderr)
            data=json.loads(proc.stdout)
            self.assertEqual(data['deployment']['action'],'applied')
            self.assertEqual(data['status'],'unmet')
            self.assertIn(a.CC+' = cubic',(work/'B/settings.conf').read_text())
            self.assertEqual(json.loads((work/'A/state.json').read_text()),data)
            proc=subprocess.run(['bash','-c','source ./iperf3-tune.sh; require_root(){ :; }; cmd_status; cmd_rollback'],
                                env=env,cwd=work,capture_output=True,text=True,timeout=25)
            self.assertEqual(proc.returncode,0,proc.stderr)
            self.assertIn('applied',proc.stderr)
            self.assertEqual(json.loads((work/'A/kernel').read_text()),defaults())


TEST_BRIDGE = r"""
source ./iperf3-tune.sh
require_root(){ :; }
adaptive_remote_setup(){ :; }
remote_root_run(){
    local run action
    read -r -a action <<< "$1"
    [[ "${action[2]}" == /var/lib/iperf3-tune/iperf3_optimize.py ]] || return 1
    MOCK_SYSCTL="$PWD/B/kernel" python3 -IB ./iperf3_optimize.py "${action[@]:3}" --state-dir "$PWD/B" --sysctl-file "$PWD/B/settings.conf"
}
detect_all(){ echo '{}'; }
print_report(){ :; }
parse_args optimize --peak --yes --server 127.0.0.1 --ssh-host 127.0.0.1 --bandwidth 1000 --max-rounds 2 --single --time 5 --repeats 1 --json
cmd_optimize
"""

TEST_IPERF = r"""#!/usr/bin/env python3
import json,sys
from pathlib import Path
assert '-C' not in sys.argv and '-w' not in sys.argv and '-b' not in sys.argv
cc=json.loads(Path('B/kernel').read_text())['net.ipv4.tcp_congestion_control']
bps=550000000 if cc=='cubic' else 350000000
print(json.dumps(dict(start=dict(test_start=dict(num_streams=1,protocol='TCP',reverse=1)),
 intervals=[dict(sum=dict(bits_per_second=bps,seconds=1))]*5,
 end=dict(sum_received=dict(bits_per_second=bps,seconds=5),sum_sent=dict(bytes=144800000,retransmits=50),
 sender_tcp_congestion=cc))))
"""
