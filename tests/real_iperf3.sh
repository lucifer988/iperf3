#!/usr/bin/env bash
# Optional end-to-end compatibility check. Only 127.0.0.1, no sysctl or SSH.
set -euo pipefail
cd "$(dirname "$0")/.."
for bin in iperf3 python3 jq; do
    command -v "$bin" >/dev/null || { echo "跳过，环境缺少 $bin" >&2; exit 77; }
done
work=$(mktemp -d)
pid=""
cleanup() {
    if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT
export IPERF3_TUNE_STATE_DIR="$work/state" IPERF3_TUNE_CONFIG_DIR="$work/config" IPERF3_TUNE_LOG_DIR="$work/log"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
iperf3 -s -B 127.0.0.1 -p "$port" >"$work/server.log" 2>&1 &
pid=$!
sleep 1
kill -0 "$pid" || { cat "$work/server.log" >&2; exit 1; }
for direction in reverse forward; do
    # A single round with no declared line speed must never certify the path.
    rc=0
    bash ./iperf3-tune.sh bench --peak --server 127.0.0.1 --port "$port" \
        --direction "$direction" --max-parallel 2 --scan-time 3 --time 5 --repeats 1 \
        --no-pacing --no-zerocopy --json > "$work/result.json" || rc=$?
    [[ "$rc" == 2 || "$rc" == 3 ]]
    jq -e --arg dir "$direction" '
        .direction == $dir and .single.ok and .multi.ok and .single.streams == 1
        and .multi.streams == 2 and .single.bandwidth_mbps > 0 and .multi.bandwidth_mbps > 0
        and .status != "passed" and .single.samples == 1 and .multi.samples == 1
    ' "$work/result.json" >/dev/null
done
echo "通过本机 iperf3 双向兼容性检查。此项不验证公网性能。"

