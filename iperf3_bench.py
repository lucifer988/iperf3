#!/usr/bin/env python3
"""TCP measurements for iperf3-tune. No root, sysctl writes or SSH credentials."""
import argparse
import datetime
import json
import math
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import time
from dataclasses import asdict, dataclass, replace

MIB = 1024 ** 2
EXIT = {"ok": 0, "passed": 0, "failed": 1, "unmet": 2, "inconclusive": 3}


def now():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def log(message):
    print(message, file=sys.stderr, flush=True)


def atomic(path, data):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False, encoding="utf-8") as f:
        try:
            json.dump(data, f, ensure_ascii=False, allow_nan=False, indent=2)
            f.write("\n")
            f.close()
            os.replace(f.name, path)
        finally:
            if os.path.exists(f.name):
                os.unlink(f.name)


def read_int(path):
    try:
        return int(Path(path).read_text().strip())
    except (OSError, ValueError):
        return None


def memory_available():
    """Use the tightest visible host/cgroup limit, without assuming a huge VPS."""
    values = []
    try:
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemAvailable:"):
                values.append(int(line.split()[1]) * 1024)
    except (OSError, ValueError, IndexError):
        pass
    for limit, usage in [("memory.max", "memory.current"),
                         ("memory/memory.limit_in_bytes", "memory/memory.usage_in_bytes")]:
        cap = read_int("/sys/fs/cgroup/" + limit)
        used = read_int("/sys/fs/cgroup/" + usage)
        if cap is not None and used is not None:
            values.append(max(0, cap - used))
    return min(values, default=0)


def size(value):
    match = re.fullmatch(r"(\d+(?:\.\d+)?)([KMG]?)", value.upper())
    if not match:
        raise ValueError("窗口格式应为 256K、16M 或字节数")
    units = {"": 1, "K": 1024, "M": MIB, "G": 1024*MIB}
    result = int(float(match[1]) * units[match[2]])
    if not 1 <= result <= 2**31 - 1:
        raise ValueError("窗口大小越界")
    return result


