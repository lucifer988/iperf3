# iperf3-tune 3.2.0

想知道两台 Linux 机器之间能跑多快，选 **1**。想让脚本对比两台机器的 TCP 参数，把表现最好的一组留下，选 **4**。

**没跑到目标速度，也会保留实测最好的可用配置。** 最后看两行结果。比如看到「线路验收 未达标」和「配置处理 applied」，说明本轮有指标低于目标，但脚本已经把选中的参数写进系统并读回核实了。

## 1. 先分清两台机器

- **A 是客户端**，你在这里安装、输入命令、看结果。
- **B 是测速服务端**。从 A 下载时，B 负责发数据。想调整 B 的发送算法，需要 B 的 SSH 管理权限。
- 只在你有权测试的机器间运行。云安全组和防火墙只允许 A 的来源 IP 访问 B 的 TCP 5201。SSH 用你平常的管理端口。

测速会占用线路。千兆持续跑满一分钟约传输 7.5 GB。调优会试改系统参数，可能影响同机其他业务。先保留云控制台等应急登录方式，尽量选业务低峰。

## 2. 在 B 启动测速服务

以下命令按 Debian / Ubuntu 的 **root 终端**写。普通账号可先执行 `sudo -i`。

```bash
apt-get update && apt-get install -y iperf3
```

如果安装过程问要不要常驻运行，临时测试选 No。已经有服务在 5201 监听就直接到下一步。否则运行

```bash
iperf3 -s -p 5201
```

看到 `Server listening on 5201`，保持这个窗口开着。别加 `-1`，脚本要连很多次。测完后在这个窗口按 Ctrl+C 结束。双端模式也能按需临时启动 B 的服务，结束时尝试清理自己启动的进程。

## 3. 在 A 安装或从旧版升级

把收到的 **iperf3-tune-3.2.0.zip** 上传到 A 的 `/root/`。如果以前启用过定时调优，先停用旧任务，确认没有正在运行的测速，并备份 `/etc/iperf3-tune` 和 `/var/lib/iperf3-tune`。升级不需要先卸载。

在 **A 的 root 终端**把这一整段复制进去。每一步成功才会继续。解压用新目录，保留以前的源码。

```bash
apt-get update &&
apt-get install -y unzip &&
work=$(mktemp -d /root/iperf3-3.2.0.XXXXXXXX) &&
unzip -q /root/iperf3-tune-3.2.0.zip -d "$work" &&
cd "$work/iperf3-tune-3.2.0" &&
sha256sum -c SHA256SUMS &&
test "$(bash ./iperf3-tune.sh --version)" = 3.2.0 &&
bash ./install.sh &&
test "$(/usr/local/sbin/iperf3-tune --version)" = 3.2.0 &&
/usr/local/sbin/iperf3-tune selftest &&
pwd
```

看到 `3.2.0` 和 `自检全部通过` 再继续。记下最后一行目录，卸载时会用到。安装会补依赖、尝试加载 BBR 模块，不会立即开始调优。

已经完整解压的人，进入含 `install.sh` 的新版目录，运行 `bash ./install.sh && /usr/local/sbin/iperf3-tune --version` 即可。只下载源码，系统命令仍是旧版。

**B 用 SSH 密码登录**时，在 A 额外执行

```bash
apt-get install -y sshpass
```

使用密钥且远端不需要输入 sudo 密码时，可以跳过这条。

## 4. 在 A 打开向导

```bash
/usr/local/sbin/iperf3-tune wizard
```

| 选项 | 适合什么情况 | 会改哪些系统参数 |
| --- | --- | --- |
| 1 | 下载或上传短测，一条连接 | 只测速 |
| 2 | 检查单流和多流能否达到套餐带宽 | 只测速 |
| 3 | 只能管理 A | 只调 A |
| **4** | **能管理两台机器，想自动比较后保留最佳设置** | **调 A 和 B** |
| 5 | 看最近一次报告和本机当前算法 | 只查看 |
| 6 / 7 | 恢复备份 | 6 恢复 A，7 恢复 A 和 B |
| 0 | 退出 | 无 |

### 选 4 后怎么填

先用平时的 SSH 方式登录 B，核对主机指纹和账号权限。不要为了测速打开原本禁用的 root 密码登录。

