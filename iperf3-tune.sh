#!/usr/bin/env bash
# iperf3-tune 3.2.0 — Linux TCP 调优与测量
# peak 为可选档。测速使用独立连接，系统设置仅由 tune / optimize 应用。
# 单流、多流和时段对比的测量规则详见 README.md。

set -Eeuo pipefail
shopt -s nullglob

# ---------------------------------------------------------------------------
# 常量
# ---------------------------------------------------------------------------
readonly VERSION="3.2.0"
export LC_NUMERIC=C
readonly SCRIPT_PATH="${BASH_SOURCE[0]}"
readonly SCRIPT_NAME="$(basename "${SCRIPT_PATH}")"

readonly ENGINE="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)/iperf3_bench.py"
readonly ADAPTER="$(dirname "$ENGINE")/iperf3_optimize.py"
MAX_ROUNDS=3
MAX_SECONDS=1800
BUDGET_MIB=131072
ADAPT_ID=""
if [[ $EUID -ne 0 ]]; then
    _home="${XDG_STATE_HOME:-${HOME:-.}/.local/state}/iperf3-tune"
    : "${IPERF3_TUNE_CONFIG_DIR:=$_home/config}" "${IPERF3_TUNE_STATE_DIR:=$_home}" "${IPERF3_TUNE_LOG_DIR:=$_home/log}"
fi
readonly CONFIG_DIR="${IPERF3_TUNE_CONFIG_DIR:-/etc/iperf3-tune}"
readonly STATE_DIR="${IPERF3_TUNE_STATE_DIR:-/var/lib/iperf3-tune}"
readonly LOG_DIR="${IPERF3_TUNE_LOG_DIR:-/var/log/iperf3-tune}"

readonly SYSCTL_FILE="/etc/sysctl.d/99-iperf3-tune.conf"
readonly SYSCTL_BACKUP="${STATE_DIR}/sysctl.before.txt"
readonly NIC_BACKUP="${STATE_DIR}/nic.before.json"
readonly STATE_FILE="${STATE_DIR}/state.json"
readonly PROGRESS_FILE="${STATE_DIR}/progress.json"
readonly PID_FILE="${STATE_DIR}/iperf3-tune.pid"

# 颜色 (仅 stderr 是 tty 时启用)
if [[ -t 2 ]]; then
    C_RED=$'\033[0;31m'; C_GREEN=$'\033[0;32m'; C_YELLOW=$'\033[0;33m'
    C_BLUE=$'\033[0;34m'; C_CYAN=$'\033[0;36m'; C_BOLD=$'\033[1m'; C_RESET=$'\033[0m'
else
    C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_CYAN=""; C_BOLD=""; C_RESET=""
fi

# ---------------------------------------------------------------------------
# 全局参数 (parse_args 填充)
# ---------------------------------------------------------------------------
CMD=""
SERVER=""
PORT=5201
DURATION=30
REPEATS=3
MAX_PARALLEL=32
PROFILE="aggressive"        # peak | balanced | aggressive | extreme
DIRECTION="reverse"         # reverse(下行) | forward(上行)
CONGESTION="bbr"
MSS=1448

# ---- v2.4.0: 单流优化相关 ----
WINDOW=""                  # 手动 TCP 窗口 (如 96M); 空=按 BDP 自动计算
WINDOW_MAX="96M"           # v2.9.3: 绝对上限 96M — 够单流在高 RTT 下打满 ~2G (2Gbit×200ms≈48MB BDP×2)
                           #         实际还会被"内核 wmem/rmem 上限"和"内存感知上限"进一步夹小
BANDWIDTH=0                # 链路容量提示 Mbit/s, 用于自动算窗口; 0=用 NIC 标称速率
MTU=""                     # 设置网卡 MTU (如 9000 开 jumbo frame); 空=不改
PIN_CPU=""                 # 单流绑定的 本机 CPU 核; 空=自动取 NIC 所在 NUMA node
REMOTE_PIN_CPU=""          # 单流绑定的 远端(server) CPU 核; 经 iperf3 -A n,m 下发; 空=按需自动/不绑
ZEROCOPY=1                 # iperf3 -Z 零拷贝 (默认开, 单流省 CPU)
SINGLE_ONLY=0              # 仅测单流 (等价 --max-parallel 1)
# ---- v2.5.0: 单流自动寻优 (扫描) ----
SCAN_WINDOW=0              # 扫描多个 TCP 窗口取最优
SCAN_CONGESTION=0          # 扫描多个拥塞算法取最优 (作用在发送端)
SCAN_CPU=0                 # 扫描多个 CPU 核取最优 (先本机后远端)
SCAN_ALL=0                 # 等价同时开三个扫描
WINDOW_LIST=""             # 自定义窗口列表 (逗号分隔, 如 32M,64M,128M); 空=按 BDP 生成
CONGESTION_LIST=""         # 自定义拥塞算法列表 (逗号分隔); 空=默认算法、bbr 和 cubic
SCAN_TIME=10               # 扫描阶段每次测试时长 (比正式短, 加快寻优)
SCAN_REPEATS=1             # 扫描阶段每点重复次数

RETRANS_THRESHOLD=3.0
RETRANS_PENALTY=10.0
TARGET_UTILIZATION=85       # NIC 利用率闭环目标百分比 (scan 模式)

SSH_HOST=""
SSH_USER="root"
SSH_KEY=""
SSH_PASS=""
SSH_PASS_FILE=""
SSH_PORT=22
SUDO_PASS=""
SUDO_PASS_FILE=""
SUDO_ASK_PASS=0

INTERACTIVE=1
ASSUME_YES=0
VERBOSE=0
JSON_OUT=0
DETACH=0
# v2.7.0: 自动安装默认关闭 (生产安全). 需要时显式 --auto-install 才会动包管理器
AUTO_INSTALL=0
DRY_RUN=0                   # v2.7.0: 预演模式, 只打印不实际改系统
STOP_IRQBALANCE=1          # 调优时是否停 irqbalance (rollback 会恢复); --no-stop-irqbalance 关
# v2.9.0: 网卡硬件调优开关
NIC_TUNE=1                 # 是否调网卡硬件 (offload/ring/RPS/XPS/IRQ); --no-nic-tune 只调 sysctl
ENABLE_LRO=0              # 是否开启 LRO (默认关: 对转发/桥接/虚拟化/抓包不友好); --enable-lro 开
SSH_ASK_PASS=0             # v2.7.0: 交互式读取 SSH 密码 (不进 history/argv)
SSH_REACHABLE=-1           # SSH 可达性缓存: -1 未检测 / 0 不可达 / 1 可达 (内部用)
REMOTE_SUDO_MODE="unknown" # 远端提权模式: root | sudo-nopass | sudo-pass | none | unknown
REMOTE_IPERF3_STARTED=0      # 本次流程是否临时拉起了远端 iperf3 -s
_SSH_PASS_TMP=""           # 内部: --ssh-ask-pass 生成的临时密码文件, 退出时清理
PRIMARY_IFACE="${PRIMARY_IFACE:-}"
SINGLE_TARGET=80
MIN_STABILITY=85
MIN_RETENTION=85
PEAK_BASELINE=""
NO_PACING=0

# ---------------------------------------------------------------------------
# 日志
_ts() { date '+%Y-%m-%d %H:%M:%S'; }
log()  { printf '%s[%s]%s %s\n' "${C_CYAN}"   "$(_ts)" "${C_RESET}" "$*" >&2; }
ok()   { printf '%s[%s] ✓%s %s\n' "${C_GREEN}"  "$(_ts)" "${C_RESET}" "$*" >&2; }
warn() { printf '%s[%s] ⚠%s %s\n' "${C_YELLOW}" "$(_ts)" "${C_RESET}" "$*" >&2; }
err()  { printf '%s[%s] ✗%s %s\n' "${C_RED}"    "$(_ts)" "${C_RESET}" "$*" >&2; }
die()  { err "$*"; exit 1; }
vlog() { [[ $VERBOSE -eq 1 ]] && log "$@" || true; }

on_err() {
    local rc=$?
    local frames=$(( ${#BASH_LINENO[@]} - 1 ))
    if (( frames > 0 )); then
        err "脚本失败 (exit=${rc}), 调用栈:"
        local i
        for (( i=0; i<frames; i++ )); do
            local src="${BASH_SOURCE[i+1]:-?}"
            local fn="${FUNCNAME[i+1]:-main}"
            local ln="${BASH_LINENO[i]:-?}"
            printf '  at %s (%s:%s)\n' "$fn" "$src" "$ln" >&2
        done
    else
        err "脚本失败 (exit=${rc}) 于第 ${BASH_LINENO[0]:-?} 行"
    fi
    exit "$rc"
}
trap on_err ERR

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------
require_root() {
    [[ $EUID -eq 0 ]] || die "需要 root: sudo $SCRIPT_NAME $*"
}

# v2.9.0: 检测系统是否用 systemd (守护进程的 timer 安装/卸载需要它)
have_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

# v2.9.5: 可靠判断 sysctl 是否真的可写 (直接判断 /proc/sys/net 目录 -w 不可靠, 会误报)。
# 做法: 把一个标量 sysctl 原样写回 (无副作用), 成功即可写。
sysctl_writable() {
    command -v sysctl >/dev/null 2>&1 || return 1
    local cur
    cur=$(sysctl -n net.core.somaxconn 2>/dev/null) || return 1
    [[ "$cur" =~ ^[0-9]+$ ]] || return 1
    sysctl -w "net.core.somaxconn=${cur}" >/dev/null 2>&1
}

# v2.7.0: 退出时清理临时密码文件 (--ssh-ask-pass 及 --detach 转存的密码文件)
_cleanup_tmp() {
    [[ -n "${_SSH_PASS_TMP:-}" && -f "${_SSH_PASS_TMP}" ]] && rm -f "${_SSH_PASS_TMP}" 2>/dev/null || true
    [[ -n "${_SUDO_PASS_TMP:-}" && -f "${_SUDO_PASS_TMP}" ]] && rm -f "${_SUDO_PASS_TMP}" 2>/dev/null || true
    [[ -n "${IPERF3_TUNE_DETACH_PWFILE:-}" && -f "${IPERF3_TUNE_DETACH_PWFILE}" ]] && rm -f "${IPERF3_TUNE_DETACH_PWFILE}" 2>/dev/null || true
    [[ -n "${IPERF3_TUNE_DETACH_SUDO_PWFILE:-}" && -f "${IPERF3_TUNE_DETACH_SUDO_PWFILE}" ]] && rm -f "${IPERF3_TUNE_DETACH_SUDO_PWFILE}" 2>/dev/null || true
    return 0
}
trap _cleanup_tmp EXIT

# v2.7.0: 哪些命令会修改系统 (需要 root + 改前确认)
cmd_mutates_system() {
    case "$1" in
        tune|optimize|rollback|recover) return 0 ;;
        *) return 1 ;;
    esac
}

# v2.7.0: 启动期统一环境检查. 一次性给出清晰、可操作的报错, 不再中途崩溃打印调用栈。
preflight_check() {
    local cmd="$1"

    # 1) 仅支持 Linux (依赖 sysctl / ethtool / procfs / sysfs)
    local os; os="$(uname -s 2>/dev/null || echo unknown)"
    if [[ "$os" != "Linux" ]]; then
        die "本工具依赖 Linux 的 sysctl / procfs / sysfs / ethtool, 不支持当前系统: ${os}"
    fi

    # 2) bash >= 4 (用到关联数组 / mapfile)
    if (( BASH_VERSINFO[0] < 4 )); then
        die "需要 bash >= 4 (当前 ${BASH_VERSION}); macOS 自带 bash 3.2 不支持"
    fi

    # 3) 改系统的命令需要 root
    if [[ $DRY_RUN -ne 1 ]] && cmd_mutates_system "$cmd"; then
        if [[ $EUID -ne 0 ]]; then
            die "命令 '${cmd}' 会修改系统配置, 需要 root: sudo $SCRIPT_NAME ${cmd} ..."
        fi
        if [[ "$cmd" == "tune" || "$cmd" == "optimize" ]]; then
            if [[ ! -d /sys/class/net ]]; then
                warn "/sys/class/net 不存在或不完整: 网卡相关优化将被跳过"
            fi
        fi
    fi
    return 0
}

# v2.7.0: 改系统前的统一确认。--yes 跳过; 非交互(无 tty)且无 --yes 时直接拒绝, 不静默执行。
# 用法: confirm_or_die "操作描述" "影响项1" "影响项2" ...
confirm_or_die() {
    local title="$1"; shift
    [[ $ASSUME_YES -eq 1 ]] && return 0
    [[ $DRY_RUN -eq 1 ]] && return 0   # 预演不改系统, 无需确认

    warn "${C_BOLD}${title}${C_RESET}"
    local item
    for item in "$@"; do
        printf '       - %s\n' "$item" >&2
    done

    if [[ ! -t 0 ]]; then
        die "非交互环境 (无 tty)。如确认执行上述修改, 请显式加 --yes"
    fi
    local ans
    read -rp "继续? [y/N]: " ans
    [[ "$ans" =~ ^[Yy]$ ]] || die "用户取消"
    return 0
}

# v2.7.0: 预演守卫。DRY_RUN 时打印动作并返回 0 (调用方应据此跳过真正的修改)。
# 用法: if dry_skip "将设置 MTU=9000"; then return; fi
dry_skip() {
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '%s[dry-run]%s 将执行: %s\n' "${C_YELLOW}" "${C_RESET}" "$*" >&2
        return 0
    fi
    return 1
}

num_gt() { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a+0 > b+0)}'; }
num_lt() { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a+0 < b+0)}'; }
num_ge() { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a+0 >= b+0)}'; }
num_le() { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a+0 <= b+0)}'; }

# ---------------------------------------------------------------------------
# v2.9.0: Linux cpumask 生成 (逗号分组的 32bit 十六进制, 高位组在前)
#   bash 的 $((1<<n)) 在 64 核及以上会溢出/回绕, 内核 rps_cpus/xps_cpus/smp_affinity
#   也要求 >32 CPU 用逗号分组写法 (如 "ffffffff,ffffffff" 表示 64 位全置位)。
# ---------------------------------------------------------------------------
# 置位 [0, n) 的所有 CPU 位
cpu_mask_all() {
    awk -v n="$1" 'BEGIN{
        if(n+0<=0){print "0"; exit}
        groups=int((n+31)/32); out="";
        for(g=groups-1; g>=0; g--){
            lo=g*32; cnt=n-lo; if(cnt>32)cnt=32;
            if(cnt<=0)val=0; else if(cnt>=32)val=4294967295; else val=(2^cnt)-1;
            out = out (g<groups-1 ? "," : "") sprintf("%x", val);
        }
        print out;
    }'
}
# 只置位单个 CPU c (总核数 n 决定分组宽度)
cpu_mask_single() {
    awk -v c="$1" -v n="$2" 'function p2(e,  r,i){r=1;for(i=0;i<e;i++)r*=2;return r}
    BEGIN{
        if(n+0<=0)n=c+1;
        groups=int((n+31)/32); if(groups<1)groups=1;
        tgt=int(c/32); bit=c%32; out="";
        for(g=groups-1; g>=0; g--){
            val=(g==tgt)? p2(bit) : 0;
            out = out (g<groups-1 ? "," : "") sprintf("%x", val);
        }
        print out;
    }'
}

# v2.9.0: 我们会改动的网卡 offload 特性: 短名(ethtool -K 用) -> 长名(ethtool -k 显示用)
# 备份/还原据此精确定位, 避免把 ethtool -k 的长名误传给 ethtool -K。
readonly NIC_OFFLOAD_SHORT="gro tso gso sg rx tx rxhash rxvlan txvlan lro"
_nic_offload_long() {
    case "$1" in
        gro)    echo "generic-receive-offload" ;;
        tso)    echo "tcp-segmentation-offload" ;;
        gso)    echo "generic-segmentation-offload" ;;
        sg)     echo "scatter-gather" ;;
        rx)     echo "rx-checksumming" ;;
        tx)     echo "tx-checksumming" ;;
        rxhash) echo "receive-hashing" ;;
        rxvlan) echo "rx-vlan-offload" ;;
        txvlan) echo "tx-vlan-offload" ;;
        lro)    echo "large-receive-offload" ;;
        *)      echo "" ;;
    esac
}
# 读某特性当前 on/off (读不到回显空)
_nic_feat_state() {
    local iface="$1" long="$2"
    ethtool -k "$iface" 2>/dev/null | awk -F': ' -v f="$long" '
        $1==f { v=$2; sub(/ \[fixed\]/,"",v); gsub(/ /,"",v); print v; exit }'
}

# ---------------------------------------------------------------------------
# ★ 多发行版自动安装依赖 (v2.3.0 新增)
# ---------------------------------------------------------------------------

# 探测发行版与包管理器, 输出 "distro|pkg_mgr"
detect_distro() {
    local distro="unknown" pkg_mgr=""

    # 解析 /etc/os-release 而不是 source 它. 原因:
    # 1) 文件里的 VERSION="..." 会与脚本顶部的 `readonly VERSION` 冲突, 报
    #    "VERSION: readonly variable" 并中断后续赋值, 让 ID/ID_LIKE 拿不到
    # 2) 其他变量 (HOME_URL, BUG_REPORT_URL...) 也会污染脚本命名空间
    _read_os_release_field() {
        awk -v key="$1" -F= '
            $1 == key {
                v = $0; sub(/^[^=]*=/, "", v); gsub(/^["'\'']|["'\'']$/, "", v)
                print v; exit
            }
        ' /etc/os-release 2>/dev/null
    }

    if [[ -r /etc/os-release ]]; then
        local _id _idlike
        _id=$(_read_os_release_field ID)
        _idlike=$(_read_os_release_field ID_LIKE)
        local id_lower="${_id,,}"
        local id_like_lower="${_idlike,,}"

        case "$id_lower" in
            debian|ubuntu|raspbian|linuxmint|kali|elementary|pop|deepin|zorin|mx|parrot|tuxedo|neon|peppermint|lmde)
                distro="debian"; pkg_mgr="apt"
                ;;
            centos|rhel|rocky|almalinux|ol|cloudlinux|scientific|virtuozzo|euleros|openeuler)
                distro="rhel"
                command -v dnf >/dev/null 2>&1 && pkg_mgr="dnf" || pkg_mgr="yum"
                ;;
            fedora)
                distro="fedora"; pkg_mgr="dnf"
                ;;
            amzn)
                distro="amazon"
                command -v dnf >/dev/null 2>&1 && pkg_mgr="dnf" || pkg_mgr="yum"
                ;;
            arch|manjaro|endeavouros|garuda|artix|arcolinux|cachyos)
                distro="arch"; pkg_mgr="pacman"
                ;;
            alpine|postmarketos)
                distro="alpine"; pkg_mgr="apk"
                ;;
            opensuse-leap|opensuse-tumbleweed|opensuse|sles|sled)
                distro="suse"; pkg_mgr="zypper"
                ;;
            gentoo)
                distro="gentoo"; pkg_mgr="emerge"
                ;;
            *)
                # ID 不识别时按 ID_LIKE 兜底
                case "$id_like_lower" in
                    *debian*|*ubuntu*) distro="debian"; pkg_mgr="apt" ;;
                    *rhel*|*fedora*|*centos*)
                        distro="rhel"
                        command -v dnf >/dev/null 2>&1 && pkg_mgr="dnf" || pkg_mgr="yum"
                        ;;
                    *arch*) distro="arch"; pkg_mgr="pacman" ;;
                    *suse*) distro="suse"; pkg_mgr="zypper" ;;
                esac
                ;;
        esac
    fi

    # 兜底: 按系统中存在的包管理器二进制判断
    if [[ -z "$pkg_mgr" ]]; then
        if command -v apt-get >/dev/null 2>&1;  then distro="debian"; pkg_mgr="apt"
        elif command -v dnf >/dev/null 2>&1;    then distro="rhel";   pkg_mgr="dnf"
        elif command -v yum >/dev/null 2>&1;    then distro="rhel";   pkg_mgr="yum"
        elif command -v pacman >/dev/null 2>&1; then distro="arch";   pkg_mgr="pacman"
        elif command -v apk >/dev/null 2>&1;    then distro="alpine"; pkg_mgr="apk"
        elif command -v zypper >/dev/null 2>&1; then distro="suse";   pkg_mgr="zypper"
        elif command -v emerge >/dev/null 2>&1; then distro="gentoo"; pkg_mgr="emerge"
        fi
    fi

    echo "${distro}|${pkg_mgr}"
}