def window_cap(streams, maximum):
    # Linux doubles SO_SNDBUF and SO_RCVBUF. Budget for both, on every socket.
    limits = [read_int("/proc/sys/net/core/" + key) for key in ("rmem_max", "wmem_max")]
    if not all(limits) or min(limits) < 2 * MIB:
        return 0
    ram = memory_available()
    budget = ram * (12 if ram < 1024*MIB else 20 if ram < 4096*MIB else 30) // 100
    cap = min(maximum, *limits, budget // (4 * streams))
    return (cap // 1024) * 1024 if cap >= 256*1024 else 0


def number(n):
    return type(n) in (int, float) and math.isfinite(n)


def counter(n):
    return number(n) and n >= 0 and int(n) == n


def parse_sample(doc, streams, mss, expected_cc="", seconds=None):
    """Receive goodput, sender counters, local interval lows. Unknown stays None."""
    if not isinstance(doc, dict) or doc.get("error"):
        raise ValueError(str(doc.get("error")) if isinstance(doc, dict) else "无效的 JSON")
    end = doc.get("end") or {}
    received = end.get("sum_received") or {}
    bps = received.get("bits_per_second")
    if not number(bps) or bps <= 0:
        raise ValueError("缺少有效接收吞吐")
    elapsed = received.get("seconds")
    if seconds and (not number(elapsed) or elapsed < seconds * 0.9):
        raise ValueError("接收统计时长不足")
    start = doc.get("start") or {}
    ts = start.get("test_start") or {}
    if ts.get("num_streams", streams) != streams or ts.get("protocol", "TCP") != "TCP":
        raise ValueError("流数或协议不符")
    cc = end.get("sender_tcp_congestion")
    if not isinstance(cc, str) or not re.fullmatch("[a-zA-Z0-9_]+", cc):
        cc = None
    if expected_cc and cc != expected_cc:
        raise ValueError(f"请求 {expected_cc}，发送端实际为 {cc or '未知'}，不采纳")
    total = end.get("sum_sent") or {}
    parts = [s.get("sender") or {} for s in end.get("streams") or []]
    if parts and len(parts) != streams:
        raise ValueError("分流统计不完整")

    def value(key):
        if key in total:
            return total[key] if counter(total[key]) else None
        counts = [p.get(key) for p in parts]
        if len(counts) == streams and all(counter(n) for n in counts):
            return sum(counts)
        return None

    sent, retrans = value("bytes"), value("retransmits")
    # tcp_mss_default can be the control connection's MSS. Use the supplied
    # data-path MSS consistently, and keep the original counts in the report.
    segments = math.ceil(sent / mss) if sent else None
    rr = 100 * retrans / segments if segments and retrans is not None else None
    intervals = []
    for interval in doc.get("intervals") or []:
        block = interval.get("sum") or {}
        rate, dt = block.get("bits_per_second"), block.get("seconds")
        if (not block.get("omitted", False) and number(dt) and 0.75 <= dt <= 1.25
                and number(rate) and rate >= 0):
            intervals.append(rate / 1e6)
    low = None
    if len(intervals) >= max(3, math.floor((seconds or 0) * 0.8)):
        low = sorted(intervals)[math.ceil(len(intervals) * 0.10) - 1]
    return dict(bandwidth_mbps=bps/1e6, seconds=elapsed, retransmits=retrans,
                bytes_sent=sent, est_segments=segments, retrans_rate_pct=rr,
                p10_mbps=low, interval_count=len(intervals), sender_cc=cc,
                client_version=start.get("version"))


@dataclass(frozen=True)
class Setting:
    streams: int
    cc: str = ""
    window: int = 0
    cpu: str = ""
    remote_cpu: str = ""
    per_stream_bps: int = 0
    zerocopy: bool = True

    def args(self, o, seconds, omit=2):
        cmd = ["iperf3", "-c", o.server, "-p", str(o.port), "-P", str(self.streams),
               "-t", str(seconds), "-O", str(omit), "-i", "1", "--connect-timeout", "5000", "-J"]
        if o.direction == "reverse":
            cmd.append("-R")
        if self.zerocopy:
            cmd.append("-Z")
        if self.cc:
            cmd.extend(["-C", self.cc])
        if self.window:
            cmd.extend(["-w", str(self.window)])
        if self.streams == 1 and self.cpu:
            cmd.extend(["-A", self.cpu + ("," + self.remote_cpu if self.remote_cpu else "")])
        if self.per_stream_bps:
            cmd.extend(["-b", str(self.per_stream_bps)])
        return cmd


def summarize(cfg, samples, errors, o, target, reference):
    result = dict(streams=cfg.streams, settings=asdict(cfg), ok=bool(samples),
                  samples=len(samples), errors=errors, runs=samples, target_mbps=target)
    if not samples:
        result.update(verdict="failed", reasons=["没有成功样本"], score=0, quality_ok=False)
        return result
    for key in ("bandwidth_mbps", "retransmits", "retrans_rate_pct", "bytes_sent", "est_segments"):
        values = [s[key] for s in samples]
        result[key] = statistics.median(values) if None not in values else None
    bw = result["bandwidth_mbps"]
    lows = [s["p10_mbps"] for s in samples]
    worst = max(s["retrans_rate_pct"] for s in samples) if result["retrans_rate_pct"] is not None else None
    floor = min(s["bandwidth_mbps"] for s in samples)
    stability = min(100, 100 * min(floor, min(lows)) / bw) if None not in lows else None
    retention = 100 * bw / reference if reference else None
    cc = {s["sender_cc"] for s in samples}
    actual = next(iter(cc)) if len(cc) == 1 else None
    missing, bad = [], []
    if errors:
        missing.append("部分测次失败")
    if worst is None:
        missing.append("发送端重传统计不完整")
    elif worst > o.retrans_threshold:
        bad.append("最差重传率超限")
    if o.peak:
        if len(cc) > 1:
            missing.append("多次测试的发送端算法不一致")
        if stability is None:
            missing.append("有效秒级统计不足")
        elif stability < o.min_stability:
            bad.append("吞吐波动超限")
    quality_ok = not (bad or missing)
    if target and bw < target:
        bad.append("接收吞吐不足")
    if retention is not None and retention < o.min_retention:
        bad.append("相对平峰吞吐下降过多")
    if o.peak and not target:
        missing.append("未提供实际带宽")
    if o.peak and len(samples) < 3:
        missing.append("正式验收需至少 3 次成功测量")
    verdict = "unmet" if bad else "inconclusive" if missing else "passed"
    factor = max(0, 1 - o.retrans_penalty * worst/100) if worst is not None else 0.5
    score = bw * factor * (stability / 100 if stability is not None and o.peak else 1)
    result.update(worst_retrans_pct=worst, min_mbps=floor, stability_pct=stability,
                  retention_ok=retention is None or retention >= o.min_retention,
                  retention_pct=retention, effective_congestion=actual, quality_ok=quality_ok,
                  score=score, verdict=verdict, reasons=bad + missing)
    return result


def rank(result):
    """Do not let extra throughput cancel a failed quality gate."""
    if not result.get("ok"):
        return (-1,)
    bw = result["bandwidth_mbps"]
    meets_speed = bw >= result["target_mbps"] and result["retention_ok"]
    return (int(result["quality_ok"] and meets_speed),
            int(result["quality_ok"]), int(not result["errors"]),
            int(result["worst_retrans_pct"] is not None), result["score"], bw,
            -result["streams"])


def describe(r):
    if not r.get("ok"):
        return f'{r["streams"]} 流失败'
    def fmt(n, digits=2):
        return "未知" if n is None else f"{n:.{digits}f}%"
    cfg = r["settings"]
    return (f'{r["streams"]} 流  {r["bandwidth_mbps"]:.2f} Mbps  '
            f'最差重传 {fmt(r["worst_retrans_pct"], 4)}  稳定度 {fmt(r["stability_pct"])}  '
            f'算法 {r["effective_congestion"] or "未知"}  窗口 {cfg["window"] or "自动"}  '
            f'总限速 {cfg["per_stream_bps"]*r["streams"]/1e6:g} Mbps（0 表示不限）')


def parallel_steps(maximum):
    return sorted({n for n in (2, 4, 8, 16, 32, maximum) if 2 <= n <= maximum})


def check_baseline(o):
    if not o.baseline:
        return {}
    if not o.peak or not o.bandwidth:
        raise ValueError("--baseline 需要 --peak 和 --bandwidth")
    data = json.loads(Path(o.baseline).read_text(encoding="utf-8"))
    keys = ("server", "port", "direction", "bandwidth", "max_parallel", "mss", "duration", "repeats")
    if data.get("mode") != "peak" or any(data.get(k) != getattr(o, k) for k in keys):
        raise ValueError("平峰记录的服务器、方向、带宽、最大并发、MSS、时长或次数不一致")
    for name in (["single", "multi"] if o.max_parallel > 1 else ["single"]):
        ref = data.get(name) or {}
        if (not ref.get("ok") or not ref.get("quality_ok") or ref.get("samples", 0) < 3
                or not number(ref.get("bandwidth_mbps")) or ref["bandwidth_mbps"] <= 0):
            raise ValueError("平峰记录缺少稳定且低重传的有效结果: " + name)
    return data


class Benchmark:
    def __init__(self, opts, baseline):
        self.o = opts
        self.baseline = baseline
        self.progress = dict(started=now(), pid=os.getppid(), server=opts.server, port=opts.port,
                             duration=opts.duration, repeats=opts.repeats, status="running", results=[])
        self.trials = []
        self.finals = []
        self.probe = {}
        self.scan = opts.peak or opts.scan_cc or opts.scan_window or opts.scan_cpu
        # Never use measured throughput itself as the product acceptance target.
        self.capacity = opts.bandwidth or (0 if opts.peak else opts.nic_speed if self.scan else 0)

    def target(self, n):
        pct = self.o.single_target if n == 1 and self.o.peak else self.o.target_utilization
        return self.capacity * pct / 100

    def update(self, **changes):
        self.progress.update(changes, last_update=now())
        atomic(self.o.state_dir / "progress.json", self.progress)

    def sample(self, cfg, seconds, omit=2):
        cmd = cfg.args(self.o, seconds, omit)
        try:
            p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               text=True, errors="replace", timeout=min(seconds + omit + 30, getattr(self, 'sample_timeout', math.inf)))
        except subprocess.TimeoutExpired as exc:
            raise ValueError("iperf3 超时") from exc
        try:
            doc = json.loads(p.stdout)
        except ValueError as exc:
            raise ValueError((p.stderr.strip() or "无法解析 iperf3 JSON")[:350]) from exc
        if p.returncode != 0:
            raise ValueError(str(doc.get("error") or p.stderr or "iperf3 失败")[:350])
        reverse = ((doc.get("start") or {}).get("test_start") or {}).get("reverse")
        if reverse is not None and reverse != int(self.o.direction == "reverse"):
            raise ValueError("实际传输方向与请求不一致")
        if self.o.verbose:
            atomic(self.o.log_dir / f"last-iperf3-{cfg.streams}.json", doc)
        return parse_sample(doc, cfg.streams, self.o.mss, cfg.cc, seconds)

    def point(self, cfg, final=False):
        o = self.o
        seconds, count = (o.duration, o.repeats) if final else (o.scan_time, o.scan_repeats)
        label = "复测" if final else "筛选"
        samples, errors = [], []
        for i in range(count):
            if i > 0:
                time.sleep(1)
            try:
                samples.append(self.sample(cfg, seconds))
            except (ValueError, AttributeError, TypeError, OverflowError) as exc:
                errors.append(str(exc)[:350])
                log(f"  {label} {cfg.streams} 流 第 {i+1} 次失败: {errors[-1]}")
        ref = self.baseline.get("single" if cfg.streams == 1 else "multi", {})
        result = summarize(cfg, samples, errors, o, self.target(cfg.streams), ref.get("bandwidth_mbps"))
        result["argv"] = cfg.args(o, seconds)
        result["phase"] = "final" if final else "scan"
        if not final:
            # A quick screening point cannot certify a link.
            result.pop("verdict", None)
            result.pop("reasons", None)
        (self.finals if final else self.trials).append(result)
        log(f"  {label}  " + describe(result))
        self.progress["results"].append({k: v for k, v in result.items() if k not in ("runs", "argv")})
        self.update()
        return result

    def windows(self, n):
        o = self.o
        cap = window_cap(n, size(o.window_max))
        if not cap:
            if o.window:
                log("缓冲或可用内存不足，改用内核自动窗口")
            return [0]
        if o.window:
            requested = size(o.window)
            if requested > cap:
                log(f"{n} 流手动窗口按内存和内核上限收紧为 {cap} 字节")
            return [min(cap, requested)]
        if o.window_list and (o.scan_window or o.peak):
            values = [size(s) for s in o.window_list.split(",")]
        else:
            bw = o.bandwidth or min(o.nic_speed or math.inf, self.probe["bandwidth_mbps"] * 2)
            bdp = bw * 125 * o.rtt / n
            if o.scan_window:
                values = [bdp * f for f in (0.5, 1, 1.5, 2, 3)] if bdp else [4*MIB, 16*MIB, 64*MIB]
            elif o.peak:
                values = [bdp * 2] if bdp else []
            else:
                return [min(cap, max(256*1024, int(bdp * 2)))] if bdp else [0]
        return [0] + sorted({min(cap, max(256*1024, int(v))) for v in values})

    def select(self, n):
        """Compare CC, windows and pacing per stream count. No host-wide switches."""
        o = self.o
        windows = self.windows(n)
        local = o.cpu or (o.cpus[0] if o.cpus and (not o.peak or o.remote_cpu) else "")
        remote = o.remote_cpu or (o.remote_cpus[0] if o.remote_cpus and not o.peak else "")
        base = Setting(n, window=windows[0], cpu=local if n == 1 else "",
                       remote_cpu=remote if n == 1 else "", zerocopy=not o.no_zerocopy)
        if not self.scan:
            return self.point(base, True)
        candidates = {}

        def attempt(cfg):
            if cfg not in candidates:
                candidates[cfg] = self.point(cfg)
            return candidates[cfg]

        def winner():
            return max(candidates, key=lambda s: rank(candidates[s]))

        original = attempt(base)
        if not original["ok"] and base.zerocopy:
            base = replace(base, zerocopy=False)
            original = attempt(base)
        if not original["ok"] and (base.cpu or base.window) and not (o.cpu or o.remote_cpu or o.window):
            base = Setting(n, zerocopy=False)
            original = attempt(base)
        if o.scan_cc or o.peak:
            for name in dict.fromkeys(o.congestion_list.split(",")):
                if name and name != original.get("effective_congestion"):
                    attempt(replace(base, cc=name))
        choice = winner()
        for win in windows:
            attempt(replace(choice, window=win))
        if n == 1 and o.scan_cpu:
            choice = winner()
            for cpu in o.cpus:
                attempt(replace(choice, cpu=cpu))
            choice = winner()
            if choice.cpu or o.cpus:
                for cpu in o.remote_cpus:
                    attempt(replace(choice, cpu=choice.cpu or o.cpus[0], remote_cpu=cpu))
        if o.peak and not o.no_pacing:
            # Try pacing only if the unrestricted result has a quality problem.
            # iperf3 -b is PER STREAM. Do not multiply the line rate by -P.
            healthy = [r for r in candidates.values() if r["ok"] and r["quality_ok"]]
            viable = [s for s, r in candidates.items() if r["ok"] and r["worst_retrans_pct"] is not None]
            if viable and not any(r["bandwidth_mbps"] >= self.target(n) and r["retention_ok"]
                                  for r in healthy):
                fastest = max(viable, key=lambda s: candidates[s]["bandwidth_mbps"])
                if not candidates[fastest]["quality_ok"]:
                    rate = min(candidates[fastest]["bandwidth_mbps"], o.bandwidth or math.inf)
                    for fraction in (0.97, 0.92, 0.85):
                        paced = replace(fastest, per_stream_bps=max(1, int(rate * 1e6 * fraction / n)))
                        if attempt(paced)["quality_ok"]:
                            break
        return candidates[winner()]

    def confirm(self, shortlist):
        if not self.scan:
            return max(shortlist, key=rank)
        ordered = sorted((r for r in shortlist if r["ok"]), key=rank, reverse=True)
        if not ordered:
            return self.point(Setting(**shortlist[0]["settings"]), True)
        best = self.point(Setting(**ordered[0]["settings"]), True)
        # A transient spike in a short test can pick the wrong flow count.
        if self.o.peak and (not best["quality_ok"] or not best["retention_ok"]
                            or best.get("bandwidth_mbps", 0) < best["target_mbps"]):
            # Congestion may start after screening. One bounded, full-duration
            # paced retry can catch this without chasing a fluctuating link.
            cfg = Setting(**best["settings"])
            if (not self.o.no_pacing and not cfg.per_stream_bps and not best["quality_ok"]
                    and best.get("worst_retrans_pct") is not None and not best["errors"]):
                rate = min(best["bandwidth_mbps"], self.o.bandwidth or math.inf)
                paced = replace(cfg, per_stream_bps=max(1, int(rate * 0.97 * 1e6 / cfg.streams)))
                other = self.point(paced, True)
                return max((best, other), key=rank)
            fallback = ordered[1:2]
            if not fallback:
                fallback = sorted((r for r in self.trials if r["ok"] and r["streams"] == best["streams"]
                                   and r["settings"] != best["settings"]), key=rank, reverse=True)[:1]
            if fallback:
                other = self.point(Setting(**fallback[0]["settings"]), True)
                best = max((best, other), key=rank)
        return best

    def run(self):
        o = self.o
        self.update()
        log(f"测试 {o.server}:{o.port}  {o.direction}  最大 {o.max_parallel} 流")
        self.probe = self.sample(Setting(1, zerocopy=False), 4, omit=1)
        version = self.probe.get("client_version") or ""
        ver = re.search(r"iperf(?:3)?\s+(\d+)\.(\d+)", version)
        if ver and tuple(map(int, ver.groups())) < (3, 16) and o.max_parallel > 1:
            log("本机 iperf3 早于 3.16，多流测试不能充分利用多个 CPU 核，建议两端升级")
        if o.peak:
            log(f"单流目标 {self.target(1):g} Mbps，多流目标 {self.target(2):g} Mbps，"
                f"重传上限 {o.retrans_threshold:g}%，稳定度下限 {o.min_stability:g}%")
            if not o.bandwidth:
                log("未指定 --bandwidth，只能筛选配置，不能通过速度验收")
        single = self.confirm([self.select(1)])
        multi = None
        stop = "single-only"
        if o.max_parallel > 1:
            if (not o.peak and self.scan and self.target(1) and single["quality_ok"]
                    and single["bandwidth_mbps"] >= self.target(1)):
                stop = "single-stream-target-reached"
            else:
                options = []
                stop = "parallel-search-exhausted"
                for n in parallel_steps(o.max_parallel):
                    result = self.select(n)
                    options.append(result)
                    if not o.peak and result["ok"]:
                        if self.target(n) and result["quality_ok"] and result["bandwidth_mbps"] >= self.target(n):
                            stop = "multi-stream-target-reached"
                            break
                        if result["worst_retrans_pct"] is not None and result["worst_retrans_pct"] > o.retrans_threshold:
                            stop = "high-retransmission"
                            break
                multi = self.confirm(options)
        groups = [single] + ([multi] if multi else [])
        best = max((r for r in groups if r["ok"]), key=rank, default=None)
        state = metadata(o)
        status = "ok" if best else "failed"
        if o.peak:
            status = next(s for s in ("failed", "unmet", "inconclusive", "passed")
                          if any(r["verdict"] == s for r in groups))
        state.update(status=status, single=single, multi=multi, best=best,
                     all=self.finals, trials=self.trials, probe=self.probe, started=self.progress["started"],
                     best_congestion=single["settings"]["cc"] or "default",
                     effective_congestion=single.get("effective_congestion"),
                     best_window=single["settings"]["window"] or "auto",
                     best_cpu_local=single["settings"]["cpu"], best_cpu_remote=single["settings"]["remote_cpu"],
                     optimization=dict(strategy=state["mode"], nic_speed_mbps=o.nic_speed,
                                       target_mbps=self.target(2), single_target_mbps=self.target(1),
                                       stop_reason=stop, retrans_threshold_pct=o.retrans_threshold,
                                       min_stability_pct=o.min_stability if o.peak else None,
                                       baseline_time=self.baseline.get("timestamp"),
                                       min_retention_pct=o.min_retention if self.baseline else None))
        if status == "failed":
            state["error"] = "无有效正式结果，检查失败分组的 errors"
        for r in groups:
            log("正式结果  " + describe(r))
            if r.get("retention_pct") is not None:
                log(f'  平峰吞吐保留率 {r["retention_pct"]:.2f}%')
            if o.peak and r["reasons"]:
                log("  " + "，".join(r["reasons"]))
        if o.peak:
            label = {"passed": "通过", "failed": "测试失败", "unmet": "未通过", "inconclusive": "证据不足"}
            scope = "单流和多流" if multi else "仅单流"
            log(f"本时段{scope}验收结果  {label[status]}")
        return state


def metadata(o):
    return dict(timestamp=now(), server=o.server, port=o.port, direction=o.direction,
                mode="peak" if o.peak else "adaptive" if o.scan_cc or o.scan_window or o.scan_cpu else "bench",
                profile=o.profile, bandwidth=o.bandwidth, duration=o.duration, repeats=o.repeats,
                max_parallel=o.max_parallel, mss=o.mss, retrans_estimated=True,
                sender="server" if o.direction == "reverse" else "client",
                interval_source="receiver" if o.direction == "reverse" else "sender",
                idle_rtt_ms=o.rtt or None, single=None, multi=None, best=None, all=[])


def cli():
    p = argparse.ArgumentParser(allow_abbrev=False)
    p.add_argument("--server", required=True)
    p.add_argument("--direction", choices=("reverse", "forward"), default="reverse")
    p.add_argument("--profile", default="aggressive")
    p.add_argument("--state-dir", required=True, type=Path)
    p.add_argument("--log-dir", required=True, type=Path)
    for key, default in [("port", 5201), ("duration", 30), ("repeats", 3), ("max-parallel", 8),
                         ("scan-time", 10), ("scan-repeats", 1), ("bandwidth", 0),
                         ("nic-speed", 0), ("mss", 1448)]:
        p.add_argument("--" + key, type=int, default=default)
    for key, default in [("target-utilization", 90), ("single-target", 80), ("min-stability", 85),
                         ("min-retention", 85), ("retrans-threshold", 0.1), ("retrans-penalty", 10), ("rtt", 0)]:
        p.add_argument("--" + key, type=float, default=default)
    for key in ("scan-cc", "scan-window", "scan-cpu", "no-zerocopy", "no-pacing",
                "json", "verbose", "validate", "canary"):
        p.add_argument("--" + key, action="store_true")
    for key in ("cpu", "remote-cpu", "cpus", "remote-cpus", "window", "window-list", "baseline"):
        p.add_argument("--" + key, default="")
    p.add_argument("--window-max", default="96M")
    p.add_argument("--congestion-list", default="bbr,cubic")
    p.add_argument('--adaptive', action='store_true')
    p.add_argument('--dual', action='store_true')
    p.add_argument('--run-id')
    p.add_argument('--sysctl-file')
    p.add_argument('--preferred', default='bbr')
    p.add_argument('--max-rounds', type=int, default=3)
    p.add_argument('--max-seconds', type=int, default=1800)
    p.add_argument('--budget-mib', type=int, default=131072)
    o = p.parse_args()
    o.peak = o.profile == "peak"
    o.cpus = o.cpus.split()
    o.remote_cpus = o.remote_cpus.split()
    return o


def main():
    o = cli()
    try:
        for w in [o.window_max, o.window] + o.window_list.split(","):
            if w:
                size(w)
        baseline = check_baseline(o)
        if o.validate:
            return 0
        bench = Benchmark(o, baseline)
        if o.canary:
            data = json.loads((o.state_dir / "baseline.json").read_text(encoding="utf-8"))
            if any(data.get(k) != getattr(o, k) for k in ("server", "port", "direction")):
                raise ValueError("金丝雀检查的服务器或方向与基线不一致")
            cfg = Setting(**data["best"].get("settings", {"streams": data["best"]["streams"]}))
            print(json.dumps(bench.sample(cfg, 10)))
            return 0
        if o.adaptive:
            if not o.peak or not o.run_id or not o.sysctl_file:
                raise ValueError("缺少系统调优参数")
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            import iperf3_optimize
            result = iperf3_optimize.run(o, bench, sys.modules[__name__])
        else:
            result = bench.run()
    except (OSError, ValueError, TypeError, KeyError, AttributeError, OverflowError) as exc:
        log(f"测速失败: {exc}")
        if o.validate or o.canary:
            return 1
        result = dict(metadata(o), status="failed", error=str(exc))
    atomic(o.state_dir / "state.json", result)
    if "bench" in locals():
        bench.update(status="failed" if result["status"] == "failed" else "finished",
                     verdict=result["status"], finished=now(), best=result["best"])
    log(f'报告已保存到 {o.state_dir / "state.json"}')
    if o.json and not o.adaptive:
        print(json.dumps(result, ensure_ascii=False, indent=2, allow_nan=False))
    return EXIT[result["status"]]


if __name__ == "__main__":
    sys.exit(main())