| 屏幕提示 | 输入什么 |
| --- | --- |
| B 的测速 IP 或域名 | B 的实际地址，只填 IP 或域名，不带端口 |
| iperf3 端口 | 默认 5201，直接回车 |
| 方向 | 1 测 A 下载，2 测 A 上传。每次只优化一个方向 |
| 套餐带宽 | 例如 1000，按这个方向的实际 Mbps 填。不要照抄网卡的标称速率 |
| 测速预算 | 回车使用 65536 MiB，即 64 GiB。按流量收费时按需调小 |
| SSH 地址 | 同一地址直接回车。使用独立管理地址时填 B 的管理地址 |
| SSH 用户、端口 | 默认 root 和 22，改成你平时使用的值 |
| 登录方式 | 1 输入密码，2 填 A 上的私钥绝对路径。非 root 账号要能使用 sudo |
| 先只预演 | 回车看修改范围。预演不登录 B，不发测速流量 |
| 进入正式调优 | 输入 y，再按提示输入密码。密码不回显。读完影响说明后输入 y 确认 |

如果你选了 4，但 SSH 连不上，脚本会停下来提示。想仅调 A，重新打开向导选 3。没有 SSH 时，测下载只能调整 A 的接收参数。

## 5. 调完看哪里

原配置先参加一次正式测速。随后程序临时应用候选参数，在每台获授权的主机上读回核对，用新建的 TCP 连接复测。默认最多试 3 组新参数。预算允许时会额外复核领先的新方案，速度掉下来会重新排名。

先看「配置处理」，再看「线路验收」。

| 配置处理 | 实际发生了什么 |
| --- | --- |
| `applied` | 已写入最佳可用系统参数，并核对运行值和持久文件 |
| `kept_original` | 调优前的配置得分最高或并列，已恢复原值，保留原文件 |
| `no_valid_result` | 没取得能确认的正式结果，已恢复试用前的配置 |
| `error` | 探测、写入或核对时出错。先看错误信息，如有未恢复提示按第 7 节处理 |

| 线路验收 | 退出码 | 含义 |
| --- | --- | --- |
| `passed` | 0 | 本次要求的组都达标 |
| `unmet` | 2 | 有指标未达标，仍会选优 |
| `inconclusive` | 3 | 缺少容量、样本或统计值，不能确认达标 |
| `failed` | 1 | 测试或配置处理遇到错误。仅部分组有有效数据时，仍可能根据有效组择优 |

默认要求单流达到带宽的 80%，多流总速度达到 90%，稳定度至少 85%，最差一轮的估算重传率不超过 0.1%。例如 1000 Mbps 的线路，单流需达到 800 Mbps，多流需达到 900 Mbps。测速重传率不能直接当作实际丢包率。

**怎么选最好的一组**　先看是否通过整体验收，再看有效组数和完整统计。条件相同时，速度越快、重传越低、越稳定，得分越高。单流和多流共同决定一套系统配置。没有合格组时依然按这套顺序选。只有短测成绩、实际发送算法与申请值不符等情况不能作为写入依据。

**哪些设置会留下**　脚本按方向比较发送端默认拥塞控制、TCP 自动缓冲上限等内核参数。新方案胜出时写到相应主机的 `/etc/sysctl.d/99-iperf3-tune.conf`。已有连接可能要重新建立才会使用新的默认算法。流数、固定窗口、绑核、每条连接的限速属于应用选项，不会给整台机器套上测速限速，也不会自动把单连接变成 8 条。

### 查看最终选择和每一轮成绩

在 A 上执行

```bash
/usr/local/sbin/iperf3-tune status
jq '{status, deployment, error}' /var/lib/iperf3-tune/state.json
```

每轮的单流、多流、评分和是否参与最终排名

```bash
jq '.optimization.rounds[]? | {name, cc, score, eligible, status,
  single_Mbps: .single.bandwidth_mbps, multi_Mbps: .multi.bandwidth_mbps,
  single_retrans_pct: .single.worst_retrans_pct,
  multi_retrans_pct: .multi.worst_retrans_pct, mismatch}' /var/lib/iperf3-tune/state.json
```