# 将 "命令名" 转为 "包名" (各发行版不一致)
# 用法: map_pkg_name <distro> <cmd>
map_pkg_name() {
    local distro="$1" cmd="$2"
    case "$distro" in
        debian)
            case "$cmd" in
                ip|tc)    echo "iproute2" ;;
                mpstat)   echo "sysstat" ;;
                sshpass)  echo "sshpass" ;;
                ping)     echo "iputils-ping" ;;
                ss)       echo "iproute2" ;;
                *)        echo "$cmd" ;;
            esac
            ;;
        rhel|fedora|amazon)
            case "$cmd" in
                ip|tc)    echo "iproute" ;;
                mpstat)   echo "sysstat" ;;
                sshpass)  echo "sshpass" ;;
                ping)     echo "iputils" ;;
                ss)       echo "iproute" ;;
                *)        echo "$cmd" ;;
            esac
            ;;
        arch)
            case "$cmd" in
                python3) echo "python" ;;
                ip|tc|ss) echo "iproute2" ;;
                mpstat)   echo "sysstat" ;;
                sshpass)  echo "sshpass" ;;
                ping)     echo "iputils" ;;
                *)        echo "$cmd" ;;
            esac
            ;;
        alpine)
            case "$cmd" in
                ip|tc|ss) echo "iproute2" ;;
                mpstat)   echo "sysstat" ;;
                sshpass)  echo "sshpass" ;;
                ping)     echo "iputils-ping" ;;
                jq)       echo "jq" ;;
                ethtool)  echo "ethtool" ;;
                *)        echo "$cmd" ;;
            esac
            ;;
        suse)
            case "$cmd" in
                ip|tc|ss) echo "iproute2" ;;
                mpstat)   echo "sysstat" ;;
                sshpass)  echo "sshpass" ;;
                ping)     echo "iputils" ;;
                *)        echo "$cmd" ;;
            esac
            ;;
        gentoo)
            case "$cmd" in
                ip|tc|ss) echo "sys-apps/iproute2" ;;
                mpstat)   echo "app-admin/sysstat" ;;
                sshpass)  echo "net-misc/sshpass" ;;
                jq)       echo "app-misc/jq" ;;
                ethtool)  echo "sys-apps/ethtool" ;;
                iperf3)   echo "net-misc/iperf" ;;
                *)        echo "$cmd" ;;
            esac
            ;;
        *)
            echo "$cmd"
            ;;
    esac
}

# 实际执行安装. 失败返回非零.
# 用法: install_packages_with <pkg_mgr> <pkg1> <pkg2> ...
install_packages_with() {
    local pkg_mgr="$1"; shift
    local -a pkgs=("$@")
    [[ ${#pkgs[@]} -eq 0 ]] && return 0

    case "$pkg_mgr" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            # update 失败也尝试 install (网络间歇问题不应阻塞)
            apt-get update -qq >/dev/null 2>&1 || warn "apt-get update 失败, 继续 install"
            apt-get install -y -q --no-install-recommends "${pkgs[@]}"
            ;;
        dnf)
            # 尝试启用 EPEL (失败无所谓, 大多数包不在 EPEL)
            dnf install -y -q epel-release >/dev/null 2>&1 || true
            dnf install -y -q "${pkgs[@]}"
            ;;
        yum)
            yum install -y -q epel-release >/dev/null 2>&1 || true
            yum install -y -q "${pkgs[@]}"
            ;;
        pacman)
            # -Sy 同步源, --noconfirm 跳过确认, --needed 已装的跳过
            pacman -Sy --noconfirm --needed "${pkgs[@]}"
            ;;
        apk)
            apk update >/dev/null 2>&1 || true
            apk add --no-cache "${pkgs[@]}"
            ;;
        zypper)
            zypper --non-interactive refresh >/dev/null 2>&1 || true
            zypper --non-interactive install --no-recommends "${pkgs[@]}"
            ;;
        emerge)
            emerge --quiet --noreplace "${pkgs[@]}"
            ;;
        *)
            err "未支持的包管理器: $pkg_mgr"
            return 1
            ;;
    esac
}

