#!/usr/bin/env bash
#
# install.sh — iperf3-tune 一键安装
#
# 安装目标:
#   - /usr/local/sbin/iperf3-tune    (主脚本)
#   - /usr/local/sbin/iperf3-tuned   (daemon 脚本)
#   - /etc/iperf3-tune/              (配置目录)
#   - /var/lib/iperf3-tune/          (状态目录)
#   - /var/log/iperf3-tune/          (日志目录)
#
# 支持发行版:
#   - Debian / Ubuntu / Mint / Kali / Pop / Deepin
#   - RHEL / CentOS / Rocky / AlmaLinux / Fedora / Amazon Linux / Oracle Linux / openEuler
#   - Arch / Manjaro / EndeavourOS / Garuda
#   - Alpine
#   - openSUSE / SLES
#
# 不会自动启用 systemd timer, 装完手动跑:
#   sudo iperf3-tuned init
#   sudo iperf3-tuned install
#

set -Eeuo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-/usr/local/sbin}"

if [[ -t 1 ]]; then
    C_GREEN=$'\033[0;32m'; C_YELLOW=$'\033[0;33m'; C_RED=$'\033[0;31m'
    C_BOLD=$'\033[1m'; C_RESET=$'\033[0m'
else
    C_GREEN=""; C_YELLOW=""; C_RED=""; C_BOLD=""; C_RESET=""
fi

say()  { printf '%s==>%s %s\n' "${C_GREEN}" "${C_RESET}" "$*"; }
warn() { printf '%s!! %s%s\n' "${C_YELLOW}" "$*" "${C_RESET}"; }
die()  { printf '%sERROR:%s %s\n' "${C_RED}" "${C_RESET}" "$*"; exit 1; }

[[ "$(uname -s)" == "Linux" ]] || die "本工具依赖 sysctl / ethtool / procfs / sysfs, 仅支持 Linux (当前: $(uname -s))"
[[ $EUID -eq 0 ]] || die "需要 root: sudo $0 $*"

for f in iperf3-tune.sh iperf3-tuned.sh iperf3_bench.py iperf3_optimize.py; do
    [[ -s "$SRC_DIR/$f" ]] || die "缺少 $f，请完整解压新版"
done
bash -n "$SRC_DIR/iperf3-tune.sh"
bash -n "$SRC_DIR/iperf3-tuned.sh"
# 1) 检测系统
say "检测系统..."
OS_ID="unknown"; OS_VER="unknown"; OS_LIKE=""
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VER="${VERSION_ID:-unknown}"
    OS_LIKE="${ID_LIKE:-}"
fi
echo "  OS:     $OS_ID $OS_VER"
echo "  Arch:   $(uname -m)"
echo "  Kernel: $(uname -r)"
echo "  CPU:    $(nproc) cores"
echo "  Mem:    $(awk '/MemTotal/ {printf "%.1f GB", $2/1024/1024}' /proc/meminfo)"

# 2) 选包名 + 安装
say "安装依赖..."

install_with_apt() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -q --no-install-recommends \
        python3 jq iperf3 ethtool iproute2 sysstat bc tar iputils-ping util-linux procps openssh-client
}
install_with_dnf() {
    dnf install -y -q epel-release 2>/dev/null || true
    dnf install -y -q python3 jq iperf3 ethtool iproute sysstat bc tar iputils util-linux
}
install_with_yum() {
    yum install -y -q epel-release 2>/dev/null || true
    yum install -y -q python3 jq iperf3 ethtool iproute sysstat bc tar iputils util-linux
}
install_with_pacman() {
    pacman -Sy --noconfirm --needed python jq iperf3 ethtool iproute2 sysstat bc tar iputils util-linux
}
install_with_apk() {
    apk update >/dev/null 2>&1 || true
    apk add --no-cache python3 jq iperf3 ethtool iproute2 sysstat bc tar iputils-ping util-linux
}
install_with_zypper() {
    zypper --non-interactive refresh >/dev/null 2>&1 || true
    zypper --non-interactive install --no-recommends \
        python3 jq iperf3 ethtool iproute2 sysstat bc tar iputils util-linux
}

# 优先按 ID 选择, 不识别则按 ID_LIKE 兜底
id_lower="$(echo "$OS_ID" | tr '[:upper:]' '[:lower:]')"
like_lower="$(echo "$OS_LIKE" | tr '[:upper:]' '[:lower:]')"

