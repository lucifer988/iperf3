#!/usr/bin/env python3
"""A bounded comparison of real Linux TCP defaults. Host mode uses only stdlib."""
import argparse
import base64
import fcntl
import json
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

MIB = 1024 ** 2
CC = 'net.ipv4.tcp_congestion_control'
AVAILABLE = 'net.ipv4.tcp_available_congestion_control'
QDISC = 'net.core.default_qdisc'
BOOL = ['net.ipv4.tcp_' + k for k in
        ('window_scaling', 'moderate_rcvbuf', 'sack', 'dsack', 'mtu_probing')]
BUFFERS = ['net.core.rmem_max', 'net.core.wmem_max', 'net.ipv4.tcp_rmem', 'net.ipv4.tcp_wmem']
KEYS = BOOL + BUFFERS + [QDISC, CC]
CONF = '/etc/sysctl.d/99-iperf3-tune.conf'
STATE = '/var/lib/iperf3-tune'


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def atomic_bytes(path, data, mode=0o600):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as fp:
        try:
            fp.write(data)
            fp.flush()
            os.fchmod(fp.fileno(), mode)
            os.fsync(fp.fileno())
            fp.close()
            os.replace(fp.name, path)
            directory = os.open(path.parent, os.O_DIRECTORY | os.O_RDONLY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        finally:
            if os.path.exists(fp.name):
                os.unlink(fp.name)


def encode(path):
    return base64.b64encode(path.read_bytes()).decode() if path.exists() else None


def config_text(settings):
    return ''.join(f'{k} = {v}\n' for k, v in settings.items())


def ram_limit():
    values = [int(line.split()[1])*1024 for line in Path('/proc/meminfo').read_text().splitlines()
              if line.startswith('MemAvailable:')]
    for limit, used in [('memory.max', 'memory.current'),
                        ('memory/memory.limit_in_bytes', 'memory/memory.usage_in_bytes')]:
        try:
            root = Path('/sys/fs/cgroup')
            values.append(max(0, int((root/limit).read_text()) - int((root/used).read_text())))
        except (OSError, ValueError):
            pass
    return max(4*MIB, min(128*MIB, min(values, default=0)//16))


def profile(before, role, cc, cap, memory):
    """Start every trial from the same snapshot. cap limits TCP autogrowth only."""
    sender = role == 'send'
    values = before.copy()
    for key in BOOL:
        values[key] = '1'
    if QDISC in values:
        values[QDISC] = 'fq'
    if sender:
        values[CC] = cc
    elif cc != 'keep':
        raise ValueError("接收端不切换发送算法")
    for key in BUFFERS:
        nums = list(map(int, before[key].split()))
        require(len(nums) == (1 if key.endswith('_max') else 3), "无法解析 " + key)
        nums[-1] = max(memory, nums[-1])
        if cap and key == ('net.ipv4.tcp_wmem' if sender else 'net.ipv4.tcp_rmem'):
            nums[-1] = max(nums[1], min(memory, cap*MIB))
        values[key] = ' '.join(map(str, nums))
    return values


class Host:
    """A durable before-image per run, separate from the first-ever rollback file."""
    def __init__(self, token, state=STATE, conf=CONF):
        require(re.fullmatch('[a-f0-9]{32}', token), '任务标识无效')
        self.token, self.root, self.conf = token, Path(state), Path(conf)
        self.journal = self.root / 'adaptive.pending.json'
        self.backup = self.root / 'sysctl.before.txt'

    def read(self, key):
        raw = subprocess.check_output(['sysctl', '-n', key], text=True, timeout=8)
        return ' '.join(raw.split())

    def current(self, keys):
        return {k: self.read(k) for k in keys}

    def put(self, wanted):
        require(set(wanted).issubset(KEYS), "配置键无效")
        current = self.current(wanted)
        for k, value in wanted.items():
            if current[k] != value:
                subprocess.run(['sysctl', '-w', f'{k}={value}'], stdout=subprocess.DEVNULL,
                               check=True, timeout=8)
        self.verify(wanted)

    def verify(self, wanted):
        actual = self.current(wanted)
        require(actual == wanted, '内核读回不符 ' + str([k for k in wanted if actual[k] != wanted[k]]))

    def store(self, record):
        atomic_bytes(self.journal, json.dumps(record, allow_nan=False).encode())

    def prepare(self, role):
        require(role in ('send', 'receive'), '主机方向错误')
        require(not self.journal.exists(), '有未完成的调优，请先执行 recover')
        for f in (self.conf, self.backup):
            require(not f.is_symlink() and (not f.exists() or f.is_file()), '异常配置路径 ' + str(f))
        if not self.conf.exists() and self.backup.exists():
            raise RuntimeError('有未处理的旧备份，请先核对 rollback 状态')
        if self.conf.exists():
            require(self.backup.is_file() and self.backup.stat().st_size > 0,
                    '已有同名配置但没有回退备份，停止覆盖')
        before = self.current(BOOL + BUFFERS + [CC])
        try:
            before[QDISC] = self.read(QDISC)
        except subprocess.CalledProcessError:
            pass
        available = self.read(AVAILABLE).split()
        require(before[CC] in available, '无法确认当前默认拥塞算法')
        data = dict(token=self.token, before=before, active=before, available=available,
                    role=role, memory=ram_limit(), previous_file=encode(self.conf),
                    previous_mode=self.conf.stat().st_mode & 0o777 if self.conf.exists() else 0o644,
                    previous_backup=encode(self.backup), saving=False)
        self.store(data)
        return dict(current=before[CC], available=available, values=before, memory=data['memory'])

    def save(self, data):
        # Keep unrelated entries from previous versions, and preserve original rollback values.
        self.verify(data['active'])
        require(encode(self.conf) == data['previous_file'] and encode(self.backup) == data['previous_backup'],
                '本轮内配置文件被修改，放弃覆盖')
        if data['active'] == data['before']:
            return data['active']
        old = self.conf.read_text().splitlines() if self.conf.exists() else []
        backup = self.backup.read_text() if self.backup.exists() else ''
        seen = {line.partition('=')[0].strip() for line in backup.splitlines()}
        missing = {k: v for k, v in data['before'].items() if k not in seen}
        backup = (backup.rstrip() + '\n' if backup else '') + config_text(missing)
        old = [l for l in old if l.partition('=')[0].strip() not in data['active']
               and not l.startswith('# iperf3-tune adaptive')]
        text = '\n'.join(['# iperf3-tune adaptive peak', *old, config_text(data['active'])])
        data['saving'] = True
        self.store(data)
        atomic_bytes(self.backup, backup.encode())
        atomic_bytes(self.conf, text.encode(), 0o644)
        require(self.conf.read_text() == text and self.backup.read_text() == backup, '持久配置校验失败')
        self.verify(data['active'])
        return data['active']

    def restore(self, data):
        self.put(data['before'])
        if data['saving']:
            for f, key, mode in [(self.conf, 'previous_file', data['previous_mode']),
                                 (self.backup, 'previous_backup', 0o600)]:
                if data[key] is None:
                    if f.exists():
                        f.unlink()
                else:
                    atomic_bytes(f, base64.b64decode(data[key]), mode)
                require(encode(f) == data[key], '原文件恢复失败 ' + str(f))
        self.journal.unlink()
        return data['before']

    def call(self, action, *args):
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        with (self.root / 'adaptive.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if action == 'begin':
                return self.prepare(*args)
            if action in ('abort', 'recover') and not self.journal.exists():
                return {}
            data = json.loads(self.journal.read_text())
            require(action == 'recover' or data['token'] == self.token, '调优任务不匹配')
            if action in ('abort', 'recover'):
                return self.restore(data)
            if action == 'save':
                return self.save(data)
            if action == 'finish':
                self.journal.unlink()
                return {}
            require(action == 'trial' and not data['saving'], '未知调优操作')
            cc, limit = args
            require((cc == 'keep' and data['role'] == 'receive') or cc in data['available'], '本机没有该算法 ' + cc)
            limit = int(limit)
            require(0 <= limit <= 128, '缓冲区范围错误')
            self.verify(data['active'])
            wanted = profile(data['before'], data['role'], cc, limit, data['memory'])
            previous = data['active']
            if data.get('keep_qdisc'):
                wanted[QDISC] = data['before'][QDISC]
            for attempt in range(2):
                try:
                    self.put(wanted)
                    break
                except InterruptedError:
                    raise
                except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
                    self.put(previous)
                    if attempt == 0 and QDISC in wanted and wanted[QDISC] != data['before'][QDISC]:
                        wanted[QDISC] = data['before'][QDISC]
                        data['keep_qdisc'] = True
                        log('完整参数无法应用，保留原默认队列后再试')
                        continue
                    log('无法试用，已恢复上一组 ' + str(exc))
                    return None
            data['active'] = wanted
            self.store(data)
            return wanted


class Remote:
    """The parent shell owns SSH credentials. Only small, validated requests cross the pipe."""
    def call(self, action, *args):
        print(' '.join((action, *map(str, args))), flush=True)
        reply = sys.stdin.readline()
        require(reply and reply != 'ERROR\n', '远端操作失败 ' + action)
        return json.loads(reply)


class StopBudget(Exception):
    pass


def usable(group):
    return bool(group and group.get('ok') and group.get('samples', 0) > 0 and
                group.get('bandwidth_mbps', 0) > 0)


def score(group, o):
    """Continuous penalty, even above 10% retransmissions. A spike cannot win by itself."""
    stable = group['stability_pct']
    retrans = group['worst_retrans_pct']
    weight = (stable/100 if stable is not None else 0.5)
    weight *= 1/(1 + o.retrans_penalty*retrans/100) if retrans is not None else 0.5
    weight *= min(1, group['samples']/o.repeats)
    return group['bandwidth_mbps'] * weight


def evaluate(row, o):
    groups = [row['single']] + ([row['multi']] if o.max_parallel > 1 else [])
    status = next(s for s in ('failed', 'unmet', 'inconclusive', 'passed')
                  if any(g['verdict'] == s for g in groups))
    valid = [g for g in groups if usable(g)]
    complete = sum(not g['errors'] and g['samples'] >= o.repeats and
                   g['worst_retrans_pct'] is not None and g['stability_pct'] is not None for g in valid)
    # Equal weight for single and multi. A single global CC must work in both.
    scores = [score(g, o) for g in valid]
    combined = math.prod(scores)**(1/len(scores)) if scores else 0
    row.update(status=status, valid=len(valid), complete=complete, score=combined,
               speed=sum(g['bandwidth_mbps'] for g in valid),
               eligible=bool(valid) and not row.get('mismatch'))


def order(row):
    return (row['status'] == 'passed', row['valid'], row['complete'], row['score'], row['speed'])


def pick(rows):
    return max((r for r in rows if r.get('eligible')), key=order, default=None)


def cap_mib(o, probe):
    bw = min(probe['bandwidth_mbps'], o.bandwidth or math.inf)
    return max(4, min(128, math.ceil(2*bw*125*(o.rtt or 50)/MIB)))


def compact(row):
    return {k: row.get(k) for k in ('name', 'cc', 'limit_mib', 'status', 'score', 'valid',
                                      'complete', 'eligible', 'mismatch', 'single', 'multi', 'settings')}


class Search:
    def __init__(self, o, bench, local, remote):
        self.o, self.b, self.local, self.remote = o, bench, local, remote
        self.managed = o.direction == 'forward' or remote is not None
        self.rows, self.issues = [], []
        self.start = time.monotonic()
        self.used, self.stop = 0, '候选已比较'
        self.endpoints = [local] + ([remote] if remote else [])
        self.sender = 0 if o.direction == 'forward' else 1
        self.baseline = None
        self.active = []
        self.real_sample = bench.sample
        bench.sample = self.sample

    def sample(self, cfg, seconds, omit=2):
        remaining = self.o.max_seconds - (time.monotonic()-self.start)
        if remaining < seconds+omit:
            raise StopBudget('剩余时间不足')
        estimate = max(self.o.bandwidth, getattr(self, 'peak_rate', 0)) or 1000
        reserved = math.ceil(estimate*125000*(seconds+omit))
        if self.used+reserved > self.o.budget_mib*MIB:
            raise StopBudget('剩余流量预算不足')
        self.used += reserved
        self.b.sample_timeout = remaining
        sample = self.real_sample(cfg, seconds, omit)
        actual = max(sample.get('bytes_sent') or 0, sample['bandwidth_mbps']*125000*seconds)
        self.peak_rate = max(getattr(self, 'peak_rate', 0), sample['bandwidth_mbps'])
        self.used += max(0, math.ceil(actual)-reserved)
        return sample

    def measure(self, name, cc, limit, settings, repeat=None):
        b, o = self.b, self.o
        log(f'\n{name}  发送算法 {cc}  TCP 自动缓冲上限 {str(limit)+" MiB（受内存限制）" if limit else "按方案"}')
        b.update(stage=name, budget_used_mib=math.ceil(self.used/MIB))
        before = len(b.finals)
        b.progress['stage'] = name
        def plain(n, final):
            cfg = self.kind(n, zerocopy=not o.no_zerocopy)
            result = b.point(cfg, final)
            if not result['ok'] and cfg.zerocopy:
                result = b.point(self.kind(n, zerocopy=False), final)
            return result
        single, multi = plain(1, True), None
        if o.max_parallel > 1:
            if repeat is not None:
                n = repeat['multi']['streams']
            else:
                options = [plain(n, False) for n in self.steps(o.max_parallel)]
                n = max(options, key=lambda r: score(r, o) if usable(r) else -1)['streams']
            multi = plain(n, True)
        for r in b.finals[before:]:
            r['candidate'] = name
        row = dict(name=name, cc=cc, limit_mib=limit, settings=settings, single=single, multi=multi)
        if self.managed:
            mismatch = [g for g in (single, multi) if usable(g) and g['effective_congestion'] != cc]
            if mismatch:
                row['mismatch'] = '实测发送算法不一致或缺失，不能确认系统参数已生效'
                log(row['mismatch'])
        evaluate(row, o)
        self.rows.append(row)
        log(f"  {name}  综合分 {row['score']:.2f}  验收 {row['status']}")
        return row

    def trial(self, cc, limit):
        values = []
        for i, host in enumerate(self.endpoints):
            v = host.call('trial', cc if i == self.sender else 'keep', str(limit))
            if not v:
                self.issues.append(f'无法应用 {cc}/{limit}，已跳过')
                return None
            values.append(v)
        return values

    def run(self):
        o, b = self.o, self.b
        b.update(stage='连接探测')
        b.probe = self.sample(self.kind(1, zerocopy=False), 4, 1)
        log(f"探测成功 {b.probe['bandwidth_mbps']:.2f} Mbps，准备比较原配置和候选配置")
        info = []
        for i, host in enumerate(self.endpoints):
            self.active.append(host)
            info.append(host.call('begin', 'send' if i == self.sender else 'receive'))
        orig = [h['values'] for h in info]
        sender = info[self.sender] if self.managed else {}
        current = sender.get('current', 'remote')
        if self.managed:
            choices = list(dict.fromkeys([o.preferred, *o.congestion_list.split(','), current]))
            names = [n for n in choices if n in sender['available']]
            unavailable = [n for n in choices if n not in names]
            if unavailable:
                self.issues.append('发送端未加载，跳过 ' + ', '.join(unavailable))
            if current not in names[:o.max_rounds] and o.max_rounds > 1:
                names.remove(current)
                names.insert(1, current)
        else:
            names = [current]
            log('下行未配置 SSH，只比较接收端参数，不会更改远端拥塞控制')
        try:
            self.baseline = self.measure('原配置', current, 0, orig)
            rounds = 0
            bdp = cap_mib(o, b.probe)
            limits = list(dict.fromkeys([bdp, min(128, bdp*2), max(4, bdp//2)]))
            while rounds < o.max_rounds:
                top = pick(self.rows)
                if names:
                    cc, limit = names.pop(0), 0
                elif top and top['status'] == 'passed':
                    self.stop = '已达标'
                    break
                elif limits:
                    cc, limit = (top or self.baseline)['cc'], limits.pop(0)
                else:
                    break
                rounds += 1
                settings = self.trial(cc, limit)
                if not settings:
                    continue
                if any(r['settings'] == settings and r['eligible'] for r in self.rows):
                    log('这组内核参数已经测过，跳过重复测试')
                    continue
                self.measure('候选 '+str(rounds), cc, limit, settings)
            winner = pick(self.rows)
            if winner and winner is not self.baseline:
                values = self.trial(winner['cc'], winner['limit_mib'])
                require(values == winner['settings'], '复核时无法重现最佳配置')
                check = self.measure('上线复核', winner['cc'], winner['limit_mib'], values, winner)
                # Each contender gets one vote. Discount a lucky first pass.
                if not check['eligible'] or order(check) < order(winner):
                    winner['eligible'] = False
                    self.issues.append('上线复核结果较差，按复核实测重新排名')
                else:
                    check['eligible'] = False
        except StopBudget as exc:
            self.stop = str(exc)
            log(self.stop + '，结束测速，使用已完成的正式结果')
        if self.stop == '候选已比较' and len(self.rows) > 1:
            self.stop = '已比较本轮候选'
        log('结束原因  ' + self.stop)
        return pick(self.rows)

    def deploy(self, best):
        if best is None or best is self.baseline:
            self.abort()
            return 'kept_original' if best else 'no_valid_result'
        values = self.trial(best['cc'], best['limit_mib'])
        require(values == best['settings'], '最佳组重试写入失败')
        for i, host in enumerate(self.endpoints):
            require(host.call('save') == values[i], '持久配置读回不一致')
        # Both ends have verified their files. A missing acknowledgement must be visible.
        self.active.clear()
        for host in reversed(self.endpoints):
            try:
                host.call('finish')
            except Exception as exc:
                self.issues.append('两端保存已核实，但清理试用记录失败。请核对主机上的 adaptive.pending.json。' + str(exc))
        return 'applied'

    def abort(self):
        errors = []
        for host in reversed(self.active[:]):
            try:
                host.call('abort')
                self.active.remove(host)
            except Exception as exc:
                errors.append(str(exc))
        require(not errors, '恢复未确认，请检查两端并执行 recover ' + str(errors))


def run(o, bench, engine):
    """Return an acceptance verdict and a separate deployment receipt."""
    result = engine.metadata(o)
    result.update(started=bench.progress['started'], status='failed', run_id=o.run_id)
    local = Host(o.run_id, o.state_dir, o.sysctl_file)
    search = Search(o, bench, local, Remote() if o.dual else None)
    search.kind, search.steps = engine.Setting, engine.parallel_steps
    winner, action, failure = None, 'error', None

    def interrupted(signum, frame):
        raise InterruptedError('调优已被中断')
    handlers = {}
    try:
        for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            handlers[sig] = signal.signal(sig, interrupted)
        winner = search.run()
        action = search.deploy(winner)
        if not winner:
            failure = '没有可核实的正式样本，原配置已保留'
    except Exception as exc:
        failure = str(exc)
        try:
            search.abort()
        except Exception as recovery:
            failure += '。' + str(recovery)
    finally:
        for sig, previous in handlers.items():
            signal.signal(sig, previous)
    if failure:
        log(failure)
        result['error'] = failure
    if action in ('applied', 'kept_original'):
        result.update(status=winner['status'], single=winner['single'], multi=winner['multi'])
        result['best'] = max((g for g in (winner['single'], winner['multi']) if usable(g)),
                             key=lambda g: score(g, o))
        result['best_congestion'] = result['best']['effective_congestion']
        if result['status'] == 'failed':
            result['error'] = '部分必测组没有结果，按有效分组择优'
    receipt = dict(action=action, scope='both' if o.dual else 'client',
                   sender_managed=search.managed, verified=action in ('applied', 'kept_original'),
                   winner=winner['name'] if winner else None,
                   settings=dict(zip(('client', 'server'), winner['settings'])) if winner and not failure else {},
                   score=winner['score'] if winner else None, notes=search.issues)
    result.update(deployment=receipt, all=bench.finals, trials=bench.trials, probe=bench.probe,
                  optimization=dict(strategy='system', stop_reason=search.stop,
                                    max_rounds=o.max_rounds, max_seconds=o.max_seconds,
                                    budget_mib=o.budget_mib, charged_mib=math.ceil(search.used/MIB),
                                    elapsed_sec=round(time.monotonic()-search.start, 1),
                                    rounds=[compact(row) for row in search.rows]))
    if receipt['verified']:
        if search.baseline:
            for kind, label in [('single', '单流'), ('multi', '多流')]:
                old, new = search.baseline[kind], winner[kind]
                if usable(old) and usable(new):
                    rate = 100*(new['bandwidth_mbps']/old['bandwidth_mbps']-1)
                    log(f"{label}  原配置 {old['bandwidth_mbps']:.2f} → 保留组 {new['bandwidth_mbps']:.2f} Mbps（{rate:+.1f}%）")
        for row in (winner['single'], winner['multi']):
            if row:
                log('最终结果  ' + engine.describe(row))
                if row['reasons']:
                    log('  ' + '，'.join(row['reasons']))
        message = '已写入并读回最佳系统配置' if action == 'applied' else '原配置综合表现最好或并列，已保留原配置'
        log(f"{message}（{winner['name']}，综合分 {winner['score']:.2f}）")
        for label, data in receipt['settings'].items():
            log(f"  {label}  默认算法 {data[CC]}  tcp_rmem {data['net.ipv4.tcp_rmem']}  tcp_wmem {data['net.ipv4.tcp_wmem']}")
        if not search.managed:
            log("仅调本机接收端。未提供 --ssh-host，未修改发送端。")
        problems = {reason for row in (winner['single'], winner['multi']) if row for reason in row['reasons']}
        if '最差重传率超限' in problems:
            search.issues.append('重传仍偏高。建议在其他时段复测，并检查发送端负载和线路拥塞。重传估算不等同于丢包率。')
        if '接收吞吐不足' in problems:
            search.issues.append('吞吐仍低于目标。核对套餐上下行、对端出口和单核负载。系统参数无法解除线路限速。')
        if '吞吐波动超限' in problems:
            search.issues.append('波动仍较大。检查其他传输是否抢占带宽，并对比同一路径的平峰结果。')
        for note in search.issues:
            log('  ' + note)
        try:
            engine.atomic(o.state_dir / 'best-system.json', result)
        except OSError as exc:
            log('已确认系统配置，但单独的最佳记录写入失败 ' + str(exc))
    label = {'passed': '通过', 'unmet': '未达标', 'inconclusive': '证据不足', 'failed': '测试或应用出错'}
    log('线路验收 ' + label[result['status']] + '。配置处理 ' + action)
    return result


def endpoint():
    parser = argparse.ArgumentParser()
    parser.add_argument('token')
    parser.add_argument('action', choices=['begin', 'trial', 'abort', 'save', 'finish', 'recover'])
    parser.add_argument('args', nargs='*')
    parser.add_argument('--state-dir', default=STATE)
    parser.add_argument('--sysctl-file', default=CONF)
    o = parser.parse_args()
    try:
        require(os.geteuid() == 0, '需要 root')
        # Prevent an SSH peer from changing the kernel during a local test.
        with (Path(o.state_dir) / 'benchmark.lock').open('a') as lock:
            if o.action != 'recover':
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = Host(o.token, o.state_dir, o.sysctl_file).call(o.action, *o.args)
        print(json.dumps(result, separators=(',', ':')))
        return 0
    except Exception as exc:
        log(str(exc))
        return 1


if __name__ == '__main__':
    sys.exit(endpoint())