# 自动安装一组依赖命令
# 用法: install_dependencies cmd1 cmd2 ...
install_dependencies() {
    local -a missing=("$@")
    [[ ${#missing[@]} -eq 0 ]] && return 0

    [[ $EUID -eq 0 ]] || {
        err "无 root 权限, 无法自动安装: ${missing[*]}"
        return 1
    }

    local di distro pkg_mgr
    di=$(detect_distro)
    distro="${di%%|*}"
    pkg_mgr="${di##*|}"

    if [[ -z "$pkg_mgr" ]]; then
        err "无法识别发行版或包管理器, 请手动安装: ${missing[*]}"
        return 1
    fi

    log "检测到 ${C_BOLD}${distro}${C_RESET} (${pkg_mgr}), 自动安装缺失依赖: ${missing[*]}"

    # 把 cmd 名映射到包名 (去重)
    local -a pkgs=()
    local cmd p
    declare -A seen=()
    for cmd in "${missing[@]}"; do
        p=$(map_pkg_name "$distro" "$cmd")
        if [[ -z "${seen[$p]:-}" ]]; then
            pkgs+=("$p")
            seen[$p]=1
        fi
    done

    if install_packages_with "$pkg_mgr" "${pkgs[@]}"; then
        ok "依赖安装完成: ${pkgs[*]}"
    else
        err "依赖安装失败: ${pkgs[*]}"
        err "  请手动安装后重试"
        return 1
    fi

    # 再校验一次
    local still_missing=()
    for cmd in "${missing[@]}"; do
        command -v "$cmd" >/dev/null 2>&1 || still_missing+=("$cmd")
    done
    if [[ ${#still_missing[@]} -gt 0 ]]; then
        err "下列命令仍然找不到 (包安装可能未提供它们): ${still_missing[*]}"
        return 1
    fi
    return 0
}

# 检查依赖. v2.7.0: 默认不自动安装。仅当显式 --auto-install 且 root 时才装包。
check_dependencies() {
    local need=("$@")
    if (( ${#need[@]} == 0 )); then
        need=(jq iperf3 ip awk sed grep sort tee)
        [[ "$PROFILE" == peak ]] || need+=(ethtool)
    fi

    local missing=()
    for c in "${need[@]}"; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        warn "缺少依赖: ${missing[*]}"
        if [[ $AUTO_INSTALL -eq 1 && $EUID -eq 0 ]]; then
            log "已开启 --auto-install, 尝试自动安装..."
            if install_dependencies "${missing[@]}"; then
                ok "依赖就绪"
            else
                err "自动安装失败, 请手动安装后重试:"
                _print_manual_install_hint
                exit 1
            fi
        else
            err "缺少必要依赖, 请手动安装 (生产环境默认不自动装包):"
            _print_manual_install_hint
            if [[ $EUID -eq 0 ]]; then
                err "  或显式允许脚本自动安装: 在命令后追加 ${C_BOLD}--auto-install${C_RESET}"
            fi
            exit 1
        fi
    fi

    # sshpass 是按需依赖, 仅 --ssh-pass / --ssh-pass-file / --ssh-ask-pass / --sudo-pass / --sudo-pass-file / --sudo-ask-pass 时需要
    if [[ -n "$SSH_PASS" || -n "$SSH_PASS_FILE" || -n "$SUDO_PASS" || -n "$SUDO_PASS_FILE" || $SUDO_ASK_PASS -eq 1 ]] && ! command -v sshpass >/dev/null 2>&1; then
        if [[ $AUTO_INSTALL -eq 1 && $EUID -eq 0 ]]; then
            log "需要 sshpass, 自动安装..."
            install_dependencies sshpass || die "sshpass 安装失败, 请手动安装或改用 --ssh-key"
        else
            err "SSH 密码认证需要 sshpass, 但未安装。"
            err "  手动安装 (Debian/Ubuntu): apt-get install -y sshpass"
            err "  或改用更安全的 SSH 私钥: ${C_BOLD}--ssh-key ~/.ssh/id_rsa${C_RESET}"
            die "缺少 sshpass"
        fi
    fi
}

_print_manual_install_hint() {
    err "    Debian/Ubuntu: apt-get install -y python3 jq iperf3 ethtool iproute2 sysstat"
    err "    RHEL/CentOS:   yum install -y python3 jq iperf3 ethtool iproute sysstat"
    err "    Arch:          pacman -S python jq iperf3 ethtool iproute2 sysstat"
    err "    Alpine:        apk add python3 jq iperf3 ethtool iproute2 sysstat"
}

# 探测主网卡 (三级 fallback)。
# v2.7.0: 探测不到不再 die, 而是返回空字符串 + 非零, 由调用方决定是否致命。
# 真正需要网卡的调优步骤会优雅跳过并提示 PRIMARY_IFACE=... 覆盖。
detect_primary_iface() {
    [[ -n "$PRIMARY_IFACE" ]] && { echo "$PRIMARY_IFACE"; return 0; }
    local iface=""

    # 无 sysfs (极端容器) 直接放弃, 不报错
    [[ -d /sys/class/net ]] || { echo ""; return 1; }

    iface=$(ip -4 route show default 2>/dev/null \
        | awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' \
        | head -1)

    if [[ -z "$iface" ]]; then
        iface=$(ip -6 route show default 2>/dev/null \
            | awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' \
            | head -1)
    fi

    if [[ -z "$iface" ]]; then
        local d name state
        for d in /sys/class/net/*/; do
            name=$(basename "$d")
            [[ "$name" == "lo" ]] && continue
            [[ -e "$d/device" ]] || continue
            state=$(cat "$d/operstate" 2>/dev/null || echo "")
            if [[ "$state" == "up" ]]; then
                iface="$name"
                break
            fi
        done
    fi

    if [[ -z "$iface" || ! -e "/sys/class/net/$iface" ]]; then
        echo ""
        return 1
    fi
    PRIMARY_IFACE="$iface"
    echo "$iface"
    return 0
}

# v2.9.4: 主网卡标称速率 (Mbit/s); 读不到或异常(虚拟网卡常报 -1)回 0
detect_nic_speed_mbps() {
    local iface s
    iface=$(detect_primary_iface) || iface=""
    [[ -z "$iface" ]] && { echo 0; return 0; }
    s=$(cat "/sys/class/net/$iface/speed" 2>/dev/null || echo 0)
    [[ "$s" =~ ^[0-9]+$ ]] && (( s > 0 )) && echo "$s" || echo 0
}

# v2.7.0: 真正需要网卡的步骤用这个。拿不到则 warn 并返回非零, 调用方应跳过该步骤。
require_primary_iface() {
    local iface; iface=$(detect_primary_iface) || true
    if [[ -z "$iface" ]]; then
        warn "无法探测主网卡 (无默认路由 / 容器 / 多网卡策略路由?)"
        warn "  如需对网卡调优, 请显式指定: PRIMARY_IFACE=eth0 $SCRIPT_NAME ..."
        return 1
    fi
    echo "$iface"
    return 0
}

ensure_dirs() {
    [[ -d "$CONFIG_DIR" ]] || mkdir -p "$CONFIG_DIR"
    [[ -d "$STATE_DIR" ]]  || mkdir -p "$STATE_DIR"
    [[ -d "$LOG_DIR" ]]    || mkdir -p "$LOG_DIR"
    chmod 700 "$CONFIG_DIR" "$STATE_DIR"
}

# ---------------------------------------------------------------------------
sender_is_remote() { [[ "$DIRECTION" == "reverse" && -n "$SSH_HOST" ]]; }

sender_label() {
    if [[ "$DIRECTION" == "reverse" ]]; then
        if [[ -n "$SSH_HOST" ]]; then echo "远端 server ${SSH_HOST} (-R 下 server 是发送端)"
        else echo "远端 server (仅测试连接可请求 -C)"; fi
    else
        echo "本机 client (forward 下本机是发送端)"
    fi
}

# 展开 cpulist "0-3,8,10-11" 为单个核
_expand_cpulist() {
    local spec="$1" part a b
    for part in ${spec//,/ }; do
        if [[ "$part" == *-* ]]; then
            a=${part%-*}; b=${part#*-}
            seq "$a" "$b"
        else
            echo "$part"
        fi
    done
}

# 在当前进程允许的核中优先选择网卡所在 NUMA 节点，避免容器 CPU 编号偏移。
cpu_candidates() {
    local node spec allowed
    allowed=$(awk '/^Cpus_allowed_list:/ {print $2}' /proc/self/status)
    [[ -n "$allowed" ]] || allowed="0-$(( $(nproc) - 1 ))"
    node=$(cat "/sys/class/net/$1/device/numa_node" 2>/dev/null || echo -1)
    spec=""
    if [[ "$node" =~ ^[0-9]+$ && -r "/sys/devices/system/node/node$node/cpulist" ]]; then
        spec=$(cat "/sys/devices/system/node/node$node/cpulist")
    fi
    awk 'NR==FNR {ok[$1]=1; next} ok[$1] && !seen[$1]++ && ++n<=4 {printf "%s ",$1}' \
        <(_expand_cpulist "$allowed") <(_expand_cpulist "$spec"; _expand_cpulist "$allowed")
}

# 远端(server) CPU 候选: 经 SSH 读 server 默认路由网卡的 NUMA cpulist, 取前 4 个
# v2.7.0: SSH 不可达时安全回退, 不中断寻优
remote_cpu_candidates() {
    [[ -n "$SSH_HOST" ]] || { echo ""; return 0; }
    ssh_reachable || { echo ""; return 0; }
    local rif="" rnode="" rlist="" rnproc=""
    rif=$(remote_run "ip -o -4 route show default" \
        | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}') || rif=""
    rnproc=$(remote_run "nproc" | tr -dc '0-9') || rnproc=""
    if [[ "$rif" =~ ^[[:alnum:]_.:-]+$ ]]; then
        rnode=$(remote_run "cat /sys/class/net/$rif/device/numa_node" | tr -dc '0-9-') || rnode=""
        if [[ "$rnode" =~ ^[0-9]+$ ]]; then
            rlist=$(remote_run "cat /sys/devices/system/node/node$rnode/cpulist") || rlist=""
        fi
    fi
    if [[ -z "$rlist" ]]; then
        if [[ "$rnproc" =~ ^[0-9]+$ && $rnproc -gt 0 ]]; then rlist="0-$((rnproc-1))"; else rlist="0-3"; fi
    fi
    [[ "$rlist" =~ ^[0-9,-]+$ ]] || return 0
    _expand_cpulist "$rlist" | sort -nu | awk 'NF && NR<=4 {printf "%s ", $1}' 
}

detect_cpu() {
    log "检测 CPU 瓶颈..."
    local iface; iface=$(detect_primary_iface) || iface=""
    local cpu_cores; cpu_cores=$(nproc)

    local s1 s2
    s1=$(awk '$1=="softirq"{sum=0; for(i=2;i<=NF;i++) sum+=$i; printf "%.0f", sum}' /proc/stat)
    sleep 1
    s2=$(awk '$1=="softirq"{sum=0; for(i=2;i<=NF;i++) sum+=$i; printf "%.0f", sum}' /proc/stat)
    local softirq_rate=$((s2 - s1))

    local irq_queues=0
    if [[ -n "$iface" ]]; then
        irq_queues=$(grep -Fc -- "$iface" /proc/interrupts 2>/dev/null) || irq_queues=0
    fi

    local cpu_usage="0"
    if command -v mpstat >/dev/null 2>&1; then
        cpu_usage=$(mpstat 1 1 2>/dev/null \
            | awk '/^Average:[[:space:]]+all/ {printf "%.1f", 100-$NF}' || echo 0)
    fi

    local rps_enabled=0 f
    for f in /sys/class/net/"$iface"/queues/rx-*/rps_cpus; do
        [[ -f "$f" ]] || continue
        local v; v=$(cat "$f" 2>/dev/null | tr -d ',0')
        if [[ -n "$v" ]]; then rps_enabled=1; break; fi
    done

    local bottleneck="none" severity=0 recommend=""
    if [[ $irq_queues -gt 0 && $irq_queues -lt $cpu_cores ]] && [[ $cpu_cores -gt 2 ]] && [[ $rps_enabled -eq 0 ]]; then
        bottleneck="cpu_interrupt_imbalance"; severity=2
        recommend="网卡中断队列 ($irq_queues) < CPU 核心 ($cpu_cores) 且 RPS 未启用"
    fi
    if [[ $softirq_rate -gt 100000 ]]; then
        bottleneck="cpu_softirq_high"; severity=3
        recommend="软中断速率过高 (${softirq_rate}/s), 需启用网卡硬件 offload"
    fi
    if num_gt "$cpu_usage" 80; then
        bottleneck="cpu_usage_high"; severity=2
        recommend="CPU 使用率 ${cpu_usage}% 过高"
    fi

    jq -n \
        --arg b "$bottleneck" --argjson s "$severity" --arg r "$recommend" \
        --argjson cores "$cpu_cores" --argjson irq "$irq_queues" \
        --argjson sir "$softirq_rate" --arg cpu "${cpu_usage:-0}" \
        --argjson rps "$rps_enabled" \
        '{
            bottleneck: $b, severity: $s, recommend: $r,
            cpu_cores: $cores, irq_queues: $irq, softirq_rate: $sir,
            cpu_usage_pct: ($cpu|tonumber), rps_enabled: ($rps==1)
        }'
}

detect_memory() {
    log "检测内存瓶颈..."
    local total_kb avail_kb
    total_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    avail_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    local total_gb avail_gb
    total_gb=$(awk -v k="$total_kb" 'BEGIN {printf "%.2f", k/1024/1024}')
    avail_gb=$(awk -v k="$avail_kb" 'BEGIN {printf "%.2f", k/1024/1024}')

    local rmem_max wmem_max
    rmem_max=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
    wmem_max=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)

    local bottleneck="none" severity=0 recommend=""
    if num_lt "$avail_gb" 0.5; then
        bottleneck="memory_critical"; severity=4
        recommend="可用内存仅 ${avail_gb}GB"
    elif num_lt "$total_gb" 2; then
        bottleneck="memory_low"; severity=2
        recommend="物理内存 ${total_gb}GB 偏小, 建议 profile=balanced"
    fi

    jq -n \
        --arg b "$bottleneck" --argjson s "$severity" --arg r "$recommend" \
        --arg tot "$total_gb" --arg av "$avail_gb" \
        --argjson rm "$rmem_max" --argjson wm "$wmem_max" \
        '{
            bottleneck: $b, severity: $s, recommend: $r,
            total_gb: ($tot|tonumber), available_gb: ($av|tonumber),
            rmem_max: $rm, wmem_max: $wm
        }'
}

_ethtool_ring() {
    local iface="$1" section="$2" field="$3"
    ethtool -g "$iface" 2>/dev/null | awk -v sec="$section" -v fld="$field" '
        /^Pre-set maximums:/ { in_max=1; in_cur=0; next }
        /^Current hardware settings:/ { in_max=0; in_cur=1; next }
        {
            if ((sec=="max" && in_max) || (sec=="cur" && in_cur)) {
                if ($1 == fld":" && $2 ~ /^[0-9]+$/) { print $2; exit }
            }
        }
    ' || true
}

detect_nic() {
    log "检测网卡瓶颈..."
    local iface; iface=$(detect_primary_iface) || iface=""
    local nic_speed="0"
    if [[ -r /sys/class/net/"$iface"/speed ]]; then
        nic_speed=$(cat /sys/class/net/"$iface"/speed 2>/dev/null || echo 0)
        [[ "$nic_speed" =~ ^[0-9]+$ ]] || nic_speed=0
    fi

    local gro tso lro gso features
    features=$(ethtool -k "$iface" 2>/dev/null || true)
    gro=$(printf '%s\n' "$features" | awk '/^generic-receive-offload:/ {print $2; exit}')
    tso=$(printf '%s\n' "$features" | awk '/^tcp-segmentation-offload:/ {print $2; exit}')
    lro=$(printf '%s\n' "$features" | awk '/^large-receive-offload:/ {print $2; exit}')
    gso=$(printf '%s\n' "$features" | awk '/^generic-segmentation-offload:/ {print $2; exit}')

    local rx_cur tx_cur rx_max tx_max
    rx_cur=$(_ethtool_ring "$iface" cur RX)
    tx_cur=$(_ethtool_ring "$iface" cur TX)
    rx_max=$(_ethtool_ring "$iface" max RX)
    tx_max=$(_ethtool_ring "$iface" max TX)

    local mtu="null"
    [[ -r /sys/class/net/"$iface"/mtu ]] && mtu=$(cat /sys/class/net/"$iface"/mtu)

    local bottleneck="none" severity=0 recommend=""
    if [[ "$gro" == "off" || "$tso" == "off" ]]; then
        bottleneck="nic_offload_disabled"; severity=2
        recommend="GRO/TSO 未启用 (gro=$gro tso=$tso)"
    fi
    if [[ -n "$rx_cur" && -n "$rx_max" ]] \
        && [[ "$rx_cur" =~ ^[0-9]+$ && "$rx_max" =~ ^[0-9]+$ ]] \
        && [[ $rx_cur -lt $rx_max ]]; then
        bottleneck="nic_ring_small"; severity=1
        recommend="RX ring 当前 $rx_cur < 最大 $rx_max"
    fi

    jq -n \
        --arg iface "$iface" --argjson speed "$nic_speed" \
        --arg gro "${gro:-unknown}" --arg tso "${tso:-unknown}" \
        --arg lro "${lro:-unknown}" --arg gso "${gso:-unknown}" \
        --arg rxc "${rx_cur:-0}" --arg txc "${tx_cur:-0}" \
        --arg rxm "${rx_max:-0}" --arg txm "${tx_max:-0}" \
        --argjson mtu "$mtu" \
        --arg b "$bottleneck" --argjson s "$severity" --arg r "$recommend" \
        '{
            iface: $iface, speed_mbps: $speed, mtu: $mtu,
            offload: { gro: $gro, tso: $tso, lro: $lro, gso: $gso },
            ring: { rx_cur: ($rxc|tonumber), tx_cur: ($txc|tonumber),
                    rx_max: ($rxm|tonumber), tx_max: ($txm|tonumber) },
            bottleneck: $b, severity: $s, recommend: $r
        }'
}

detect_all() {
    local cpu mem nic
    cpu=$(detect_cpu)
    mem=$(detect_memory)
    nic=$(detect_nic)

    local max_sev primary
    read -r max_sev primary < <(jq -rn \
        --argjson c "$cpu" --argjson m "$mem" --argjson n "$nic" '
            [{name:"cpu",sev:$c.severity},{name:"memory",sev:$m.severity},{name:"nic",sev:$n.severity}]
            | sort_by(-.sev)
            | .[0]
            | "\(.sev) \(.name)"
        ')

    [[ "$max_sev" != "0" ]] || primary=none
    jq -n \
        --arg ts "$(date -Iseconds)" \
        --arg primary "$primary" --argjson max_sev "$max_sev" \
        --argjson cpu "$cpu" --argjson mem "$mem" --argjson nic "$nic" \
        '{
            timestamp: $ts,
            primary_bottleneck: $primary, max_severity: $max_sev,
            cpu: $cpu, memory: $mem, nic: $nic
        }'
}

print_report() {
    local report_json="$1"
    echo "" >&2
    log "${C_BOLD}========== 系统瓶颈报告 ==========${C_RESET}"
    jq -r '
        "主网卡:       \(.nic.iface) (\(.nic.speed_mbps) Mbps, MTU \(.nic.mtu))",
        "CPU 核心:     \(.cpu.cpu_cores)    中断队列: \(.cpu.irq_queues)    RPS: \(.cpu.rps_enabled)",
        "软中断速率:   \(.cpu.softirq_rate)/s    CPU 使用率: \(.cpu.cpu_usage_pct)%",
        "内存:         \(.memory.total_gb)GB (可用 \(.memory.available_gb)GB)",
        "TCP 缓冲区:   rmem_max=\(.memory.rmem_max) wmem_max=\(.memory.wmem_max)",
        "网卡 offload: gro=\(.nic.offload.gro) tso=\(.nic.offload.tso) gso=\(.nic.offload.gso) lro=\(.nic.offload.lro)",
        "Ring buffer:  rx=\(.nic.ring.rx_cur)/\(.nic.ring.rx_max)  tx=\(.nic.ring.tx_cur)/\(.nic.ring.tx_max)",
        "主要瓶颈:     \(.primary_bottleneck) (severity \(.max_severity)/4)"
    ' <<<"$report_json" >&2

    local recs
    recs=$(jq -r '
        [.cpu, .memory, .nic]
        | map(select(.bottleneck != "none"))
        | .[] | "  - \(.bottleneck): \(.recommend)"
    ' <<<"$report_json")
    if [[ -n "$recs" ]]; then
        echo "" >&2
        log "${C_YELLOW}建议:${C_RESET}"
        echo "$recs" >&2
    fi
}

# ---------------------------------------------------------------------------
# RTT / 链路诊断
# ---------------------------------------------------------------------------
measure_rtt() {
    local target="$1"
    command -v ping >/dev/null 2>&1 || { echo "0|0"; return 0; }
    local pong
    pong=$(LC_ALL=C ping -c 10 -i 0.2 -W 2 "$target" 2>&1) || true

    # v2.9.3: 这些管道含 grep, 不通时 grep 无匹配返回 1; set -o pipefail 下裸赋值会触发
    # errexit 让整个脚本崩 (用户实测的 measure_rtt 崩栈根因)。一律 || true 兜底。
    local rtt loss
    rtt=$(echo "$pong" | grep -oE '[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+' \
        | head -1 | awk -F'/' '{print $2}') || true
    loss=$(echo "$pong" | awk '/packet loss/ {
        for (i=1; i<=NF; i++) if ($i ~ /%/) { gsub("%","",$i); print $i; exit }
    }') || true
    echo "${rtt:-0}|${loss:-0}"
    return 0
}

# 仅向 Python 传递测速参数。SSH 密钥、密码和提权逻辑留在主脚本中。
run_benchmark() {
    local mode="${1:-run}" nic=0 rtt=0 loss iface cpus="" remote=""
    [[ -r "$ENGINE" ]] || die "缺少测速模块 $ENGINE，请从同一压缩包完整安装"
    if [[ "$mode" == run || "$mode" == adaptive ]]; then
        nic=$(detect_nic_speed_mbps)
        iface=$(detect_primary_iface) || iface=""
        IFS='|' read -r rtt loss <<<"$(measure_rtt "$SERVER")"
        cpus=$(cpu_candidates "$iface")
        if [[ -n "$SSH_HOST" && ( $SCAN_CPU -eq 1 || $SCAN_ALL -eq 1 || "$PROFILE" != peak ) ]]; then
            prime_ssh_reachable
            remote=$(remote_cpu_candidates) || remote=""
        fi
    fi
    local -a args=(
        --server "$SERVER" --port "$PORT" --direction "$DIRECTION" --profile "$PROFILE"
        --state-dir "$STATE_DIR" --log-dir "$LOG_DIR" --duration "$DURATION" --repeats "$REPEATS"
        --max-parallel "$MAX_PARALLEL" --bandwidth "$BANDWIDTH" --nic-speed "$nic" --mss "$MSS"
        --rtt "$rtt" --scan-time "$SCAN_TIME" --scan-repeats "$SCAN_REPEATS"
        --target-utilization "$TARGET_UTILIZATION" --single-target "$SINGLE_TARGET"
        --min-stability "$MIN_STABILITY" --min-retention "$MIN_RETENTION"
        --retrans-threshold "$RETRANS_THRESHOLD" --retrans-penalty "$RETRANS_PENALTY"
        --cpu "$PIN_CPU" --remote-cpu "$REMOTE_PIN_CPU" --cpus "$cpus" --remote-cpus "$remote"
        --window "$WINDOW" --window-max "$WINDOW_MAX" --window-list "$WINDOW_LIST"
        --congestion-list "${CONGESTION_LIST:-bbr,cubic}" --baseline "$PEAK_BASELINE"
    )
    (( SCAN_CPU || SCAN_ALL )) && args+=(--scan-cpu)
    (( SCAN_CONGESTION || SCAN_ALL )) && args+=(--scan-cc)
    (( SCAN_WINDOW || SCAN_ALL )) && args+=(--scan-window)
    (( ZEROCOPY )) || args+=(--no-zerocopy)
    (( NO_PACING )) && args+=(--no-pacing)
    (( JSON_OUT )) && args+=(--json)
    (( VERBOSE )) && args+=(--verbose)
    if [[ "$mode" == adaptive ]]; then
        args+=(--adaptive --run-id "$ADAPT_ID" --sysctl-file "$SYSCTL_FILE" --preferred "$CONGESTION"
               --max-rounds "$MAX_ROUNDS" --max-seconds "$MAX_SECONDS" --budget-mib "$BUDGET_MIB")
        [[ -z "$SSH_HOST" ]] || args+=(--dual)
    elif [[ "$mode" != run ]]; then
        args+=("--$mode")
    fi
    python3 -IB "$ENGINE" "${args[@]}"
}

cmd_bench() {
    local rc=0
    run_benchmark || rc=$?
    return "$rc"
}

# 针对 peak 档，保留内核 TCP 内存水位、已有队列和接收/发送缓冲初值。
# 提高自动调节上限，不缩小管理员已有的上限。只使用本机已可用的拥塞算法。
peak_sysctl() {
    local avail current cc="$CONGESTION" kb max key values lo mid hi
    avail=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    if [[ " $avail " != *" $cc "* ]]; then
        warn "$cc 当前不可用，保留本机算法 ${current:-未知}"
        cc="$current"
    fi
    kb=$(awk '/^MemAvailable:/ {print $2;exit}' /proc/meminfo)
    max=$(( ${kb:-0} * 1024 / 16 ))
    (( max > 134217728 )) && max=134217728
    (( max < 4194304 )) && max=4194304
    echo '# peak: TCP autotuning, existing interface qdiscs left intact'
    echo 'net.ipv4.tcp_window_scaling = 1'
    echo 'net.ipv4.tcp_moderate_rcvbuf = 1'
    echo 'net.ipv4.tcp_sack = 1'
    echo 'net.ipv4.tcp_dsack = 1'
    echo 'net.ipv4.tcp_mtu_probing = 1'
    if sysctl -n net.core.default_qdisc &>/dev/null; then echo 'net.core.default_qdisc = fq'; fi
    [[ -n "$cc" ]] && echo "net.ipv4.tcp_congestion_control = $cc"
    for key in rmem wmem; do
        hi=$(sysctl -n "net.core.${key}_max" 2>/dev/null || true)
        if [[ "$hi" =~ ^[0-9]+$ ]]; then
            echo "net.core.${key}_max = $(( hi > max ? hi : max ))"
        fi
        values=$(sysctl -n "net.ipv4.tcp_${key}" 2>/dev/null || true)
        read -r lo mid hi <<<"$values"
        if [[ "$lo" =~ ^[0-9]+$ && "$mid" =~ ^[0-9]+$ && "$hi" =~ ^[0-9]+$ ]]; then
            echo "net.ipv4.tcp_${key} = $lo $mid $(( hi > max ? hi : max ))"
        fi
    done
    return 0
}

# ---------------------------------------------------------------------------
# sysctl profile
# ---------------------------------------------------------------------------
build_sysctl() {
    local profile="$1"

    if [[ "$profile" == peak ]]; then
        peak_sysctl
        return
    fi
    cat <<'BASE'
# ---- iperf3-tune: base ----
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_moderate_rcvbuf = 1
net.core.netdev_max_backlog = 30000
net.ipv4.ip_local_port_range = 10000 65535
net.ipv4.tcp_max_syn_backlog = 8192
net.core.somaxconn = 65535
BASE

    cat <<BBR
# ---- iperf3-tune: bbr ----
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = ${CONGESTION}
BBR

    case "$profile" in
        balanced)
            cat <<'EOF'
# ---- iperf3-tune: balanced (64MB) ----
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.tcp_mem = 786432 1048576 1572864
EOF
            ;;
        aggressive)
            # v2.3.0: 针对单流 -R 优化
            #   - tcp_notsent_lowat 提到 4MB (原 128KB), 让发送侧少阻塞 (单流场景)
            #   - tcp_limit_output_bytes 提到 4MB (原 1MB), 减少 pacing 抖动
            #   - tcp_window_clamp 显式提到 256MB, 避免某些内核默认 16MB 上限卡住单流
            cat <<EOF
# ---- iperf3-tune: aggressive (256MB, 单流友好) ----
net.core.rmem_max = 268435456
net.core.wmem_max = 268435456
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.tcp_rmem = 4096 1048576 268435456
net.ipv4.tcp_wmem = 4096 1048576 268435456
net.ipv4.tcp_mem = 4194304 6291456 8388608
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 4194304
net.ipv4.tcp_adv_win_scale = 1
net.ipv4.tcp_limit_output_bytes = 4194304
net.core.rps_sock_flow_entries = 32768
EOF
            ;;
        extreme)
            cat <<EOF
# ---- iperf3-tune: extreme (1GB, 业务影响显著) ----
net.core.rmem_max = 1073741824
net.core.wmem_max = 1073741824
net.core.rmem_default = 4194304
net.core.wmem_default = 4194304
net.ipv4.tcp_rmem = 4096 4194304 1073741824
net.ipv4.tcp_wmem = 4096 4194304 1073741824
net.ipv4.tcp_mem = 16777216 33554432 67108864
net.core.netdev_budget = 1200
net.core.netdev_budget_usecs = 16000
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16777216
net.ipv4.tcp_adv_win_scale = 1
net.ipv4.tcp_limit_output_bytes = 16777216
net.ipv4.tcp_ecn = 0
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_fastopen = 3
net.core.rps_sock_flow_entries = 65536
# 极限场景禁用反向路径过滤, 避免多路径包被丢
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
EOF
            ;;
        *)
            die "未知 profile: $profile (可选 balanced/aggressive/extreme)"
            ;;
    esac
}

# 生成一次配置，保存本次之前的值。写入校验失败时恢复本次之前的运行值，
# 只有全部成功后才替换持久配置。反复执行保留第一份回退基线。
apply_peak_sysctl() {
    local candidate before key actual expected previous output
    candidate=$(mktemp "${SYSCTL_FILE}.XXXXXX")
    before=$(mktemp "$STATE_DIR/peak-before.XXXXXX")
    if ! peak_sysctl > "$candidate"; then
        rm -f "$candidate" "$before"
        die "生成 peak 配置失败"
    fi
    local failed=0
    while IFS='=' read -r key expected; do
        key=${key// /}
        [[ "$key" == net.* ]] || continue
        if ! previous=$(sysctl -n "$key" 2>/dev/null); then
            warn "无法备份 $key，本次不应用"
            failed=1
            break
        fi
        printf '%s = %s\n' "$key" "$previous" >> "$before"
    done < "$candidate"
    if (( failed )); then
        rm -f "$candidate" "$before"
        die "备份失败，未写入内核"
    fi
    backup_sysctl "$before"
    if ! output=$(sysctl -p "$candidate" 2>&1); then
        warn "应用失败 $output"
        failed=1
    fi
    while IFS='=' read -r key expected; do
        key=${key// /}
        [[ "$key" == net.* ]] || continue
        actual=$(sysctl -n "$key" 2>/dev/null || true)
        if [[ "$(awk '{$1=$1;print}' <<<"$actual")" != "$(awk '{$1=$1;print}' <<<"$expected")" ]]; then
            warn "校验失败 $key，预期 $expected，读回 $actual"
            failed=1
        fi
    done < "$candidate"
    if (( ! failed )) && chmod 644 "$candidate" && mv "$candidate" "$SYSCTL_FILE"; then
        rm -f "$before"
        ok "已验证并保存 peak 配置，已有网卡队列未替换"
        return 0
    fi
    rm -f "$candidate"
    if sysctl -p "$before" >/dev/null; then
        rm -f "$before"
        die "调优未完成，已重新加载本次修改之前的值"
    fi
    die "回退不完整，原值保存在 $before"
}


backup_sysctl() {
    local keys k v tmp
    tmp=$(mktemp "$STATE_DIR/sysctl.XXXXXX")
    if [[ -s "$SYSCTL_BACKUP" && -f "$SYSCTL_FILE" ]]; then
        cat "$SYSCTL_BACKUP" > "$tmp"
    elif [[ -f "$SYSCTL_FILE" ]]; then
        die "存在未知来源的 $SYSCTL_FILE 且无回退备份，请先检查"
    fi
    if [[ -n "${1:-}" ]]; then
        awk -F' *= *' '!seen[$1]++' "$tmp" "$1" > "${tmp}.merged"
        mv "${tmp}.merged" "$SYSCTL_BACKUP"
        rm -f "$tmp"
        return 0
    fi
    keys=$(build_sysctl "$PROFILE" | awk -F' *= *' '/^[a-z]/ {print $1}' | sort -u)
    while IFS= read -r k; do
        if grep -qF "$k = " "$tmp"; then continue; fi
        v=$(sysctl -n "$k" 2>/dev/null || echo "__UNSET__")
        printf '%s = %s\n' "$k" "$v" >> "$tmp"
    done <<<"$keys"
    mv "$tmp" "$SYSCTL_BACKUP"
    ok "已备份 $(wc -l <"$SYSCTL_BACKUP") 项 sysctl"
}

write_and_apply_sysctl() {
    local profile="$1"
    log "应用 sysctl profile: ${C_BOLD}${profile}${C_RESET}"

    if [[ $DRY_RUN -eq 1 ]]; then
        log "[dry-run] 将写入 ${SYSCTL_FILE} 并 sysctl -p, 内容预览:"
        build_sysctl "$profile" | sed 's/^/  | /' >&2
        log "[dry-run] 预演结束, 未写入文件、未应用 sysctl"
        return 0
    fi

    if [[ "$profile" == peak ]]; then
        apply_peak_sysctl
        return
    fi
    if ! sysctl_writable; then
        warn "当前环境可能不允许修改 sysctl"
    fi
    backup_sysctl

    {
        echo "# Generated by $SCRIPT_NAME at $(date -Iseconds)"
        echo "# profile=$profile, congestion=$CONGESTION"
        echo "# 用 '$SCRIPT_NAME rollback' 回退"
        echo ""
        build_sysctl "$profile"
    } > "$SYSCTL_FILE"
    chmod 644 "$SYSCTL_FILE"

    local out
    if out=$(sysctl -p "$SYSCTL_FILE" 2>&1); then
        ok "sysctl 已写入 ($(echo "$out" | grep -c '=') 项)"
    else
        warn "部分 sysctl 应用失败 (可能是当前内核不支持的键):"
        echo "$out" | grep -E "error|cannot|unknown" >&2 || true
    fi

    # v2.9.5: 真正读回验证关键项是否生效 (不再只看 sysctl -p 的行数)
    local verified=0 total=0 k expect actual
    while IFS='=' read -r k expect; do
        k=$(echo "$k" | tr -d ' '); expect=$(echo "$expect" | tr -d ' ')
        [[ -z "$k" ]] && continue
        case "$k" in
            net.core.rmem_max|net.core.wmem_max|net.ipv4.tcp_congestion_control|net.core.default_qdisc)
                total=$((total+1))
                actual=$(sysctl -n "$k" 2>/dev/null | tr -d ' \t') || true
                if [[ "$actual" == "$expect" ]]; then
                    verified=$((verified+1)); vlog "  ✓ $k = $actual"
                else
                    warn "  ✗ $k 期望 ${expect} 实际 ${actual:-<读不到>} (未真正生效)"
                fi ;;
        esac
    done < <(grep -E '^(net\.core\.(rmem_max|wmem_max|default_qdisc)|net\.ipv4\.tcp_congestion_control)\s*=' "$SYSCTL_FILE")
    if (( total > 0 )); then
        if (( verified == total )); then
            ok "关键 sysctl 已读回验证生效 (${verified}/${total}: rmem/wmem_max, 拥塞算法, qdisc)"
        else
            warn "关键 sysctl 仅 ${verified}/${total} 生效 — 当前环境(容器/受限内核?)可能未真正应用, 调优效果有限"
        fi
    fi
}

backup_nic() {
    local iface; iface=$(detect_primary_iface) || iface=""
    [[ -z "$iface" ]] && { warn "无主网卡, 跳过网卡备份"; return 0; }
    log "备份网卡 $iface 当前设置到 $NIC_BACKUP"

    # 1) 我们会改的 offload 特性的当前 on/off (精确到短名, 便于还原)
    local offload_pairs="" s st
    for s in $NIC_OFFLOAD_SHORT; do
        st=$(_nic_feat_state "$iface" "$(_nic_offload_long "$s")")
        [[ -n "$st" ]] && offload_pairs="${offload_pairs}${s}=${st};"
    done

    # 2) ring buffer 当前值
    local ring mtu_cur
    ring=$(ethtool -g "$iface" 2>/dev/null | awk '
        /^Current hardware settings:/ { incur=1; next }
        incur && /^[A-Za-z]/ { gsub(":","",$1); printf "%s=%s;", $1, $2 }
    ') || ring=""
    mtu_cur=$(cat "/sys/class/net/$iface/mtu" 2>/dev/null || echo "")

    # 3) RPS / RFS / XPS / IRQ 亲和当前值 (用于精确还原)
    local rps_json rpsflow_json xps_json irq_json
    rps_json=$(for q in /sys/class/net/"$iface"/queues/rx-*/rps_cpus; do
        [[ -f "$q" ]] && printf '%s\t%s\n' "$q" "$(cat "$q" 2>/dev/null)"
    done | jq -R 'split("\t") | {q:.[0], val:.[1]}' 2>/dev/null | jq -s '.' 2>/dev/null || echo '[]')
    rpsflow_json=$(for q in /sys/class/net/"$iface"/queues/rx-*/rps_flow_cnt; do
        [[ -f "$q" ]] && printf '%s\t%s\n' "$q" "$(cat "$q" 2>/dev/null)"
    done | jq -R 'split("\t") | {q:.[0], val:.[1]}' 2>/dev/null | jq -s '.' 2>/dev/null || echo '[]')
    xps_json=$(for q in /sys/class/net/"$iface"/queues/tx-*/xps_cpus; do
        [[ -f "$q" ]] && printf '%s\t%s\n' "$q" "$(cat "$q" 2>/dev/null)"
    done | jq -R 'split("\t") | {q:.[0], val:.[1]}' 2>/dev/null | jq -s '.' 2>/dev/null || echo '[]')
    local irqs
    irqs=$(awk -v p="$iface" '$NF ~ p {sub(":","",$1); print $1}' /proc/interrupts 2>/dev/null)
    irq_json=$(for irq in $irqs; do
        [[ -f "/proc/irq/$irq/smp_affinity" ]] && \
            printf '%s\t%s\n' "$irq" "$(cat "/proc/irq/$irq/smp_affinity" 2>/dev/null)"
    done | jq -R 'split("\t") | {irq:.[0], val:.[1]}' 2>/dev/null | jq -s '.' 2>/dev/null || echo '[]')

    # 4) irqbalance 当前是否在跑 (rollback 时据此决定要不要再起)
    local irqbal_active=false
    command -v systemctl >/dev/null 2>&1 && systemctl is-active irqbalance >/dev/null 2>&1 && irqbal_active=true

    jq -n --arg iface "$iface" --arg offload "$offload_pairs" --arg ring "$ring" \
          --arg mtu "$mtu_cur" --argjson rps "${rps_json:-[]}" \
          --argjson rpsflow "${rpsflow_json:-[]}" --argjson xps "${xps_json:-[]}" \
          --argjson irq "${irq_json:-[]}" --argjson irqbal "$irqbal_active" \
        '{iface:$iface, offload:$offload, ring:$ring, mtu:$mtu,
          rps:$rps, rps_flow:$rpsflow, xps:$xps, irq:$irq, irqbalance_active:$irqbal}' \
        > "$NIC_BACKUP"
}

# v2.9.0: 从 $NIC_BACKUP 精确还原 offload / ring / RPS / XPS / IRQ
restore_nic() {
    [[ -f "$NIC_BACKUP" ]] || return 0
    local iface; iface=$(jq -r '.iface // ""' "$NIC_BACKUP")
    [[ -z "$iface" ]] && return 0
    command -v ethtool >/dev/null 2>&1 || { warn "  无 ethtool, 跳过网卡 offload/ring 还原"; }

    # offload: 还原我们改过的每个特性到备份值
    local pairs; pairs=$(jq -r '.offload // ""' "$NIC_BACKUP")
    local p k v restored=0
    IFS=';' read -ra _arr <<<"$pairs"
    for p in "${_arr[@]}"; do
        [[ -z "$p" ]] && continue
        k="${p%%=*}"; v="${p#*=}"
        [[ "$v" == "on" || "$v" == "off" ]] || continue
        if command -v ethtool >/dev/null 2>&1 && ethtool -K "$iface" "$k" "$v" >/dev/null 2>&1; then
            restored=$((restored+1)); vlog "  offload 还原: $k=$v"
        fi
    done
    (( restored > 0 )) && ok "  offload 已还原 $restored 项 (含 LRO)"

    # ring buffer 还原
    local rxv txv
    rxv=$(jq -r '.ring // "" | capture("RX=(?<n>[0-9]+)").n // empty' "$NIC_BACKUP" 2>/dev/null)
    txv=$(jq -r '.ring // "" | capture("TX=(?<n>[0-9]+)").n // empty' "$NIC_BACKUP" 2>/dev/null)
    if command -v ethtool >/dev/null 2>&1 && [[ "$rxv" =~ ^[0-9]+$ ]]; then
        ethtool -G "$iface" rx "$rxv" ${txv:+tx "$txv"} >/dev/null 2>&1 \
            && ok "  ring buffer 已还原 rx=$rxv${txv:+ tx=$txv}" || true
    fi

    # RPS / RFS / XPS 还原
    local n=0
    while IFS=$'\t' read -r q val; do
        [[ -z "$q" || -z "$val" ]] && continue
        [[ -f "$q" ]] && echo "$val" > "$q" 2>/dev/null && n=$((n+1))
    done < <(jq -r '(.rps // [])[] | "\(.q)\t\(.val)"' "$NIC_BACKUP" 2>/dev/null)
    while IFS=$'\t' read -r q val; do
        [[ -z "$q" || -z "$val" ]] && continue
        [[ -f "$q" ]] && echo "$val" > "$q" 2>/dev/null && n=$((n+1))
    done < <(jq -r '(.rps_flow // [])[] | "\(.q)\t\(.val)"' "$NIC_BACKUP" 2>/dev/null)
    while IFS=$'\t' read -r q val; do
        [[ -z "$q" || -z "$val" ]] && continue
        [[ -f "$q" ]] && echo "$val" > "$q" 2>/dev/null && n=$((n+1))
    done < <(jq -r '(.xps // [])[] | "\(.q)\t\(.val)"' "$NIC_BACKUP" 2>/dev/null)
    (( n > 0 )) && ok "  RPS/RFS/XPS 已还原 $n 项"

    # IRQ 亲和还原
    local m=0
    while IFS=$'\t' read -r irq val; do
        [[ -z "$irq" || -z "$val" ]] && continue
        [[ -f "/proc/irq/$irq/smp_affinity" ]] && echo "$val" > "/proc/irq/$irq/smp_affinity" 2>/dev/null && m=$((m+1))
    done < <(jq -r '(.irq // [])[] | "\(.irq)\t\(.val)"' "$NIC_BACKUP" 2>/dev/null)
    (( m > 0 )) && ok "  IRQ 亲和已还原 $m 项"
    return 0
}

apply_nic_tuning() {
    # v2.9.0: --no-nic-tune 时完全不动网卡硬件 (只 sysctl 生效)
    if [[ $NIC_TUNE -eq 0 ]]; then
        log "当前档位已禁用网卡调整， 跳过全部网卡硬件优化 (offload/ring/RPS/XPS/IRQ), 仅 sysctl 生效"
        return 0
    fi

    local iface; iface=$(detect_primary_iface) || iface=""
    if [[ -z "$iface" ]]; then
        warn "无法探测主网卡, 跳过网卡硬件优化 (sysctl 仍已生效)"
        warn "  如需对网卡调优: PRIMARY_IFACE=eth0 $SCRIPT_NAME ..."
        return 0
    fi
    local cores; cores=$(nproc)
    log "应用网卡硬件优化 (iface=$iface)"

    if [[ $DRY_RUN -eq 1 ]]; then
        log "[dry-run] 将对 ${iface} 执行: 备份当前设置 → 开启 gro/tso/gso/sg/rx/tx/rxhash/rxvlan/txvlan$([[ $ENABLE_LRO -eq 1 ]] && echo /lro) → 调大 ring buffer"
        [[ $ENABLE_LRO -eq 0 ]] && log "[dry-run]   LRO 默认不开启 (需 --enable-lro)"
        [[ $STOP_IRQBALANCE -eq 1 ]] && log "[dry-run]   停止 irqbalance (rollback 时恢复)"
        [[ -n "$MTU" ]] && log "[dry-run]   设置 MTU=${MTU}"
        log "[dry-run]   配置 RPS/RFS/XPS + 分散 IRQ 亲和 (cpumask 逗号分组, 支持 >32 核)"
        log "[dry-run] 预演结束, 未做任何修改"
        return 0
    fi

    [[ -s "$NIC_BACKUP" ]] || backup_nic

    # v2.4.0: 停掉 irqbalance, 否则它会周期性打乱我们设的 IRQ 亲和。rollback 会恢复。
    if [[ $STOP_IRQBALANCE -eq 1 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl stop irqbalance >/dev/null 2>&1 && ok "  已停止 irqbalance (rollback 时恢复)" || true
    fi

    local feat
    for feat in gro tso gso sg rx tx rxhash rxvlan txvlan; do
        if ethtool -K "$iface" "$feat" on >/dev/null 2>&1; then
            vlog "  ${feat}: on"
        else
            vlog "  ${feat}: skip (not supported)"
        fi
    done
    # v2.9.0: LRO 默认不开 (转发/桥接/虚拟化/抓包场景会丢包或行为异常); 仅 --enable-lro 才开
    if [[ $ENABLE_LRO -eq 1 ]]; then
        if ethtool -K "$iface" lro on >/dev/null 2>&1; then
            ok "  LRO: on (--enable-lro; 注意转发/桥接场景不友好)"
        else
            vlog "  lro: skip (not supported)"
        fi
    else
        vlog "  lro: 跳过 (默认不开启, 需 --enable-lro)"
    fi

    local rx_max tx_max
    rx_max=$(_ethtool_ring "$iface" max RX)
    tx_max=$(_ethtool_ring "$iface" max TX)
    if [[ "$rx_max" =~ ^[0-9]+$ && $rx_max -gt 0 ]]; then
        if ethtool -G "$iface" rx "$rx_max" tx "${tx_max:-$rx_max}" >/dev/null 2>&1; then
            ok "  ring buffer: rx=$rx_max tx=${tx_max:-$rx_max}"
        else
            warn "  ring buffer 设置失败 (可能是 virtio 等不支持)"
        fi
    fi

    # v2.4.0: jumbo frame (两端及中间链路都需支持 9000 MTU 才有意义)
    if [[ -n "$MTU" ]]; then
        if ip link set dev "$iface" mtu "$MTU" >/dev/null 2>&1; then
            ok "  MTU 已设为 $MTU (jumbo frame; 请确认对端与中间链路同样支持)"
        else
            warn "  MTU 设为 $MTU 失败 (链路可能不支持)"
        fi
    fi

    # v2.9.0: cpumask 用逗号分组生成器, 64C/128C/192C 不再溢出
    local cpu_mask
    cpu_mask=$(cpu_mask_all "$cores")

    local q
    for q in /sys/class/net/"$iface"/queues/rx-*/rps_cpus; do
        [[ -f "$q" ]] && echo "$cpu_mask" > "$q" 2>/dev/null && vlog "  RPS:   $q = $cpu_mask"
    done
    for q in /sys/class/net/"$iface"/queues/rx-*/rps_flow_cnt; do
        [[ -f "$q" ]] && echo 4096 > "$q" 2>/dev/null && vlog "  RFS:   $q = 4096"
    done
    for q in /sys/class/net/"$iface"/queues/tx-*/xps_cpus; do
        [[ -f "$q" ]] && echo "$cpu_mask" > "$q" 2>/dev/null && vlog "  XPS:   $q = $cpu_mask"
    done
    ok "  RPS/RFS/XPS 已启用 (mask=$cpu_mask)"

    if [[ -x /usr/sbin/set_irq_affinity ]]; then
        /usr/sbin/set_irq_affinity "$iface" >/dev/null 2>&1 && ok "  IRQ affinity 已分散"
    else
        local irqs i=0
        irqs=$(awk -v p="$iface" '$NF ~ p {sub(":","",$1); print $1}' /proc/interrupts)
        if [[ -n "$irqs" ]]; then
            for irq in $irqs; do
                local mask; mask=$(cpu_mask_single "$((i % cores))" "$cores")
                echo "$mask" > "/proc/irq/$irq/smp_affinity" 2>/dev/null || true
                i=$((i + 1))
            done
            ok "  IRQ affinity 已手动分散 ($i 个中断)"
        fi
    fi
}

# ---------------------------------------------------------------------------
# ★ SSH 远端同步调优 (v2.3.0 关键修复)
# ---------------------------------------------------------------------------

# 构造 SSH 命令前缀, 输出到 stdout (空格分隔). 使用方: read -ra arr <<<"$(_ssh_prefix)"
_ssh_prefix() {
    local -a base=(
        -p "$SSH_PORT"
        -o StrictHostKeyChecking=accept-new
        -o ConnectTimeout=10
        -o ServerAliveInterval=15
        -o ServerAliveCountMax=4
        -o LogLevel=ERROR
    )
    if [[ -n "$SSH_KEY" ]]; then
        base+=(-i "$SSH_KEY" -o IdentitiesOnly=yes -o PreferredAuthentications=publickey)
    elif [[ -n "$SSH_PASS" || -n "$SSH_PASS_FILE" ]]; then
        # v2.9.3: 密码模式下强制走密码认证, 否则 ssh 会先试 publickey 并报
        # "Permission denied (publickey)", 密码根本没被使用。关掉 pubkey、禁用 agent。
        base+=(-o PreferredAuthentications=password,keyboard-interactive
               -o PubkeyAuthentication=no -o IdentityAgent=none -o NumberOfPasswordPrompts=1)
    fi
    printf '%s\n' "${base[@]}"
}

# 在远端执行命令. 用法: ssh_remote <cmd> [args...]
ssh_remote() {
    local -a sshargs
    mapfile -t sshargs < <(_ssh_prefix)

    if [[ -n "$SSH_PASS" ]]; then
        SSHPASS="$SSH_PASS" sshpass -e ssh "${sshargs[@]}" "${SSH_USER}@${SSH_HOST}" "$@"
    elif [[ -n "$SSH_PASS_FILE" ]]; then
        sshpass -f "$SSH_PASS_FILE" ssh "${sshargs[@]}" "${SSH_USER}@${SSH_HOST}" "$@"
    else
        ssh "${sshargs[@]}" "${SSH_USER}@${SSH_HOST}" "$@"
    fi
}

# v2.7.0: 探测远端 SSH 可达性, 结果缓存到 SSH_REACHABLE。绝不让脚本因此退出。
# 返回: 0=可达, 1=不可达/未配置。首次探测会打印一次诊断。
ssh_reachable() {
    [[ -z "$SSH_HOST" ]] && { SSH_REACHABLE=0; return 1; }
    if [[ "$SSH_REACHABLE" == "1" ]]; then return 0; fi
    if [[ "$SSH_REACHABLE" == "0" ]]; then return 1; fi
    # 未检测过: 探一次
    local probe_err
    if probe_err=$(ssh_remote "echo OK" 2>&1); then
        SSH_REACHABLE=1
        return 0
    fi
    SSH_REACHABLE=0
    warn "SSH 不可达: ${SSH_USER}@${SSH_HOST}:${SSH_PORT} — 远端相关步骤将跳过 (本地继续)"
    if [[ -n "$probe_err" ]]; then
        printf '%s\n' "$probe_err" | sed 's/^/    | /' >&2
    fi
    return 1
}

# v2.7.0: 远端命令统一入口。SSH 不可达时直接返回非零 (不尝试), 永不中断调用方。
# 用法: out=$(remote_run "cmd") || out="fallback"
remote_run() {
    ssh_reachable || return 1
    ssh_remote "$@" 2>/dev/null || return 1
}

remote_current_user() {
    remote_run 'id -un' | tr -d '\r' | head -1
}

remote_sudo_password() {
    if [[ -n "$SUDO_PASS" ]]; then
        printf '%s' "$SUDO_PASS"
        return 0
    fi
    if [[ -n "$SUDO_PASS_FILE" && -r "$SUDO_PASS_FILE" ]]; then
        head -n 1 "$SUDO_PASS_FILE"
        return 0
    fi
    if [[ -n "$SSH_PASS" ]]; then
        printf '%s' "$SSH_PASS"
        return 0
    fi
    if [[ -n "$SSH_PASS_FILE" && -r "$SSH_PASS_FILE" ]]; then
        head -n 1 "$SSH_PASS_FILE"
        return 0
    fi
    return 1
}

remote_detect_sudo_mode() {
    [[ -z "$SSH_HOST" ]] && { REMOTE_SUDO_MODE="none"; return 1; }
    [[ "$REMOTE_SUDO_MODE" != "unknown" ]] && [[ "$REMOTE_SUDO_MODE" != "" ]] && return 0

    local user
    user=$(remote_current_user || true)
    if [[ "$user" == "root" || "$SSH_USER" == "root" ]]; then
        REMOTE_SUDO_MODE="root"
        return 0
    fi

    if remote_run 'sudo -n true' >/dev/null; then
        REMOTE_SUDO_MODE="sudo-nopass"
        return 0
    fi

    local sudo_pw
    sudo_pw=$(remote_sudo_password || true)
    if [[ -n "$sudo_pw" ]]; then
        if printf '%s\n' "$sudo_pw" | ssh_remote "sudo -S -p '' -k true" >/dev/null 2>&1; then
            REMOTE_SUDO_MODE="sudo-pass"
            return 0
        fi
    fi

    REMOTE_SUDO_MODE="none"
    return 1
}

remote_root_run() {
    ssh_reachable || return 1
    remote_detect_sudo_mode || true
    case "$REMOTE_SUDO_MODE" in
        root)
            ssh_remote "$@"
            ;;
        sudo-nopass)
            ssh_remote "sudo -n bash -lc $(printf '%q' "$*")"
            ;;
        sudo-pass)
            local sudo_pw
            sudo_pw=$(remote_sudo_password || true)
            [[ -n "$sudo_pw" ]] || { err "无法读取远端 sudo 密码"; return 1; }
            printf '%s\n' "$sudo_pw" | ssh_remote "sudo -S -p '' -k bash -lc $(printf '%q' "$*")"
            ;;
        *)
            err "远端用户 ${SSH_USER} 不是 root，且无法通过 sudo 自动提权"
            err "  请改用 root 登录，或为该用户配置 sudo（NOPASSWD 或与 SSH 密码一致）"
            return 1
            ;;
    esac
}

remote_iperf3_running() {
    remote_run "ss -ltn '( sport = :${PORT} )' | grep -q LISTEN" >/dev/null 2>&1
}

mark_remote_iperf3_state() {
    local started="$1"
    REMOTE_IPERF3_STARTED="$started"
    local script_path=""
    [[ -f "${STATE_DIR}/remote.json" ]] && script_path=$(jq -r '.script // ""' "${STATE_DIR}/remote.json" 2>/dev/null || echo "")
    jq -n --arg host "$SSH_HOST" --arg path "$script_path" --argjson port "$PORT" --argjson started "$started" \
        '{host:$host, script:$path, iperf3_port:$port, iperf3_started_by_tool:$started}' > "${STATE_DIR}/remote.json" 2>/dev/null || true
}

stop_remote_iperf3_if_started() {
    [[ -z "$SSH_HOST" ]] && return 0
    [[ "$REMOTE_IPERF3_STARTED" == 1 ]] || return 0
    log "回收本次临时拉起的远端 iperf3 -s (port ${PORT})"
    local pid="${REMOTE_SERVER_PID:-}"
    if [[ "$pid" =~ ^[1-9][0-9]+$ ]]; then
        remote_root_run "if [ \"\$(ps -p $pid -o args=)\" = 'iperf3 -s -p $PORT' ]; then kill -TERM $pid; fi" >/dev/null 2>&1 || warn "远端临时服务清理失败"
    fi
    mark_remote_iperf3_state 0
}

ensure_remote_iperf3_server() {
    log "检查远端 iperf3 服务端"
    if remote_iperf3_running; then
        mark_remote_iperf3_state 0
        ok "远端 iperf3 -s 已运行 (port ${PORT})"
        return 0
    fi

    warn "远端未发现 iperf3 -s, 尝试自动启动 (端口 ${PORT})"
    local start_cmd
    start_cmd="mkdir -p /var/log/iperf3-tune && { nohup iperf3 -s -p $PORT >/var/log/iperf3-tune/iperf3-server.log 2>&1 </dev/null & echo \$!; }"
    REMOTE_SERVER_PID=$(remote_root_run "$start_cmd") || return 1
    [[ "$REMOTE_SERVER_PID" =~ ^[1-9][0-9]+$ ]] || return 1
    mark_remote_iperf3_state 1
    local i
    for i in 1 2 3 4 5; do
        sleep 1
        if remote_iperf3_running && remote_root_run "kill -0 $REMOTE_SERVER_PID" >/dev/null 2>&1; then
            ok "远端 iperf3 -s 已启动 (port ${PORT})"
            return 0
        fi
    done

    stop_remote_iperf3_if_started
    err "远端 iperf3 -s 启动失败或端口 ${PORT} 未进入监听"
    remote_run "tail -20 /var/log/iperf3-tune/iperf3-server.log 2>/dev/null || true" | sed 's/^/    | /' >&2 || true
    return 1
}

# v2.7.2: 在父 shell 里先探测一次 SSH 可达性并缓存。
# 必须在父 shell 调用 (而非 $(...) 子shell), 否则 SSH_REACHABLE 的赋值会随子shell丢失,
# 导致后续每个经 $() 调用的远端helper都重新探测一次 (SSH 不可达时每次最多等 ConnectTimeout)。
# 仅在远端确实会被用到时 (reverse + --ssh-host) 才探, 避免无谓告警。
prime_ssh_reachable() {
    sender_is_remote || return 0
    [[ "$SSH_REACHABLE" == "-1" ]] || return 0
    ssh_reachable || true
    return 0
}

# 上传文件到远端. 用法: scp_to_remote <local> <remote>
# OpenSSH 9.0+ scp 默认走 SFTP, 远端无 sftp-server 会失败.
# 先尝试 -O (强制旧 SCP 协议), 不识别 -O 的更老 scp 再 fallback 到默认.
scp_to_remote() {
    local src="$1" dst="$2"
    local -a sshargs
    mapfile -t sshargs < <(_ssh_prefix)
    # scp 用 -P, sed 把 -p PORT 改成 -P PORT
    local -a scpargs=()
    local i=0
    while [[ $i -lt ${#sshargs[@]} ]]; do
        if [[ "${sshargs[$i]}" == "-p" ]]; then
            scpargs+=("-P" "${sshargs[$((i+1))]}")
            i=$((i + 2))
        else
            scpargs+=("${sshargs[$i]}")
            i=$((i + 1))
        fi
    done

    _do_scp() {
        local -a extra=("$@")
        if [[ -n "$SSH_PASS" ]]; then
            SSHPASS="$SSH_PASS" sshpass -e scp "${extra[@]}" "${scpargs[@]}" "$src" "${SSH_USER}@${SSH_HOST}:${dst}"
        elif [[ -n "$SSH_PASS_FILE" ]]; then
            sshpass -f "$SSH_PASS_FILE" scp "${extra[@]}" "${scpargs[@]}" "$src" "${SSH_USER}@${SSH_HOST}:${dst}"
        else
            scp "${extra[@]}" "${scpargs[@]}" "$src" "${SSH_USER}@${SSH_HOST}:${dst}"
        fi
    }

    local err_out rc
    err_out=$(_do_scp -O 2>&1); rc=$?
    if (( rc == 0 )); then
        return 0
    fi
    # -O 选项在 OpenSSH < 8.7 不存在, 回退到默认 (走 SFTP)
    if [[ "$err_out" == *"unknown option"* || "$err_out" == *"invalid option"* ]]; then
        vlog "scp -O 不识别, 回退默认协议"
        _do_scp
        return $?
    fi
    # 是 -O 之外的失败, 直接报错 + 上下文
    err "scp 上传失败 (exit=$rc):"
    printf '%s\n' "$err_out" | sed 's/^/  | /' >&2
    return "$rc"
}

# 远端同步调优. 这是 optimize 流程的步骤 3/4
# ★ 关键修复: 远端缺依赖时, 自动自举依赖并在本次流程内拉起 iperf3 server
remote_tune() {
    [[ -z "$SSH_HOST" ]] && { warn "未提供 --ssh-host, 跳过远端同步"; return 0; }

    log "${C_BOLD}========== 远端 ${SSH_HOST} 应用同等优化 ==========${C_RESET}"

    if [[ $DRY_RUN -eq 1 ]]; then
        log "[dry-run] 将 SSH 到 ${SSH_USER}@${SSH_HOST}:${SSH_PORT}, 上传脚本并在远端执行:"
        log "[dry-run]   tune --profile ${PROFILE} --congestion ${CONGESTION}${MTU:+ --mtu ${MTU}} --yes"
        log "[dry-run]   自动处理远端依赖, 并确保远端 iperf3 -s 在端口 ${PORT} 运行"
        log "[dry-run] 预演结束, 未连接远端、未做任何修改"
        return 0
    fi

    local probe_err probe_rc remote_user
    probe_err=$(ssh_remote "echo OK" 2>&1 >/dev/null); probe_rc=$?
    if (( probe_rc != 0 )); then
        SSH_REACHABLE=0
        err "无法 SSH 到远端 ${SSH_USER}@${SSH_HOST}:${SSH_PORT} (exit=$probe_rc)"
        if [[ -n "$probe_err" ]]; then
            err "  SSH 报错:"
            printf '%s\n' "$probe_err" | sed 's/^/    | /' >&2
        fi
        err "  请检查:"
        err "    1) 网络 / 防火墙 (ping / telnet 目标端口)"
        err "    2) 密钥或密码是否正确"
        err "    3) 远端 sshd 是否允许该用户登录 (PermitRootLogin / PasswordAuthentication)"
        return 1
    fi
    SSH_REACHABLE=1

    remote_user=$(remote_current_user || true)
    remote_detect_sudo_mode || true
    case "$REMOTE_SUDO_MODE" in
        root)         log "远端登录用户: ${remote_user:-$SSH_USER} (root)" ;;
        sudo-nopass)  log "远端登录用户: ${remote_user:-$SSH_USER} (sudo 免密提权)" ;;
        sudo-pass)    log "远端登录用户: ${remote_user:-$SSH_USER} (sudo 使用 SSH 密码提权)" ;;
        *)
            err "远端 ${SSH_USER}@${SSH_HOST} 无法获得 root 权限，无法自动安装依赖或应用 sysctl 调优"
            err "  请使用 root 登录，或让该用户具备 sudo 权限"
            return 1
            ;;
    esac

    local remote_script
    remote_script=$(ssh_remote "mktemp /tmp/iperf3-tune.XXXXXX 2>/dev/null" 2>/dev/null | tr -d '\r' | head -1)
    if [[ "$remote_script" == /var/lib/iperf3-tune/adaptive-tune.sh ]]; then
        remote_root_run "bash $remote_script rollback --yes" || die "远端回退未完成"
        return 0
    fi
    [[ "$remote_script" =~ ^/tmp/iperf3-tune\.[a-zA-Z0-9]+$ ]] || { err "无法创建有效的远端临时文件"; return 1; }
    jq -n --arg host "$SSH_HOST" --arg path "$remote_script" \
        '{host:$host, script:$path}' > "${STATE_DIR}/remote.json" 2>/dev/null || true

    log "上传脚本到远端 ${remote_script}"
    if ! scp_to_remote "$SCRIPT_PATH" "$remote_script"; then
        err "scp 上传失败 (见上方 scp 错误)"
        return 1
    fi
    ssh_remote "chmod 700 $remote_script" >/dev/null 2>&1 || true

    log "在远端执行 tune --profile=${PROFILE}"
    local rcmd
    rcmd="bash $remote_script tune --profile ${PROFILE} --congestion ${CONGESTION} --yes --auto-install"
    [[ -n "$MTU" ]] && rcmd="$rcmd --mtu ${MTU}"
    [[ $VERBOSE -eq 1 ]] && rcmd="$rcmd --verbose"
    [[ $STOP_IRQBALANCE -eq 0 ]] && rcmd="$rcmd --no-stop-irqbalance"
    [[ $NIC_TUNE -eq 0 ]] && rcmd="$rcmd --no-nic-tune"
    [[ $ENABLE_LRO -eq 1 ]] && rcmd="$rcmd --enable-lro"

    local remote_log="${LOG_DIR}/remote-tune.$(date +%s).log"
    local rc=0
    remote_root_run "$rcmd" 2>&1 | tee "$remote_log" >&2 || rc=${PIPESTATUS[0]}
    if (( rc == 0 )); then
        ok "远端 tune 已完成 (日志: $remote_log)"
    else
        err "远端 tune 执行失败 (exit=$rc)"
        err "  完整远端日志: $remote_log"
        if [[ -s "$remote_log" ]]; then
            err "  最后 20 行:"
            tail -20 "$remote_log" | sed 's/^/    | /' >&2
        fi
        err "  常见原因:"
        err "    - 远端用户无法 root/sudo 提权"
        err "    - 远端包管理器不可用或软件源不通"
        err "    - 远端容器没暴露 /proc/sys 写权限"
        err "    - 远端 /tmp 是 noexec 且没装 bash"
        return 1
    fi

    if ! ensure_remote_iperf3_server; then
        err "远端 iperf3 server 自启动失败"
        return 1
    fi

    return 0
}

# 3.2: keep credentials in Bash. Only a short allowlist of commands travels
# between the optimizer and the SSH worker. Never evaluate strings from a report.
adaptive_stage_file() {
    local source="$1" target="$2" tmp hash rc=0
    tmp=$(ssh_remote 'mktemp /tmp/iperf3-stage.XXXXXXXXXX' </dev/null) || return 1
    [[ "$tmp" =~ ^/tmp/iperf3-stage\.[a-zA-Z0-9]{10}$ ]] || return 1
    hash=$(sha256sum "$source") || return 1
    hash=${hash%% *}
    [[ "$hash" =~ ^[a-f0-9]{64}$ ]] || return 1
    if scp_to_remote "$source" "$tmp"; then
        remote_root_run "install -d -m 700 /var/lib/iperf3-tune &&
            install -m 700 '$tmp' '$target.$ADAPT_ID' &&
            echo '$hash  $target.$ADAPT_ID' | sha256sum -c - >/dev/null &&
            mv -f '$target.$ADAPT_ID' '$target'" </dev/null || rc=1
    else
        rc=1
    fi
    ssh_remote "rm -f '$tmp'" </dev/null || true
    return "$rc"
}

adaptive_remote_setup() {
    ssh_reachable && remote_detect_sudo_mode || die "双端调优需要能管理 B 的 SSH 账号，未开始试写"
    local dir=/var/lib/iperf3-tune
    remote_root_run "test ! -f $dir/adaptive.pending.json" </dev/null ||
        die "远端有未完成的试用或不可访问。请检查运行状态，必要时执行 recover"
    local remote_script="$dir/adaptive-tune.sh"
    log "准备远端依赖和调优程序，先保留原参数测速"
    adaptive_stage_file "$SCRIPT_PATH" "$remote_script" || die "远端主脚本上传或核对失败"
    adaptive_stage_file "$ADAPTER" "$dir/iperf3_optimize.py" || die "远端调优模块上传或核对失败"
    remote_root_run "bash -c 'source $remote_script; AUTO_INSTALL=1; PROFILE=peak; check_dependencies python3 iperf3 jq ip ss; ensure_dirs; python3 -I -B $dir/iperf3_optimize.py -h >/dev/null'" </dev/null >&2 ||
        die "无法准备远端依赖，未开始试写"
    jq -n --arg host "$SSH_HOST" --arg path "$remote_script" \
        '{host:$host, script:$path}' > "$STATE_DIR/remote.json"
    ensure_remote_iperf3_server || die "远端测速服务不可用"
}

adaptive_rpc() {
    local request reply
    while IFS= read -r request; do
        if [[ "$request" =~ ^(begin\ (send|receive)|trial\ [a-zA-Z0-9_]+\ [0-9]{1,3}|save|finish|abort)$ ]] &&
            reply=$(remote_root_run "python3 -IB /var/lib/iperf3-tune/iperf3_optimize.py $ADAPT_ID $request" </dev/null) &&
            [[ "$reply" != *$'\n'* ]] && jq -e 'type == "object" or type == "null"' <<<"$reply" >/dev/null; then
            printf '%s\n' "$reply"
        else
            printf 'ERROR\n'
        fi
    done
}

adaptive_recover() {
    require_root
    local token=00000000000000000000000000000000
    python3 -IB "$ADAPTER" "$token" recover --state-dir "$STATE_DIR" --sysctl-file "$SYSCTL_FILE" >&2 ||
        die "本机恢复失败，保留原记录"
    if [[ -n "$SSH_HOST" ]]; then
        remote_root_run "python3 -IB /var/lib/iperf3-tune/iperf3_optimize.py $token recover" </dev/null >&2 ||
            die "远端恢复失败，请检查 B 的恢复记录"
    fi
    ok "已处理指定主机上中断的试用（如有）"
}

adaptive_optimize() {
    local rc=0
    ADAPT_ID=$(python3 -I -c 'import uuid;print(uuid.uuid4().hex)')
    if [[ -n "$SSH_HOST" ]]; then
        adaptive_remote_setup
        # Use a separate channel for commands. The completed report is read
        # only after the worker exits and the run ID has been checked.
        coproc PEER { adaptive_rpc; }
        local worker=$PEER_PID rd=${PEER[0]} wr=${PEER[1]}
        run_benchmark adaptive <&"$rd" >&"$wr" || rc=$?
        exec {wr}>&-
        wait "$worker" || warn "SSH 工作进程提前退出，请核对报告"
        stop_remote_iperf3_if_started
    else
        run_benchmark adaptive || rc=$?
    fi
    if ! jq -e --arg id "$ADAPT_ID" '.run_id==$id and .deployment.action!=null' "$STATE_FILE" >/dev/null 2>&1; then
        die "调优中断，未生成本次完整报告。请检查两端，在没有活动任务时执行 recover"
    fi
    if (( JSON_OUT )); then cat "$STATE_FILE"; fi
    if (( rc != 0 )); then exit "$rc"; fi
    return 0
}

remote_rollback() {
    [[ -z "$SSH_HOST" ]] && return 0
    log "${C_BOLD}========== 远端回退 ==========${C_RESET}"
    if ! ssh_remote "echo OK" >/dev/null 2>&1; then
        die "无法 SSH 到远端，远端回退未执行"
    fi
    # v2.9.0: 从本地 state 读回 remote_tune 时记录的远端脚本路径
    local remote_script=""
    if [[ -f "${STATE_DIR}/remote.json" ]]; then
        local rh
        rh=$(jq -r '.host // ""' "${STATE_DIR}/remote.json" 2>/dev/null)
        [[ "$rh" == "$SSH_HOST" ]] && remote_script=$(jq -r '.script // ""' "${STATE_DIR}/remote.json" 2>/dev/null)
    fi
    if [[ -z "$remote_script" ]]; then
        die "无匹配的远端记录，请到 B 使用同版脚本回退"
    fi
    [[ "$remote_script" =~ ^/tmp/iperf3-tune\.[a-zA-Z0-9.]+$ ]] || die "远端脚本路径无效"
    if ssh_remote "test -f $remote_script"; then
        remote_root_run "bash $remote_script rollback --yes" || die "远端回退未完成，已保留脚本"
        stop_remote_iperf3_if_started
        ssh_remote "rm -f $remote_script" >/dev/null 2>&1 || true
    else
        die "远端 $remote_script 不存在，请到 B 使用同版脚本回退"
    fi
}

# ---------------------------------------------------------------------------
# 子命令实现
# ---------------------------------------------------------------------------
cmd_detect() {
    check_dependencies jq ip awk sed grep sort
    local report; report=$(detect_all)
    print_report "$report"
    if [[ $JSON_OUT -eq 1 ]]; then
        echo "$report"
    fi
}

# v2.7.0: 列出本次调优会对系统造成的影响项 (供改前确认 / dry-run 展示)
tuning_impact_items() {
    local -a items=()
    if [[ "$CMD" == optimize && "$PROFILE" == peak ]]; then
        items+=("先测原配置，最多试用 $MAX_ROUNDS 组真实内核设置并复核，测速预算 ${MAX_SECONDS}s / ${BUDGET_MIB} MiB（估算）"
                "会改变系统 TCP 自动缓冲上限（含按带宽和延迟下调）、默认队列和可控发送端的默认算法。影响其他新连接"
                "即使未达标也保留综合实测最好的可用组。若原配置更好或没有有效数据则恢复原状")
        [[ "$DIRECTION" != reverse || -n "$SSH_HOST" ]] || items+=("仅本机接收端，B 的发送算法不会改变。双端请同时指定 --ssh-host")
        [[ -z "$SSH_HOST" ]] || items+=("含远端 $SSH_HOST，需为同一台测速主机。会按需安装依赖、临时启动测速服务")
        printf '%s\n' "${items[@]}"
        return 0
    fi
    items+=("写入并加载 ${SYSCTL_FILE} (profile=${PROFILE}: 调大 TCP 缓冲/队列等内核参数)")
    if [[ "$PROFILE" == peak ]]; then
        items+=("优先使用已加载的 ${CONGESTION}，不可用时保留原算法。默认 qdisc 尝试 fq，不替换现有队列")
    else
        items+=("切换 TCP 拥塞控制算法为 ${CONGESTION}, 默认 qdisc 改为 fq")
    fi
    # v2.9.4: 预先算好 LRO 提示, 避免在 items+=("...$(...)") 里嵌入会返回非零的命令替换
    # (ENABLE_LRO=0 时 $([[..]] && echo) 退出码 1, set -e 下会让 items+= 失败并触发 ERR trap)
    local _lro_note=""
    [[ ${ENABLE_LRO:-0} -eq 1 ]] && _lro_note="，含 LRO" || true
    if [[ $NIC_TUNE -eq 1 ]]; then
        [[ $STOP_IRQBALANCE -eq 1 ]] && items+=("停止 irqbalance 服务 (rollback 会恢复)") || true
        items+=("开启网卡 offload (gro/tso/gso/sg 等${_lro_note})，调大 ring buffer (rollback 会还原)")
        items+=("重设 RPS/RFS/XPS 与网卡 IRQ 亲和 (可能改变中断在 CPU 上的分布; rollback 会还原)")
    else
        items+=("当前档位已禁用网卡调整， 不改动任何网卡硬件 (仅 sysctl 生效)")
    fi
    [[ -n "$MTU" ]] && items+=("把网卡 MTU 改为 ${MTU} (两端及中间链路都需支持, 否则可能丢包/不通)") || true
    [[ "$PROFILE" == "extreme" ]] && items+=("extreme 档: 关闭 rp_filter 反向路径过滤 + 1GB 缓冲, 对业务影响显著") || true
    if [[ "$CMD" == optimize && -n "$SSH_HOST" ]]; then
        items+=("经 SSH 调整远端 ${SSH_HOST}，自动安装远端缺失依赖，必要时临时开启 iperf3 服务")
    fi
    printf '%s\n' "${items[@]}"
}

cmd_tune() {
    require_root
    check_dependencies >&2
    ensure_dirs

    local -a _items=()
    mapfile -t _items < <(tuning_impact_items)
    [[ $DRY_RUN -eq 1 ]] && log "${C_BOLD}[dry-run] 预演 tune, 以下修改不会真正执行${C_RESET}"
    confirm_or_die "即将修改本机网络栈 (profile=${PROFILE}), 涉及:" "${_items[@]}"

    write_and_apply_sysctl "$PROFILE"
    apply_nic_tuning
    if [[ $DRY_RUN -eq 1 ]]; then
        ok "dry-run 完成 (未修改系统)"
    else
        ok "本机调优完成"
    fi
}

# 完整流程: detect → tune → remote_tune → bench
cmd_optimize() {
    require_root
    check_dependencies >&2
    ensure_dirs

    [[ -z "$SERVER" ]] && die "--server IP 必填"

    log "${C_BOLD}========== iperf3-tune optimize ==========${C_RESET}"
    log "目标 server: $SERVER:$PORT"
    log "profile: $PROFILE  direction: $DIRECTION  duration: ${DURATION}s repeats: $REPEATS"
    log "发送端: ${C_BOLD}$(sender_label)${C_RESET}"
    if [[ "$DIRECTION" == "reverse" && "$PROFILE" != peak ]]; then
        if [[ -n "$SSH_HOST" ]]; then
            log "  → -R 下 server 是发送端, ${C_BOLD}server 端调优是重点${C_RESET} (sysctl 发送缓冲 / 拥塞算法 / 网卡 offload / 中断亲和)"
        else
            warn "  → -R 下 server 是发送端, 但未提供 --ssh-host: 只能调本机(接收端), 发挥有限。强烈建议加 --ssh-host 同步调 server"
        fi
    fi
    [[ -n "$SSH_HOST" ]] && log "远端 SSH: ${SSH_USER}@${SSH_HOST}:${SSH_PORT}"

    local -a _items=()
    mapfile -t _items < <(tuning_impact_items)
    [[ $DRY_RUN -eq 1 ]] && log "${C_BOLD}[dry-run] 预演 optimize, 以下修改不会真正执行${C_RESET}"
    confirm_or_die "即将修改本机${SSH_HOST:+及远端 ${SSH_HOST}}网络栈 (profile=${PROFILE}), 涉及:" "${_items[@]}"

    # 步骤 1/4: 检测
    log "本机瓶颈检测"
    local report; report=$(detect_all)
    print_report "$report"

    if [[ "$PROFILE" == peak ]]; then
        log "开始实测调优，保留原配置参加排名"
        adaptive_optimize
        return 0
    fi
    # 步骤 2/4: 本机 tune
    if [[ "$DIRECTION" == "reverse" ]]; then
        log "${C_BOLD}━━━ 步骤 2/4: 本机优化 (reverse 下本机是接收端, 次要) ━━━${C_RESET}"
    else
        log "${C_BOLD}━━━ 步骤 2/4: 本机优化 (forward 下本机是发送端, 重点) ━━━${C_RESET}"
    fi
    write_and_apply_sysctl "$PROFILE"
    apply_nic_tuning

    # 步骤 3/4: 远端同步
    if [[ "$DIRECTION" == "reverse" ]]; then
        log "${C_BOLD}━━━ 步骤 3/4: 远端 server 优化 (reverse 下 server 是发送端, 重点) ━━━${C_RESET}"
    else
        log "${C_BOLD}━━━ 步骤 3/4: 远端同步 ━━━${C_RESET}"
    fi
    if ! remote_tune; then
        warn "远端优化失败, 继续本地测试"
    fi

    # 步骤 4/4: 测试
    if [[ $DRY_RUN -eq 1 ]]; then
        log "${C_BOLD}━━━ 步骤 4/4: iperf3 基准测试 (dry-run 跳过) ━━━${C_RESET}"
        ok "dry-run 完成: 仅预演, 未修改本机/远端, 未跑测试"
        return 0
    fi
    log "${C_BOLD}━━━ 步骤 4/4: iperf3 基准测试 ━━━${C_RESET}"
    local bench_rc=0
    cmd_bench || bench_rc=$?
    stop_remote_iperf3_if_started
    if (( bench_rc )); then
        warn "本轮系统设置已独立应用，测速未通过或结果不完整。可执行 rollback 回退系统配置"
        exit "$bench_rc"
    fi
    return 0
}

cmd_rollback() {
    require_root

    local restore_errors=0
    if [[ ! -f "$SYSCTL_BACKUP" ]]; then
        warn "无备份 ($SYSCTL_BACKUP 不存在), 可能从未应用过"
    else
        log "回退 sysctl 配置"
        # 删除我们的配置
        rm -f "$SYSCTL_FILE"
        # 还原备份的值
        local k v
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            k=$(echo "$line" | awk -F' *= *' '{print $1}')
            v=$(echo "$line" | awk -F' *= *' '{print $2}')
            [[ "$v" == "__UNSET__" ]] && continue
            sysctl -w "${k}=${v}" >/dev/null 2>&1 || { warn "  $k 还原失败"; restore_errors=1; }
        done < "$SYSCTL_BACKUP"
        if (( ! restore_errors )); then
            mv "$SYSCTL_BACKUP" "$SYSCTL_BACKUP.last"
            ok "sysctl 已回退"
        fi
    fi

    if [[ -f "$NIC_BACKUP" ]]; then
        local iface mtu_old
        iface=$(jq -r '.iface' "$NIC_BACKUP")
        mtu_old=$(jq -r '.mtu // ""' "$NIC_BACKUP")
        log "回退网卡 $iface 设置 (从 $NIC_BACKUP 精确还原)"
        if [[ -n "$mtu_old" && "$mtu_old" =~ ^[0-9]+$ ]]; then
            ip link set dev "$iface" mtu "$mtu_old" >/dev/null 2>&1 \
                && ok "  MTU 已还原为 $mtu_old" || warn "  MTU 还原失败"
        fi
        # v2.9.0: 完整还原 offload(含 LRO)/ring/RPS/XPS/IRQ
        restore_nic
    fi

    # v2.9.0: 仅当备份时 irqbalance 在跑才重新启动 (尊重原始状态)
    local irqbal_was
    irqbal_was=$(jq -r '.irqbalance_active == true' "$NIC_BACKUP" 2>/dev/null || echo false)
    if command -v systemctl >/dev/null 2>&1; then
        if [[ "$irqbal_was" != "true" ]]; then
            vlog "  原本 irqbalance 未运行, 不重启"
        else
            systemctl start irqbalance >/dev/null 2>&1 && ok "  irqbalance 已恢复" || true
        fi
    fi

    if [[ -f "$NIC_BACKUP" ]]; then mv "$NIC_BACKUP" "$NIC_BACKUP.last"; fi
    # 远端
    if [[ -n "$SSH_HOST" ]]; then
        remote_rollback
    fi

    (( restore_errors == 0 )) || die "部分参数未能恢复，已保留原始备份"
    ok "回退流程结束，请检查上面的警告"
}

cmd_status() {
    log "${C_BOLD}========== iperf3-tune 状态 ==========${C_RESET}"

    if [[ -f "$SYSCTL_FILE" ]]; then
        ok "sysctl 配置: ${C_CYAN}${SYSCTL_FILE}${C_RESET} 文件存在"
        head -3 "$SYSCTL_FILE" >&2
    else
        warn "未发现本工具的 sysctl 文件"
    fi

    local cur_cc cur_qdisc
    cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)
    cur_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)
    log "当前拥塞控制: ${C_BOLD}${cur_cc}${C_RESET}    qdisc: ${C_BOLD}${cur_qdisc}${C_RESET}"

    if [[ -f "$STATE_FILE" ]]; then
        # v2.9.0: 失败状态单独提示, 不打印 "null 流"
        local st_status; st_status=$(jq -r '.status // "ok"' "$STATE_FILE" 2>/dev/null)
        if [[ "$st_status" == "failed" ]]; then
            warn "最近一次测试: ${C_RED}失败${C_RESET}"
            jq -r '
                "  时间:      \(.timestamp)",
                "  服务端:    \(.server):\(.port)",
                "  方向:      \(.direction)",
                "  原因:      \(.error // "未知")"
            ' "$STATE_FILE" >&2
        else
            log "最近一次测试结果:"
            jq -r '
                "  时间:      \(.timestamp)",
                "  服务端:    \(.server):\(.port)",
                "  方向:      \(.direction)",
                "  profile:   \(.profile)",
                "  单流:      \(.single.bandwidth_mbps // "n/a") Mbps  (\(.single.retrans_rate_pct // "n/a")% 重传)",
                "  最优配置:  \(.best.streams // "n/a") 流  \(.best.bandwidth_mbps // "n/a") Mbps  (\(.best.retrans_rate_pct // "n/a")% 重传)"
            ' "$STATE_FILE" >&2
        fi
    else
        warn "未运行过 bench (无 $STATE_FILE)"
    fi

    if [[ -r "$STATE_FILE" ]] && jq -e '.mode=="peak"' "$STATE_FILE" >/dev/null; then
        jq -r '"  时段验收:  \(.status)",
          (if .multi then "  多流:      \(.multi.streams) 流，\(.multi.bandwidth_mbps // "无结果") Mbps" else "  未测多流" end),
          ((.single,.multi)|select(.!=null)|"  \(.streams) 流  \(.verdict)  \(.reasons|join("，"))")' "$STATE_FILE" >&2
    fi

    if [[ -e "$STATE_DIR/adaptive.pending.json" ]]; then
        warn "存在未完成的调优，确认没有运行中的任务后执行 recover"
    fi
    if [[ -r "$STATE_FILE" ]] && jq -e '.deployment' "$STATE_FILE" >/dev/null; then
        jq -r '"  本轮配置处理  \(.deployment.action)  方案  \(.deployment.winner // "无")  范围  \(.deployment.scope)",
          (.deployment.settings | to_entries[] |
            "  \(.key)  当时确认的算法  \(.value["net.ipv4.tcp_congestion_control"])")' "$STATE_FILE" >&2
    fi
    if [[ -f "$STATE_DIR/best-system.json" ]]; then
        log "最近成功择优记录（历史） $STATE_DIR/best-system.json"
    fi
    if [[ -f "$PID_FILE" ]]; then
        local pid; pid=$(cat "$PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            log "后台任务运行中: PID=$pid"
        else
            warn "PID 文件存在但进程已退出, 残留 $PID_FILE"
        fi
    fi
}

cmd_watch() {
    local pf="$PROGRESS_FILE"
    if [[ ! -f "$pf" ]]; then
        die "无进度文件 ($pf), 当前没有后台任务"
    fi
    log "实时观察 (Ctrl-C 退出):"
    while true; do
        clear
        jq -r '
            "iperf3-tune 进度  状态: \(.status)",
            "服务端: \(.server):\(.port)",
            "开始:   \(.started)",
            "更新:   \(.last_update // "—")",
            "当前阶段  \(.stage // "测速")",
            "",
            (.results[] | "  \(.streams) 流: \(.bandwidth_mbps // "测试中") Mbps  重传 \(.retransmits // "—") (\(.retrans_rate_pct // "—")%)  评分 \(.score // "—")")
        ' "$pf" 2>/dev/null
        [[ "$(jq -r '.status' "$pf")" != "running" ]] && break
        sleep 3
    done
}

cmd_tail() {
    local latest
    latest=$(ls -t "${LOG_DIR}"/run-*.log 2>/dev/null | head -1)
    [[ -n "$latest" ]] || die "无后台日志"
    log "tail $latest"
    tail -f "$latest"
}

cmd_stop() {
    require_root
    if [[ ! -f "$PID_FILE" ]]; then
        die "无后台任务 ($PID_FILE 不存在)"
    fi
    local pid; pid=$(cat "$PID_FILE")
    if kill -0 "$pid" 2>/dev/null; then
        log "停止后台任务 PID=$pid"
        if [[ -r "/proc/$pid/cmdline" ]] && grep -aqF 'iperf3-tune' "/proc/$pid/cmdline"; then
            if command -v pkill >/dev/null; then
                local child
                for child in $(pgrep -P "$pid" -f 'iperf3_bench.py' || true); do
                    pkill -TERM -P "$child" -x iperf3 2>/dev/null || true
                    kill -TERM "$child" 2>/dev/null || true
                done
            fi
            kill -TERM "$pid" 2>/dev/null || true
        else
            die "记录的进程身份不匹配，未停止"
        fi
    fi
    # 不结束同机其他用户的 iperf3 进程。
    rm -f "$PID_FILE"
    # v2.7.0: 后台进程被强杀时可能来不及清理转存的密码文件, 这里兜底删除
    rm -f "${STATE_DIR}/.detach-ssh.pw" "${STATE_DIR}/.detach-sudo.pw" 2>/dev/null || true
    ok "已停止"
}

# 把命令放入后台, 脱离 SSH terminal
# v2.7.0:
#   - 修正参数重复 bug (此前会把命令名传两次, 导致后台进程因 "未知选项" 直接退出)
#   - 命令行明文密码 (--ssh-pass / --sudo-pass) 与交互密码 (--ssh-ask-pass / --sudo-ask-pass)
#     一律转存为 600 文件, 后台进程改用 --*-pass-file, 避免在 ps / 进程列表里暴露明文
detach_to_background() {
    require_root
    ensure_dirs
    local logfile="${LOG_DIR}/run-$(date '+%Y%m%d-%H%M%S').log"
    log "后台运行, 日志: $logfile"
    log "查看进度: sudo $SCRIPT_NAME watch"
    log "跟随日志: sudo $SCRIPT_NAME tail"
    log "停止任务: sudo $SCRIPT_NAME stop"

    local ssh_pwfile=""
    local sudo_pwfile=""
    local captured_ssh_pass=""
    local captured_sudo_pass=""
    local skip_next=""
    local -a clean_args=()
    local a
    for a in "$@"; do
        if [[ -n "$skip_next" ]]; then
            case "$skip_next" in
                ssh)  captured_ssh_pass="$a" ;;
                sudo) captured_sudo_pass="$a" ;;
            esac
            skip_next=""
            continue
        fi
        case "$a" in
            --detach|-d)        continue ;;
            --ssh-pass)         skip_next="ssh"; continue ;;
            --sudo-pass)        skip_next="sudo"; continue ;;
            --ssh-ask-pass)     continue ;;
            --sudo-ask-pass)    continue ;;
            *)                  clean_args+=("$a") ;;
        esac
    done

    if [[ -n "$captured_ssh_pass" ]]; then
        ssh_pwfile="${STATE_DIR}/.detach-ssh.pw"
        ( umask 077; printf '%s' "$captured_ssh_pass" > "$ssh_pwfile" )
        chmod 600 "$ssh_pwfile"
        unset captured_ssh_pass
    elif [[ -n "${_SSH_PASS_TMP:-}" && -f "${_SSH_PASS_TMP}" ]]; then
        ssh_pwfile="${STATE_DIR}/.detach-ssh.pw"
        ( umask 077; cat "$_SSH_PASS_TMP" > "$ssh_pwfile" )
        chmod 600 "$ssh_pwfile"
    elif [[ -n "$SSH_PASS_FILE" ]]; then
        :
    fi
    if [[ -n "$ssh_pwfile" ]]; then
        clean_args+=(--ssh-pass-file "$ssh_pwfile")
    fi

    if [[ -n "$captured_sudo_pass" ]]; then
        sudo_pwfile="${STATE_DIR}/.detach-sudo.pw"
        ( umask 077; printf '%s' "$captured_sudo_pass" > "$sudo_pwfile" )
        chmod 600 "$sudo_pwfile"
        unset captured_sudo_pass
    elif [[ -n "${_SUDO_PASS_TMP:-}" && -f "${_SUDO_PASS_TMP}" ]]; then
        sudo_pwfile="${STATE_DIR}/.detach-sudo.pw"
        ( umask 077; cat "$_SUDO_PASS_TMP" > "$sudo_pwfile" )
        chmod 600 "$sudo_pwfile"
    elif [[ -n "$SUDO_PASS_FILE" ]]; then
        :
    fi
    if [[ -n "$sudo_pwfile" ]]; then
        clean_args+=(--sudo-pass-file "$sudo_pwfile")
    fi

    local env_prefix=""
    [[ -n "$ssh_pwfile" ]] && env_prefix+="IPERF3_TUNE_DETACH_PWFILE=${ssh_pwfile@Q} "
    [[ -n "$sudo_pwfile" ]] && env_prefix+="IPERF3_TUNE_DETACH_SUDO_PWFILE=${sudo_pwfile@Q} "
    setsid nohup bash -c "
        echo \$\$ > '$PID_FILE'
        ${env_prefix}exec '$SCRIPT_PATH' ${clean_args[*]@Q} > '$logfile' 2>&1
    " </dev/null >/dev/null 2>&1 &
    disown
    sleep 1
    ok "已脱离 SSH terminal (PID 在 $PID_FILE)"
    exit 0
}