case "$id_lower" in
    debian|ubuntu|raspbian|linuxmint|kali|elementary|pop|deepin|zorin|mx|parrot|tuxedo|neon|peppermint|lmde)
        install_with_apt
        ;;
    centos|rhel|rocky|almalinux|ol|cloudlinux|scientific|virtuozzo|euleros|openeuler)
        if command -v dnf >/dev/null 2>&1; then install_with_dnf
        else install_with_yum; fi
        ;;
    fedora)
        install_with_dnf
        ;;
    amzn)
        if command -v dnf >/dev/null 2>&1; then install_with_dnf
        else install_with_yum; fi
        ;;
    arch|manjaro|endeavouros|garuda|artix|arcolinux|cachyos)
        install_with_pacman
        ;;
    alpine|postmarketos)
        install_with_apk
        ;;
    opensuse-leap|opensuse-tumbleweed|opensuse|sles|sled)
        install_with_zypper
        ;;
    *)
        # 按 ID_LIKE 兜底
        case "$like_lower" in
            *debian*|*ubuntu*) install_with_apt ;;
            *rhel*|*fedora*|*centos*)
                if command -v dnf >/dev/null 2>&1; then install_with_dnf
                else install_with_yum; fi
                ;;
            *arch*)  install_with_pacman ;;
            *suse*)  install_with_zypper ;;
            *)
                # 按可用工具二级兜底
                if command -v apt-get >/dev/null 2>&1; then install_with_apt
                elif command -v dnf >/dev/null 2>&1; then install_with_dnf
                elif command -v yum >/dev/null 2>&1; then install_with_yum
                elif command -v pacman >/dev/null 2>&1; then install_with_pacman
                elif command -v apk >/dev/null 2>&1; then install_with_apk
                elif command -v zypper >/dev/null 2>&1; then install_with_zypper
                else
                    warn "未识别的发行版 ($OS_ID), 也找不到已知包管理器"
                    warn "请手动安装: python3 jq iperf3 ethtool iproute2 sysstat bc tar"
                fi
                ;;
        esac
        ;;
esac

# 3) 检查关键依赖
MISSING=()
for cmd in python3 jq iperf3 ethtool ip sysctl awk; do
    command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done
[[ ${#MISSING[@]} -gt 0 ]] && die "依赖缺失: ${MISSING[*]}"

python3 -I -c 'import sys; sys.exit(sys.version_info < (3,8))' || die "需要 Python 3.8 或更新版本"
[[ -r "$SRC_DIR/iperf3_bench.py" ]] || die "缺少测速模块，请完整解压项目"

bash "$SRC_DIR/iperf3-tune.sh" selftest >/dev/null 2>&1 || die "源码自检失败，未升级"
# 4) 检查 BBR 内核支持
say "检查 BBR 支持..."
if modprobe tcp_bbr 2>/dev/null; then
    if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo "  BBR: 可用"
    else
        warn "  BBR 模块加载了但不在 available 列表里, 可能内核版本太老"
    fi
else
    warn "  BBR 模块加载失败 (内核 < 4.9 ?), profile 仍可用但拥塞控制会回退"
fi

# 5) 创建目录
say "创建目录..."
mkdir -p /etc/iperf3-tune /var/lib/iperf3-tune /var/log/iperf3-tune
chmod 700 /etc/iperf3-tune /var/lib/iperf3-tune
chmod 755 /var/log/iperf3-tune

# 6) 安装脚本
say "安装脚本到 ${INSTALL_DIR}/"
install -d "${INSTALL_DIR}"
install -m 0644 "${SRC_DIR}/iperf3_optimize.py" "${INSTALL_DIR}/iperf3_optimize.py"
install -m 0644 "${SRC_DIR}/iperf3_bench.py" "${INSTALL_DIR}/iperf3_bench.py"
install -m 0755 "${SRC_DIR}/iperf3-tune.sh"  "${INSTALL_DIR}/iperf3-tune"
install -m 0755 "${SRC_DIR}/iperf3-tuned.sh" "${INSTALL_DIR}/iperf3-tuned"
# daemon 脚本会 source 主脚本, 它通过 $SCRIPT_DIR 寻找, 我们打个兼容符号
ln -sf "${INSTALL_DIR}/iperf3-tune" "${INSTALL_DIR}/iperf3-tune.sh"
ln -sf "${INSTALL_DIR}/iperf3-tuned" "${INSTALL_DIR}/iperf3-tuned.sh"

# 7) 验证
say "验证安装..."
if "${INSTALL_DIR}/iperf3-tune" --help >/dev/null 2>&1; then
    _installed_ver=$("${INSTALL_DIR}/iperf3-tune" --version 2>/dev/null || echo "?")
    [[ "$_installed_ver" == 3.2.0 ]] || die "安装版号不符，停止"
    echo "  iperf3-tune: OK (已安装版本 ${_installed_ver}, 路径 ${INSTALL_DIR}/iperf3-tune)"
    # v2.9.2: 自检关键修复是否生效 (不需要 iperf3/网络/root)
    if "${INSTALL_DIR}/iperf3-tune" selftest >/dev/null 2>&1; then
        echo "  selftest:   通过 (关键修复均生效)"
    else
        die "已安装程序自检失败，请检查完整解压目录"
    fi
    # 若 PATH 里还有别的 iperf3-tune, 提醒避免跑到旧的
    _which=$(command -v iperf3-tune 2>/dev/null || echo "")
    if [[ -n "$_which" && "$_which" != "${INSTALL_DIR}/iperf3-tune" ]]; then
        echo "  ${C_YELLOW}注意: PATH 中 'iperf3-tune' 实际指向 ${_which}, 可能是旧版本!${C_RESET}"
        echo "  ${C_YELLOW}      请用全路径 ${INSTALL_DIR}/iperf3-tune, 或调整 PATH 顺序${C_RESET}"
    fi
else
    die "iperf3-tune 调用失败"
fi

# 8) 结束
cat <<EOF

${C_BOLD}========== 安装完成 ==========${C_RESET}

先在你管理的 B 上启动 iperf3 -s，限制测速端口来源。
在 A 上启动向导
  sudo ${INSTALL_DIR}/iperf3-tune wizard

1 和 2 只测速。3 调本机。4 会询问 SSH 信息，比较两端系统设置。
未达标时也会保留综合实测最好的有效配置。没启用新的定时任务。
EOF