下一次测速会覆盖 `state.json`。最近一次成功完成择优的报告单独保存在 `/var/lib/iperf3-tune/best-system.json`，普通测速不会覆盖。报告记录当时的状态，执行回退后请在相应机器上核对当前值。

```bash
sysctl net.ipv4.tcp_congestion_control net.ipv4.tcp_rmem net.ipv4.tcp_wmem
```

## 6. 直接用命令调两端

已用向导选 4 就不必再跑。把下面两处 `192.0.2.10` 都换成 B 的地址，带宽、账号和端口按实际填写。整段是预演。

```bash
/usr/local/sbin/iperf3-tune optimize --peak \
  --server 192.0.2.10 --port 5201 --bandwidth 1000 \
  --ssh-host 192.0.2.10 --ssh-user root --ssh-port 22 --ssh-ask-pass \
  --time 10 --scan-time 4 --repeats 3 --max-rounds 3 \
  --max-seconds 1200 --budget-mib 65536 --dry-run
```

正式运行去掉最后的 `--dry-run`。密钥登录把 `--ssh-ask-pass` 换成 `--ssh-key /root/.ssh/id_ed25519` 并填写实际路径。需要单独的远端 sudo 密码时加 `--sudo-ask-pass`。测上传加 `--direction forward`，带宽改为上行容量。

- 向导使用以上时长和预算。直接使用 `optimize --peak` 且不指定这些参数时，每次正式采样 30 秒，默认 3 次，时间预算 1800 秒，流量预算 131072 MiB。
- 预算按每次测量估算，含预热，不能保证账单上限。剩余额度不足时，程序停止发起新测速，用已经完整测完的组择优。预算过小可能只够测原配置。SSH 准备、写入和恢复还需要时间。
- `--single` 只按单流排名。只想测速时用 `bench`。单独执行 `tune` 会直接应用指定档位，不参与对比。3.2.0 中 `optimize` 默认使用 `peak`。显式指定其他档位时仍沿用旧版固定调优流程。

## 7. 想恢复原状

**正常跑完后要撤销**，先停用已有的定时调优，再打开向导选 6 或 7。回退会恢复首次保存的备份，连续调优多次也不会逐次撤销。升级前已经调过 3.1.0 的用户，备份可能早于这次升级。

**断电或强制终止后出现未完成试用提示**，确认两端都没有正在运行的任务，再在 A 上执行下列命令。仅调本机时只执行第一条。双端调优时只执行第二条，换成实际 SSH 参数。

```bash
/usr/local/sbin/iperf3-tune recover
```

```bash
/usr/local/sbin/iperf3-tune recover --ssh-host 192.0.2.10 --ssh-user root --ssh-port 22 --ssh-ask-pass
```

`recover` 恢复中断前的本轮快照。若 SSH 一直不可用，可在 B 的 root 终端运行 `bash /var/lib/iperf3-tune/adaptive-tune.sh recover`。跨主机断网可能导致两端状态不同，务必分别核对。不要手动删除 `adaptive.pending.json`。

**卸载**时先确认两端回退完成，再到 A 的解压目录执行 `bash ./uninstall.sh`。卸载只处理本机，依赖、状态和日志目录会保留。

## 常见问题

| 现象 | 处理方法 |
| --- | --- |
| 仍显示 2.9.5 或 3.1.0 | 重新按第 3 节从本包安装，检查 `/usr/local/sbin/iperf3-tune --version` |
| 连接被拒绝或超时 | 在 B 运行 `ss -ltn 'sport = :5201'`，检查监听、端口和允许来源 |
| 发送算法不一致 | 确认 SSH 和测速地址指向同一台 B，检查服务端是否强制指定算法、两端 iperf3 是否报告实际算法 |
| 没有 BBR | 只用发送端内核已经提供的算法，运行 `sysctl net.ipv4.tcp_available_congestion_control` 查看 |
| 速度仍达不到目标 | 核对套餐上下行、两端 CPU 和时段。高重传时先检查拥塞和出口，调参无法解除线路限速 |
| Debian 12 显示 iperf3 3.12 | 那是测速程序版本。管理脚本应显示 3.2.0。多流测试时留意单核负载 |

[完整参数、平峰对比和后台运行](ADVANCED.md) · [验证记录与测试范围](VALIDATION.md)