# ---------------------------------------------------------------------------
# 用法与参数解析
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
${C_BOLD}iperf3-tune v${VERSION}${C_RESET} — iperf3 高速低重传调优工具

用法:
  $SCRIPT_NAME <命令> [选项]

命令:
  wizard              新手向导，选择测速、本机调优、双端调优或回退
  detect              检测系统瓶颈 (不修改任何配置)
  tune                仅应用本机 sysctl + 网卡优化
  bench               仅运行 iperf3 测试 (不改系统)
  optimize            --peak 时实测系统配置，未达标也保留最佳可用方案
  recover             仅恢复中断的试用，双端时加原 SSH 选项
  rollback            回退本机及远端的 sysctl 配置
  status              查看当前优化状态与最近测试结果
  watch               实时查看后台任务进度
  tail                跟随后台任务日志
  stop                停止后台任务
  selftest            自检本版关键修复是否生效 (无需 iperf3/网络/root; 退出码 0=全过)

测试参数:
  --server IP                  iperf3 服务端地址 [bench/optimize 必填]
  --port N                     iperf3 端口 (默认 5201)
  --time SECS                  单次测试时长 (默认 30)
  --repeats N                  每档重复次数 (默认 3)
  --max-parallel N             最大并发流 (默认 32)
  --direction reverse|forward  reverse=下行(-R, 默认), forward=上行
  --mss N                      估算重传率用 MSS (默认 1448)

