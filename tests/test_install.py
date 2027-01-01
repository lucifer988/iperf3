"""Run the actual install layout and wizard inside a disposable directory."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class Install(unittest.TestCase):
    def test_staged_upgrade_and_two_host_preview(self):
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder)
            src = work / 'src'
            src.mkdir()
            bindir = work / 'bin'
            bindir.mkdir()
            for name in ('iperf3-tune.sh', 'iperf3-tuned.sh', 'iperf3_bench.py', 'iperf3_optimize.py'):
                shutil.copy(ROOT/name,src/name)
            # Skip actual root, package and kernel operations. Keep real copy and version checks.
            script = (ROOT/'install.sh').read_text()
            script = script.replace('[[ $EUID -eq 0 ]]','true')
            script = script[:script.index('# 1) 检测系统')] + script[script.index('# 5) 创建目录'):]
            script = script.replace('/etc/iperf3-tune', folder+'/etc').replace('/var/lib/iperf3-tune',folder+'/data')
            script = script.replace('/var/log/iperf3-tune',folder+'/logs')
            (src/'install.sh').write_text(script)
            (bindir/'iperf3-tune').write_text('echo 2.9.5\n')
            env=dict(os.environ, INSTALL_DIR=str(bindir), PATH=str(bindir)+':'+os.environ['PATH'])
            p=subprocess.run(['bash', str(src/'install.sh')], env=env, capture_output=True, text=True,timeout=25)
            self.assertEqual(p.returncode, 0, p.stderr+p.stdout)
            self.assertIn('3.2.0',p.stdout)
            for name in ['iperf3-tune','iperf3-tuned']:
                self.assertTrue((bindir/name).samefile(bindir/(name+'.sh')))
            self.assertTrue((bindir/'iperf3_optimize.py').exists())
            # Interactive branch in a controlled shell, never perform a real optimization.
            (bindir/'sshpass').write_text('#!/bin/sh\nexit 40\n')
            (bindir/'sshpass').chmod(0o700)
            script = (bindir/'iperf3-tune').read_text().replace('[[ -t 0 ]] || die "向导需要交互终端"',':')
            script = script.replace('require_root() {','require_root() { return 0;')
            (bindir/'interactive').write_text(script)
            p=subprocess.run(['bash', str(bindir/'interactive'), 'wizard'],env=env,
                             input='4\n192.0.2.10\n5202\n1\n1000\n8192\n\nroot\n2222\n1\n\nn\n',
                             capture_output=True, text=True,timeout=10)
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertIn('含远端 192.0.2.10',p.stderr)
            self.assertIn('192.0.2.10:5202 reverse',p.stderr)
            self.assertIn('8192 MiB',p.stderr)
            self.assertIn('dry-run',p.stderr)
            self.assertFalse((work/'data/adaptive.pending.json').exists())

    def test_invalid_limits_rejected(self):
        for flags in [('--max-seconds','0'),('--max-rounds','9'),('--budget-mib','-1'),
                      ('--window','32M'),('--ssh-ask-pass',)]:
            p=subprocess.run(['bash',str(ROOT/'iperf3-tune.sh'),'optimize','--server','127.0.0.1',
                              '--dry-run', *flags],capture_output=True,timeout=10)
            self.assertNotEqual(p.returncode,0,flags)