调优参数:
  --profile NAME               peak | balanced | aggressive | extreme (optimize 默认 peak，tune 默认 aggressive)
  --peak                       等同 --profile peak，单流和多流独立复测，默认最多 8 流
  --max-rounds N               optimize --peak 最多试用的组数，默认 3，范围 1–8
  --max-seconds N              optimize --peak 测速总时间预算秒数，默认 1800
  --budget-mib N               optimize --peak 估算流量预算，默认 131072 MiB
  --single-target PCT          peak 单流目标 (默认 80，按 --bandwidth 计算)
  --min-stability PCT          peak 吞吐稳定度下限 (默认 85)
  --baseline FILE              比较同条件的平峰 JSON 报告
  --min-retention PCT          要求相对平峰保留的吞吐 (默认 85)
  --no-pacing                  peak 不尝试按流限速
  示例: bash $SCRIPT_NAME bench --peak --server HOST --bandwidth 1000 --json
  peak 返回码: 0 本时段通过，1 测试错误，2 未达标，3 证据不足。--single 仅验单流。
  --congestion ALGO            TCP 拥塞控制 (默认 bbr, 可选 cubic 等)
  --retrans-threshold PCT      重传率上限 (peak 默认 0.1，其余 3.0)
  --retrans-penalty K          评分函数重传惩罚系数 (默认 10.0)
  --target-utilization PCT     peak 多流目标 (默认 90)，普通扫描目标 (默认 85)

单流优化参数 (v2.4.0 新增):
  --single                     仅测单流 (等价 --max-parallel 1)
  --window SIZE                手动 TCP 窗口, 如 64M; 不填则按 RTT×带宽 (2.0×BDP) 自动算
                               (会自动夹到内核 wmem/rmem 上限内, 不会设过大跑不起来)
  --window-max SIZE            自动窗口的绝对上限 (默认 96M; 单流高 RTT 打满 2G 用; 会再被内核/内存上限夹小)
  --bandwidth MBIT             实际链路容量 (Mbit/s)，peak 不填无法通过验收
                               (注意: NIC 标称常是 10G/25G, 与实际宽带不符时建议显式指定)
  --mtu N                      设置网卡 MTU, 如 9000 开 jumbo frame (两端都需支持)
  --cpu N                      单流绑定的 本机 CPU 核; peak 默认不绑，其他档自动选核
  --cpu-remote N               单流绑定的 远端 server CPU 核 (经 iperf3 -A n,m 下发)
  --no-zerocopy                关闭 iperf3 -Z 零拷贝 (默认开)

单流自动寻优 (v2.5.0 新增, 贪心顺序: 拥塞算法→窗口→CPU):
  --scan                       同时扫描 拥塞算法 + 窗口 + CPU, 自动选最优组合
  --scan-window                只扫描 TCP 窗口 (以 BDP 为锚的多个倍数)
  --scan-congestion            按连接请求 -C 并核对发送端，测速不修改全局拥塞算法
  --scan-cpu                   扫描 CPU 核, 先本机后远端 (远端核需 --ssh-host 枚举)
  --window-list L              自定义窗口候选, 逗号分隔, 如 32M,64M,128M,256M
  --congestion-list L          自定义拥塞算法候选, 逗号分隔, 如 bbr,cubic,bbr2
  --scan-time SECS             扫描阶段每点时长 (默认 10, 比正式短以加速)
  --scan-repeats N             扫描阶段每点重复次数 (默认 1)

SSH 参数 (远端同步调优):
  --ssh-host HOST              远端 iperf3 服务端地址
  --ssh-user USER              SSH 用户 (默认 root)
  --ssh-port N                 SSH 端口 (默认 22)
  --ssh-key PATH               SSH 私钥 (★ 生产最推荐)
  --ssh-ask-pass               交互式输入 SSH 密码 (不进 history/argv/ps, 推荐)
  --ssh-pass-file PATH         从文件读 SSH 密码 (权限须为 600/400)
  --ssh-pass PASS              SSH 密码明文 (不推荐: 会进 history/ps/审计日志)
  --sudo-ask-pass              交互式输入远端 sudo 密码 (SSH 密码与 sudo 密码不同场景用)
  --sudo-pass-file PATH        从文件读远端 sudo 密码 (权限须为 600/400)
  --sudo-pass PASS             远端 sudo 密码明文 (不推荐: 会进 history/ps/审计日志)

后台:
  -d, --detach                 把 bench/optimize 放到后台运行
                               (命令行/交互密码会自动转存 600 文件, 不暴露在 ps)

依赖与安全 (v2.7.0):
  --auto-install               允许脚本自动安装缺失依赖 (默认关闭, 生产更可控)
  --no-auto-install            显式禁用自动安装 (默认即如此)
  --dry-run                    预演: 打印将修改的 sysctl/网卡/远端动作, 但不实际执行
  --no-stop-irqbalance         调优时不停止 irqbalance
  --no-nic-tune                只调 sysctl, 完全不动网卡硬件 (offload/ring/RPS/XPS/IRQ)
  --enable-lro                 额外开启 LRO (默认不开: 对转发/桥接/虚拟化/抓包不友好)

其他:
  -y, --yes                    非交互, 跳过确认 (无 tty 时改系统必须显式加它)
  -v, --verbose                详细日志
  --json                       JSON 输出
  -h, --help                   显示本帮助
  -V, --version                显示版本

常用命令（请替换示例地址和带宽）
  sudo $SCRIPT_NAME wizard
  $SCRIPT_NAME bench --peak --server 192.0.2.10 --bandwidth 1000
  sudo $SCRIPT_NAME optimize --peak --server 192.0.2.10 --bandwidth 1000 --dry-run
  sudo $SCRIPT_NAME optimize --peak --server 192.0.2.10 --bandwidth 1000 --ssh-host 192.0.2.10 --ssh-ask-pass
  sudo $SCRIPT_NAME status
  sudo $SCRIPT_NAME rollback --ssh-host 192.0.2.10 --ssh-ask-pass

  bench 的扫描和限速只作用于测速。optimize --peak 直接比较系统参数。
  即使退出码为 2，仍可能已写入最佳配置。请看 deployment.action。
更多文档见本次发布包内 README.md
EOF
}

parse_args() {
    [[ $# -eq 0 ]] && { usage; exit 1; }

    local max_set=0 ret_set=0 util_set=0 peak_args=0 budget_args=0
    CMD="$1"; shift
    if [[ "$CMD" == optimize ]]; then PROFILE=peak; fi

    case "$CMD" in
        detect|tune|bench|optimize|rollback|recover|status|watch|tail|stop|selftest|help|--help|-h|version|--version|-V)
            ;;
        *)
            err "未知命令: $CMD"
            usage
            exit 1
            ;;
    esac

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --max-rounds|--max-seconds|--budget-mib|--server|--port|--time|--duration|--repeats|--max-parallel|--direction|--mss|--profile|--congestion|--retrans-threshold|--retrans-penalty|--target-utilization|--single-target|--min-stability|--min-retention|--baseline|--window|--window-max|--bandwidth|--mtu|--cpu|--cpu-remote|--window-list|--congestion-list|--scan-time|--scan-repeats|--ssh-host|--ssh-user|--ssh-port|--ssh-key|--ssh-pass|--ssh-pass-file|--sudo-pass|--sudo-pass-file)
                [[ $# -ge 2 && -n "${2:-}" ]] || die "$1 缺少参数值" ;;
        esac
        case "$1" in
            --server)          SERVER="$2"; shift 2 ;;
            --port)            PORT="$2"; shift 2 ;;
            --time|--duration) DURATION="$2"; shift 2 ;;
            --repeats)         REPEATS="$2"; shift 2 ;;
            --max-parallel)    MAX_PARALLEL="$2"; max_set=1; shift 2 ;;
            --direction)       DIRECTION="$2"; shift 2 ;;
            --mss)             MSS="$2"; shift 2 ;;

            --profile)         PROFILE="$2"; shift 2 ;;
            --congestion)      CONGESTION="$2"; shift 2 ;;
            --retrans-threshold) RETRANS_THRESHOLD="$2"; ret_set=1; shift 2 ;;
            --retrans-penalty)   RETRANS_PENALTY="$2"; shift 2 ;;
            --target-utilization) TARGET_UTILIZATION="$2"; util_set=1; shift 2 ;;
            --peak) PROFILE=peak; shift ;;
            --max-rounds) MAX_ROUNDS="$2"; budget_args=1; shift 2 ;;
            --max-seconds) MAX_SECONDS="$2"; budget_args=1; shift 2 ;;
            --budget-mib) BUDGET_MIB="$2"; budget_args=1; shift 2 ;;
            --single-target) SINGLE_TARGET="$2"; peak_args=1; shift 2 ;;
            --min-stability) MIN_STABILITY="$2"; peak_args=1; shift 2 ;;
            --min-retention) MIN_RETENTION="$2"; peak_args=1; shift 2 ;;
            --baseline) PEAK_BASELINE="$2"; shift 2 ;;
            --no-pacing) NO_PACING=1; shift ;;

            --single)          SINGLE_ONLY=1; shift ;;
            --window)          WINDOW="$2"; shift 2 ;;
            --window-max)      WINDOW_MAX="$2"; shift 2 ;;
            --bandwidth)       BANDWIDTH="$2"; shift 2 ;;
            --mtu)             MTU="$2"; shift 2 ;;
            --cpu)             PIN_CPU="$2"; shift 2 ;;
            --cpu-remote)      REMOTE_PIN_CPU="$2"; shift 2 ;;
            --no-zerocopy)     ZEROCOPY=0; shift ;;

            --scan)            SCAN_ALL=1; shift ;;
            --scan-window)     SCAN_WINDOW=1; shift ;;
            --scan-congestion) SCAN_CONGESTION=1; shift ;;
            --scan-cpu)        SCAN_CPU=1; shift ;;
            --window-list)     WINDOW_LIST="$2"; shift 2 ;;
            --congestion-list) CONGESTION_LIST="$2"; shift 2 ;;
            --scan-time)       SCAN_TIME="$2"; shift 2 ;;
            --scan-repeats)    SCAN_REPEATS="$2"; shift 2 ;;

            --ssh-host)        SSH_HOST="$2"; shift 2 ;;
            --ssh-user)        SSH_USER="$2"; shift 2 ;;
            --ssh-port)        SSH_PORT="$2"; shift 2 ;;
            --ssh-key)         SSH_KEY="$2"; shift 2 ;;
            --ssh-pass)        SSH_PASS="$2"; shift 2 ;;
            --ssh-pass-file)   SSH_PASS_FILE="$2"; shift 2 ;;
            --ssh-ask-pass)    SSH_ASK_PASS=1; shift ;;
            --sudo-pass)       SUDO_PASS="$2"; shift 2 ;;
            --sudo-pass-file)  SUDO_PASS_FILE="$2"; shift 2 ;;
            --sudo-ask-pass)   SUDO_ASK_PASS=1; shift ;;

            -d|--detach)       DETACH=1; shift ;;
            -y|--yes)          ASSUME_YES=1; INTERACTIVE=0; shift ;;
            -v|--verbose)      VERBOSE=1; shift ;;
            --json)            JSON_OUT=1; shift ;;
            --dry-run)         DRY_RUN=1; shift ;;
            --auto-install)    AUTO_INSTALL=1; shift ;;
            --no-auto-install) AUTO_INSTALL=0; shift ;;
            --no-stop-irqbalance) STOP_IRQBALANCE=0; shift ;;
            --no-nic-tune)     NIC_TUNE=0; shift ;;
            --enable-lro)      ENABLE_LRO=1; shift ;;
            -h|--help)         usage; exit 0 ;;
            -V|--version)      echo "$VERSION"; exit 0 ;;
            --)                shift; break ;;
            *)
                err "未知选项: $1"
                exit 1
                ;;
        esac
    done

    # v2.7.0: 交互式读取 SSH 密码 (不进 shell history / argv / ps), 写入 600 临时文件
    if [[ $DRY_RUN -eq 0 && $SSH_ASK_PASS -eq 1 ]]; then
        [[ -n "$SSH_PASS" ]] && warn "同时给了 --ssh-pass 和 --ssh-ask-pass, 以交互输入为准"
        local _p1
        if [[ ! -t 0 ]]; then
            die "--ssh-ask-pass 需要交互终端 (tty)"
        fi
        read -rsp "请输入远端 SSH 密码: " _p1; echo >&2
        [[ -n "$_p1" ]] || die "密码为空"
        _SSH_PASS_TMP="$(mktemp "${TMPDIR:-/tmp}/iperf3-tune.pw.XXXXXX")" || die "无法创建临时密码文件"
        chmod 600 "$_SSH_PASS_TMP"
        printf '%s' "$_p1" > "$_SSH_PASS_TMP"
        unset _p1
        SSH_PASS=""              # 不走环境变量
        SSH_PASS_FILE="$_SSH_PASS_TMP"
    fi

    if [[ $DRY_RUN -eq 0 && $SUDO_ASK_PASS -eq 1 ]]; then
        [[ -n "$SUDO_PASS" ]] && warn "同时给了 --sudo-pass 和 --sudo-ask-pass, 以交互输入为准"
        local _sp1
        if [[ ! -t 0 ]]; then
            die "--sudo-ask-pass 需要交互终端 (tty)"
        fi
        read -rsp "请输入远端 sudo 密码: " _sp1; echo >&2
        [[ -n "$_sp1" ]] || die "sudo 密码为空"
        _SUDO_PASS_TMP="$(mktemp "${TMPDIR:-/tmp}/iperf3-tune.sudo-pw.XXXXXX")" || die "无法创建临时 sudo 密码文件"
        chmod 600 "$_SUDO_PASS_TMP"
        printf '%s' "$_sp1" > "$_SUDO_PASS_TMP"
        unset _sp1
        SUDO_PASS=""
        SUDO_PASS_FILE="$_SUDO_PASS_TMP"
    fi

    # 命令行明文密码告警 (会进入 shell history / ps / 审计日志)
    if [[ -n "$SSH_PASS" ]]; then
        warn "检测到命令行明文 --ssh-pass: 可能被 shell history / ps / 审计系统记录"
        warn "  更安全的方式: --ssh-key (私钥) / --ssh-ask-pass (交互输入) / --ssh-pass-file (600 文件)"
    fi
    if [[ -n "$SUDO_PASS" ]]; then
        warn "检测到命令行明文 --sudo-pass: 可能被 shell history / ps / 审计系统记录"
        warn "  更安全的方式: --sudo-ask-pass (交互输入) / --sudo-pass-file (600 文件)"
    fi

    # 从 ssh-pass-file / sudo-pass-file 读密码文件前做权限校验
    if [[ $DRY_RUN -eq 0 && -z "$SSH_PASS" && -n "$SSH_PASS_FILE" ]]; then
        [[ -r "$SSH_PASS_FILE" ]] || die "无法读取 SSH 密码文件: $SSH_PASS_FILE"
        local perm
        perm=$(stat -c "%a" "$SSH_PASS_FILE" 2>/dev/null || echo "")
        if [[ "$perm" != "600" && "$perm" != "400" ]]; then
            warn "SSH 密码文件 $SSH_PASS_FILE 权限 $perm 不安全, 建议 chmod 600"
        fi
    fi
    if [[ $DRY_RUN -eq 0 && -z "$SUDO_PASS" && -n "$SUDO_PASS_FILE" ]]; then
        [[ -r "$SUDO_PASS_FILE" ]] || die "无法读取 sudo 密码文件: $SUDO_PASS_FILE"
        local perm_sudo
        perm_sudo=$(stat -c "%a" "$SUDO_PASS_FILE" 2>/dev/null || echo "")
        if [[ "$perm_sudo" != "600" && "$perm_sudo" != "400" ]]; then
            warn "sudo 密码文件 $SUDO_PASS_FILE 权限 $perm_sudo 不安全, 建议 chmod 600"
        fi
    fi

    case "$PROFILE" in
        balanced|aggressive|extreme) ;;
        peak)
            NIC_TUNE=0
            STOP_IRQBALANCE=0
            [[ -z "$MTU" && $ENABLE_LRO -eq 0 ]] || die "peak 档不改 MTU 或 LRO"
            [[ $max_set -eq 1 ]] || MAX_PARALLEL=8
            [[ $ret_set -eq 1 ]] || RETRANS_THRESHOLD=0.1
            [[ $util_set -eq 1 ]] || TARGET_UTILIZATION=90
            ;;
        *) die "--profile 必须是 peak|balanced|aggressive|extreme" ;;
    esac
    if [[ "$PROFILE" != peak && ( -n "$PEAK_BASELINE" || $NO_PACING -eq 1 || $peak_args -eq 1 ) ]]; then
        die "平峰对比、稳定度和限速参数仅用于 --peak"
    fi
    local name value
    for name in MAX_ROUNDS MAX_SECONDS BUDGET_MIB PORT SSH_PORT DURATION REPEATS MAX_PARALLEL MSS SCAN_TIME SCAN_REPEATS; do
        value="${!name}"
        [[ "$value" =~ ^[1-9][0-9]{0,7}$ ]] || die "$name 必须是正整数"
    done
    if (( budget_args )) && [[ "$CMD" != optimize || "$PROFILE" != peak ]]; then
        die "轮数、时间和流量预算仅适用于 optimize --peak"
    fi
    (( MAX_ROUNDS <= 8 && MAX_SECONDS <= 86400 )) || die "候选组上限 8，测速时间上限 86400 秒"
    if [[ "$CMD" == optimize && "$PROFILE" == peak ]]; then
        if [[ -z "$SSH_HOST" && ( -n "$SSH_KEY$SSH_PASS_FILE$SSH_PASS" || $SSH_ASK_PASS == 1 ) ]]; then
            die "双端调优还需要 --ssh-host，或使用 wizard 选择 4"
        fi
        [[ -r "$ADAPTER" ]] || die "调优模块缺失，请安装完整 3.2.0 包"
        if [[ -n "$WINDOW$WINDOW_LIST$PIN_CPU$REMOTE_PIN_CPU" ]] || (( SCAN_WINDOW || SCAN_CPU || SCAN_ALL )); then
            die "要测固定窗口、绑核或 --scan，请用 bench --peak。系统调优按真实默认值复测"
        fi
    fi
    (( PORT <= 65535 && SSH_PORT <= 65535 )) || die "端口范围为 1 到 65535"
    (( DURATION >= 5 && SCAN_TIME >= 3 )) || die "--time 至少 5 秒，--scan-time 至少 3 秒"
    (( MAX_PARALLEL <= 32 )) || die "--max-parallel 范围为 1 到 32"
    (( MSS >= 64 && MSS <= 65535 )) || die "--mss 范围为 64 到 65535"
    if (( SINGLE_ONLY )); then MAX_PARALLEL=1; fi
    for name in BANDWIDTH PIN_CPU REMOTE_PIN_CPU MTU; do
        value="${!name}"
        [[ -z "$value" && "$name" != BANDWIDTH ]] && continue
        [[ "$value" =~ ^(0|[1-9][0-9]{0,8})$ ]] || die "$name 必须为非负整数"
    done
    for name in TARGET_UTILIZATION SINGLE_TARGET RETRANS_THRESHOLD MIN_STABILITY MIN_RETENTION RETRANS_PENALTY; do
        value="${!name}"
        [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "$name 必须为非负数"
        if [[ "$name" != RETRANS_PENALTY ]] && num_gt "$value" 100; then die "$name 不能超过 100"; fi
    done
    if [[ "$PROFILE" == peak ]] && { num_le "$SINGLE_TARGET" 0 || num_le "$TARGET_UTILIZATION" 0; }; then
        die "peak 的两个吞吐目标必须大于 0"
    fi
    [[ "$DIRECTION" == reverse || "$DIRECTION" == forward ]] || die "--direction 必须是 reverse|forward"
    [[ "$SSH_USER" =~ ^[a-zA-Z0-9_.][a-zA-Z0-9_.-]*$ ]] || die "SSH 用户名无效"
    [[ "$SSH_HOST" != -* && ! "$SSH_HOST" =~ [[:space:]] ]] || die "SSH 地址无效"
    [[ "$CONGESTION" =~ ^[A-Za-z0-9_]+$ ]] || die "拥塞算法名称无效"
    [[ -z "$CONGESTION_LIST" || "$CONGESTION_LIST" =~ ^[a-zA-Z0-9_]+(,[a-zA-Z0-9_]+)*$ ]] || die "拥塞候选列表无效"
    [[ -z "$WINDOW_LIST" || "$WINDOW_LIST" =~ ^[0-9.KkMmGg]+(,[0-9.KkMmGg]+)*$ ]] || die "窗口列表无效"
    if [[ "$CMD" == bench || "$CMD" == optimize ]]; then
        [[ -n "$SERVER" && "$SERVER" != -* && ! "$SERVER" =~ [[:space:]] ]] || die "请填写有效 --server"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# main (sourced 时不执行)
# ---------------------------------------------------------------------------
# Wizard builds an argument array and passes through the same validation, confirmation
# and rollback code as the documented CLI. No credentials are stored in the wizard.
wizard() {
    [[ -t 0 ]] || die "向导需要交互终端"
    local action server port direction bandwidth user sshport login key host answer budget
    local -a args=()
    printf '%s\n' "iperf3-tune $VERSION" \
      "  1  只测速（单流短测）" "  2  单流和多流验收（只测速）" \
      "  3  调优本机并实测择优" "  4  通过 SSH 调优两端并实测择优" \
      "  5  看最近报告" "  6  回退本机" "  7  回退两端" "  0  退出" >&2
    read -rp "请选择 [0] " action
    case "$action" in
        0|"") return 0 ;;
        5) exec bash "$SCRIPT_PATH" status ;;
        1|2) args=(bench --peak) ;;
        3|4) require_root; args=(optimize --peak) ;;
        6|7) require_root; args=(rollback) ;;
        *) die "无效选项" ;;
    esac
    if (( action <= 4 )); then
        read -rp "B 的测速 IP 或域名 " server
        [[ -n "$server" ]] || die "请填写测速地址"
        read -rp "iperf3 端口 [5201] " port
        read -rp "方向，1 下载，2 上传 [1] " direction
        case "$direction" in
            1|"") direction=reverse ;;
            2) direction=forward ;;
            *) die "方向无效" ;;
        esac
        args+=(--server "$server" --port "${port:-5201}" --direction "$direction")
        if [[ "$action" == 1 ]]; then
            args=(bench --server "$server" --port "${port:-5201}" --direction "$direction" --single --time 10 --repeats 1)
        else
            read -rp "该方向的套餐带宽 Mbps（只填数字） " bandwidth
            [[ "$bandwidth" =~ ^[1-9][0-9]{0,8}$ ]] || die "请填写实际带宽，例如 1000"
            args+=(--bandwidth "$bandwidth" --time 10 --scan-time 4 --repeats 3)
        fi
        if [[ "$action" == 3 || "$action" == 4 ]]; then
            echo "会实测原配置和最多 3 组候选。千兆持续跑满 1 分钟约传 7.5 GB。" >&2
            read -rp "估算测速预算 MiB [65536] " budget
            args+=(--budget-mib "${budget:-65536}" --max-seconds 1200)
        fi
    fi
    if [[ "$action" == 4 || "$action" == 7 ]]; then
        echo "仅填写已核对主机身份且由你管理的 B。SSH 地址可以与测速地址不同。" >&2
        read -rp "B 的 SSH 地址 ${server:+[$server]} " host
        host=${host:-${server:-}}
        [[ -n "$host" ]] || die "请填写 SSH 地址"
        read -rp "SSH 用户 [root] " user
        read -rp "SSH 端口 [22] " sshport
        args+=(--ssh-host "$host" --ssh-user "${user:-root}" --ssh-port "${sshport:-22}")
        read -rp "登录方式，1 密码，2 密钥 [1] " login
        case "$login" in
            1|"") command -v sshpass >/dev/null || die "密码登录需 sshpass，Debian 可运行 apt-get install -y sshpass"
                   args+=(--ssh-ask-pass) ;;
            2) read -rp "SSH 私钥绝对路径 [/root/.ssh/id_ed25519] " key
               key=${key:-/root/.ssh/id_ed25519}
               [[ "$key" == /* && -r "$key" ]] || die "无法读取指定私钥"
               args+=(--ssh-key "$key") ;;
            *) die "登录方式无效" ;;
        esac
        if [[ "${user:-root}" != root ]]; then
            read -rp "远端 sudo 需要单独输入密码吗 [y/N] " answer
            if [[ "$answer" =~ ^[Yy]$ ]]; then args+=(--sudo-ask-pass); fi
        fi
    fi
    if [[ "$action" == 6 || "$action" == 7 ]]; then
        confirm_or_die "将恢复最初备份，范围为本机${host:+及远端 $host}"
    elif [[ "$action" == 3 || "$action" == 4 ]]; then
        read -rp "先只预演，检查参数和修改范围吗 [Y/n] " answer
        if [[ ! "$answer" =~ ^[Nn]$ ]]; then
            bash "$SCRIPT_PATH" "${args[@]}" --dry-run
            read -rp "预演结束。进入正式调优流程吗 [y/N] " answer
            [[ "$answer" =~ ^[Yy]$ ]] || return 0
        fi
    fi
    exec bash "$SCRIPT_PATH" "${args[@]}"
}

main() {
    if [[ "${1:-}" == wizard ]]; then
        [[ $# == 1 ]] || die "向导不接收附加参数"
        wizard
        return 0
    fi
    parse_args "$@"

    case "$CMD" in
        help|--help|-h)       usage; exit 0 ;;
        version|--version|-V) echo "$VERSION"; exit 0 ;;
    esac

    # v2.7.0: 启动期统一环境检查 (OS / bash / root / sysfs / procfs)
    preflight_check "$CMD"

    # 预演在创建目录、探测 SSH、安装依赖和运行网络测试之前返回。
    if [[ $DRY_RUN -eq 1 ]]; then
        case "$CMD" in
            tune|optimize)
                tuning_impact_items >&2
                if [[ "$CMD" == optimize && "$PROFILE" == peak ]]; then
                    [[ -z "$SSH_HOST" ]] || log "[dry-run] SSH $SSH_USER@$SSH_HOST 端口 $SSH_PORT，预演不登录"
                    log "[dry-run] 比较原设置与候选，优先 ${CONGESTION}，候选 ${CONGESTION_LIST:-bbr,cubic}。实际落盘值由实测决定"
                    log "[dry-run] 只试用发送端已有算法。不会把测速并发或每连接限速设为系统参数"
                else
                    build_sysctl "$PROFILE" >&2
                fi ;;
            recover) log "[dry-run] 将恢复中断试用时保存的原值"; return 0 ;;
            rollback) log "[dry-run] 将恢复已有备份，未执行"; return 0 ;;
        esac
        if [[ "$CMD" == bench || "$CMD" == optimize ]]; then
            run_benchmark validate
            log "[dry-run] $SERVER:$PORT $DIRECTION 1..$MAX_PARALLEL 流，实际带宽 $BANDWIDTH Mbps，正式 ${DURATION}s × $REPEATS"
            if [[ "$PROFILE" == peak ]]; then
                log "[dry-run] 单流目标 $SINGLE_TARGET%，多流 $TARGET_UTILIZATION%，重传上限 $RETRANS_THRESHOLD%，稳定度下限 $MIN_STABILITY%"
            fi
        fi
        return 0
    fi
    if [[ "$CMD" == bench || "$CMD" == optimize ]]; then
        check_dependencies python3 iperf3 jq >&2
        run_benchmark validate
    fi

    if [[ $DETACH -eq 1 ]]; then
        case "$CMD" in
            bench|optimize) detach_to_background "$@" ;;
            *) die "--detach 只能用于 bench / optimize" ;;
        esac
    fi

    if [[ "$CMD" == rollback || "$CMD" == tune || "$CMD" == recover ]]; then
        ensure_dirs
        exec 9>"$STATE_DIR/benchmark.lock"
        flock -n 9 || die "存在进行中的任务，请稍后再试"
    fi
    if [[ "$CMD" != recover && -f "$STATE_DIR/adaptive.pending.json" ]] && cmd_mutates_system "$CMD"; then
        die "仍有未完成的试用。请在任务退出后执行 recover"
    fi
    # PID file (仅 bench/optimize 在前台跑时)。EXIT 时同时清理 PID 与临时密码文件。
    if [[ "$CMD" == "bench" || "$CMD" == "optimize" ]]; then
        ensure_dirs
        if command -v flock >/dev/null; then
            exec 9>"$STATE_DIR/benchmark.lock"
            flock -n 9 || die "同一状态目录已有测速任务，避免并发干扰"
        fi
        if [[ "$CMD" == optimize && -e "$STATE_DIR/adaptive.pending.json" ]]; then
            die "仍有试用记录，请先核对状态并在任务结束后执行 recover"
        fi
        echo "$$" > "$PID_FILE"
        trap 'stop_remote_iperf3_if_started || true; rm -f "$PID_FILE"; _cleanup_tmp' EXIT
    fi

    case "$CMD" in
        detect)   cmd_detect ;;
        tune)     cmd_tune ;;
        bench)    cmd_bench || exit $? ;;
        optimize) cmd_optimize ;;
        rollback) cmd_rollback ;;
        recover)  adaptive_recover ;;
        status)   cmd_status ;;
        watch)    cmd_watch ;;
        tail)     cmd_tail ;;
        stop)     cmd_stop ;;
        selftest) cmd_selftest ;;
    esac
}

# v2.9.1: 自检命令 — 不需要 iperf3/网络/root, 验证本版关键修复是否生效。
# 退出码 0 = 全过; 非 0 = 有项不符合预期 (便于 CI 校验拿到的是正确版本)。
cmd_selftest() {
    local pass=0 fail=0
    _t() { # _t 描述 实际 期望
        if [[ "$2" == "$3" ]]; then pass=$((pass+1)); printf '  %s✓%s %-44s = %s\n' "${C_GREEN}" "${C_RESET}" "$1" "$2" >&2
        else fail=$((fail+1)); printf '  %s✗%s %-44s = %s (期望 %s)\n' "${C_RED}" "${C_RESET}" "$1" "$2" "$3" >&2; fi
    }
    log "${C_BOLD}========== iperf3-tune 自检 (v${VERSION}) ==========${C_RESET}"

    log "${C_BOLD}[#9] CPU mask 生成 (>32 核不溢出)${C_RESET}"
    _t "cpu_mask_all 64"        "$(cpu_mask_all 64)"        "ffffffff,ffffffff"
    _t "cpu_mask_all 128"       "$(cpu_mask_all 128)"       "ffffffff,ffffffff,ffffffff,ffffffff"
    _t "cpu_mask_all 48"        "$(cpu_mask_all 48)"        "ffff,ffffffff"
    _t "cpu_mask_single 63/64"  "$(cpu_mask_single 63 64)"  "80000000,0"
    _t "cpu_mask_single 32/64"  "$(cpu_mask_single 32 64)"  "1,0"

    log "检查测速模块和参数解析"
    _t "测速模块可用" "$(SERVER=localhost run_benchmark validate >/dev/null 2>&1 && echo yes || echo no)" "yes"
    _t "系统调优模块" "$(python3 -IB "$ADAPTER" -h >/dev/null 2>&1 && echo yes || echo no)" "yes"
    _t "调优默认择优" "$(parse_args optimize --server localhost; echo "$PROFILE")" "peak"
    _t "仅单流" "$(parse_args bench --server localhost --single --scan; echo "$MAX_PARALLEL")" "1"
    _t "peak 验收默认值" "$(parse_args bench --peak --server localhost; echo "$MAX_PARALLEL/$RETRANS_THRESHOLD/$TARGET_UTILIZATION")" "8/0.1/90"
    _t "peak 不动硬件" "$(parse_args tune --peak; echo "$NIC_TUNE")" "0"

    log "${C_BOLD}[#8] LRO 默认关 / 网卡可回退${C_RESET}"
    _t "ENABLE_LRO 默认值"         "$ENABLE_LRO"               "0"
    _t "NIC_TUNE 默认值"           "$NIC_TUNE"                 "1"
    _t "restore_nic 已定义"        "$(declare -F restore_nic >/dev/null && echo yes || echo no)" "yes"

    _t "密码模式强制 password 认证" \
       "$(declare -f _ssh_prefix | grep -c 'PreferredAuthentications=password' || true)" "1"

    log "${C_BOLD}[崩栈修复] tuning_impact_items / 窗口实测定容${C_RESET}"
    local _ti_rc; tuning_impact_items >/dev/null 2>&1; _ti_rc=$?
    _t "tuning_impact_items 返回0(不崩)" "$_ti_rc" "0"
    _t "detect_nic_speed_mbps 已定义"   "$(declare -F detect_nic_speed_mbps >/dev/null && echo yes || echo no)" "yes"

    log "${C_BOLD}[日志可信度] sysctl 验证 / 多流结论${C_RESET}"
    _t "sysctl_writable 已定义(可靠试写)" "$(declare -F sysctl_writable >/dev/null && echo yes || echo no)" "yes"
    _t "预检不写 sysctl" "$(declare -f preflight_check | grep -c 'sysctl_writable' || true)" "0"
    echo "" >&2
    if (( fail == 0 )); then
        ok "自检全部通过 (${pass}/${pass}); 本版 v${VERSION} 关键修复均生效"
        return 0
    else
        err "自检有 ${fail} 项不符合预期 (通过 ${pass})"
        return 1
    fi
}


# 仅当作为脚本运行时执行 main; 被 iperf3-tuned.sh source 时跳过
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
