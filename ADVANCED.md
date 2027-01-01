# iperf3-tune 3.2.0 进阶手册

第一次安装或需要向导，请先看 [README](README.md)。下文的源码示例都在本包解压目录执行。

用 iperf3 测量两台 Linux 主机之间的 TCP 吞吐量、重传率和稳定度。你可以分别测一条连接的速度（单流）和多条连接的总速度（多流），也可以比较同一条线路在平峰和晚高峰的表现。

**第一次用，先跑 [单流测速](#第一次测速)。** 对端只需运行 iperf3，本机用普通账号即可。装好测速依赖后，直接从源码目录运行即可，无需配置 SSH 或调整系统参数。

| 你的目标 | 用什么命令 | 会改系统网络配置吗？ |
| --- | --- | --- |
| [测下载或上传](#第一次测速) | `bench --single` | 否 |
| [按套餐带宽验收](#按带宽验收) | `bench --peak` | 否 |
| [比较两个时段](#比较平峰和晚高峰) | `bench --peak --baseline` | 否 |
| [查看本机瓶颈](#检查本机) | `detect` | 否 |
| [调整本机或两端](#系统调优) | `tune` 只调本机，`optimize` 调完再测 | 是 |
| [恢复原配置](#回退与卸载) | `rollback` | 是 |

[读懂报告](#读懂报告) · [参数速查](#参数速查) · [后台运行](#后台运行) · [定时任务](#定时任务) · [常见问题](#常见问题) · [开发与验证](#开发与验证)

## 第一次测速

以下以 Debian / Ubuntu 为例。**A 是客户端**，运行本项目。**B 是服务端**，运行 iperf3。无论测哪个方向，都在 A 上发起连接。

| 想测 A 的哪一侧 | 数据从哪儿到哪儿 | A 上的参数 |
| --- | --- | --- |
| 下行，也就是下载 | B 发送 → A 接收 | 默认 `--direction reverse`，对应 iperf3 的 `-R` |
| 上行，也就是上传 | A 发送 → B 接收 | `--direction forward` |

> 只在有权测试的主机之间运行。测速会占用业务带宽，跑满 1 Gbps 一分钟约传输 7.5 GB。按流量计费时先做短测，完整验收会多次传输数据。

### 1. 在 B 上启动服务

```bash
sudo apt-get update
sudo apt-get install -y iperf3
iperf3 -s -p 5201
```

看到 `Server listening on 5201` 后，保持这个终端打开。防火墙和云安全组只需允许 A 的来源地址访问 B 的 TCP 5201。若已有 iperf3 在该端口监听，直接复用。所有测试结束后，用 `Ctrl+C` 停止自己手动启动的服务。

### 2. 进入本包解压目录

只从源码测速时，在 A 安装依赖并检查版本。若已经按首页教程安装，可以直接用系统命令替换下文的 `bash ./iperf3-tune.sh`。

```bash
sudo apt-get update &&
sudo apt-get install -y python3 jq iperf3 iproute2 iputils-ping util-linux &&
test "$(bash ./iperf3-tune.sh --version)" = 3.2.0 &&
bash ./iperf3-tune.sh selftest
```

保留同目录的两个 Python 模块。A 需要 Bash 4+、Python 3.8+。多流测速建议两端使用 iperf3 3.16 或更新版本。表中普通测速和扫描面向 `bench`，不代表系统级寻优会应用每个测速参数。

### 3. 在 A 上测一次下行

把 `192.0.2.10` 换成 B 的 IP 或域名。后面的示例沿用这个 Bash 终端和项目目录。换了终端要重新设置变量。

```bash
SERVER=192.0.2.10
bash ./iperf3-tune.sh bench --server "$SERVER" --single --time 10 --repeats 1
```

看终端末尾的 **“正式结果”**。例如，看到 `正式结果  1 流  812.50 Mbps`，就表示 A 用一条 TCP 连接平均每秒收到 812.50 兆比特，约合 101.6 MB/s。

`--time 10` 只算正式采样。脚本还会先用一条独立连接探测 4 秒，探测前预热 1 秒，正式测试前再预热 2 秒。因此跑完一次通常至少要 17 秒。

要测上行，仍在 A 上运行下面的命令，B 不用重启。

```bash
bash ./iperf3-tune.sh bench --server "$SERVER" --direction forward \
  --single --time 10 --repeats 1
```

如果 B 使用其他端口，例如 `iperf3 -s -p 5202`，在 A 的每条测速命令中加 `--port 5202`。只想知道大致速度，到这里就可以结束了。

## 按带宽验收

`--peak` 会在**执行当时**分别检查单流和多流。它不会等到晚高峰，也不会只挑最快的一秒。`bench --peak` 只测连接，`tune --peak` 和 `optimize --peak` 才会写系统配置。

假设 A 的套餐是下行 1000 Mbps、上行 100 Mbps。把这两个数字换成你要验证的实际容量。**`--bandwidth` 是验收参照值，不会限制流量。** 云主机显示的网卡速率可能远高于套餐带宽。

```bash
DOWN=1000
UP=100
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" --dry-run
```

预演只检查参数和输入文件，不连接 B，也不生成测速报告。确认后，按需运行下面的下行或上行测试。`--json` 把报告写到标准输出，进度仍显示在终端。

**下行验收，保存到 `down.json`**

```bash
rc=0
bash ./iperf3-tune.sh bench --peak --server "$SERVER" \
  --bandwidth "$DOWN" --json > down.json || rc=$?
printf '下行退出码 %s\n' "$rc"
```

**上行验收，保存到 `up.json`**

```bash
rc=0
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --direction forward \
  --bandwidth "$UP" --json > up.json || rc=$?
printf '上行退出码 %s\n' "$rc"
```

默认先筛选并复测单流，再短测 2、4、8 流，从中选出一档多流做正式复测。每组默认测 3 次，每次正式采样 30 秒，另有 2 秒预热。一个方向的两组正式采样合计需要 3 分钟，筛选和重试另计。看到多次“筛选”属正常现象，等到“本时段”一行再读结论。

- 只验单流就加 `--single`。此时 `.multi` 为 `null`。
- 想先缩短测试，可加 `--max-parallel 4 --scan-time 3 --time 10 --repeats 3`。每组至少要有 3 次成功测量才能通过验收。

## 读懂报告

先看 `status`，再看单流 `single` 和多流 `multi` 各自的 `verdict`、`reasons` 和 `errors`。下面的命令只取关键字段，查看上行时把文件名改为 `up.json`。

```bash
jq 'def group: if . == null then null else
  {streams, samples, bandwidth_mbps, target_mbps, worst_retrans_pct,
   stability_pct, retention_pct, verdict, reasons, errors} end;
  {status, error, single: (.single | group), multi: (.multi | group)}' down.json
```

| 退出码 | 报告中的 `status` | 怎么理解 |
| ---: | --- | --- |
| 0 | `passed` | 本次要求检查的组全部达标 |
| 1 | `failed` | 预探测失败或某个必测组没有成功样本。先看 `error` 和组内 `errors` |
| 2 | `unmet` | 至少有一项明确未达标。看对应组的 `reasons` |
| 3 | `inconclusive` | 证据不足，例如未填容量、成功次数不够或缺少统计值 |

普通 `bench` 返回 `ok` 和退出码 0，只说明拿到了有效结果。参数或依赖检查失败时，程序可能在写出 JSON 前就退出。后台启动命令的退出码也不能代替最终报告。

### 用一个例子看懂门槛

假设下行容量填了 1000 Mbps，单流测到 760 Mbps，4 流合计测到 945 Mbps。即使重传和稳定度都合格，整体仍是 `unmet`。多流已超过 900 Mbps 的目标，单流还差 40 Mbps 才到 800 Mbps。`.best` 只保留评分排序最靠前的一组，单看它会漏掉另一组的问题。

| 检查项 | 默认通过条件 | 修改门槛 |
| --- | --- | --- |
| 单流接收速度 | 各轮中位数 ≥ 容量的 80% | `--single-target 80` |
| 多流接收总速度 | 各轮中位数 ≥ 容量的 90% | `--target-utilization 90` |
| 估算重传率 | 每组最差一轮 ≤ 0.1% | `--retrans-threshold 0.1` |
| 稳定度 | 每组 ≥ 85% | `--min-stability 85` |
| 相对平峰的速度保留率 | 提供基准时，每组 ≥ 85% | `--min-retention 85` |

<details>
<summary>指标怎么算？为什么重传中位数为零也可能未通过？</summary>

- **速度**取每轮接收端的平均吞吐，再对各轮取中位数。多流使用合计速度，不需要再乘流数。
- **重传率**按 `100 × 发送端重传次数 ÷ 向上取整(发送字节数 ÷ MSS)` 估算。它与链路丢包率含义不同。默认 MSS 为 1448 字节，`--mss` 只改变估算口径。缺失的重传统计不会按零处理。
- **重传看最差一轮**。三轮重传率若为 0%、0%、0.101%，`retrans_rate_pct` 的中位数为 0%，但 `worst_retrans_pct` 已超过默认上限。
- **稳定度**衡量低速时段离典型速度有多远。取各轮平均速度和各轮秒级速度第 10 百分位数（P10）中的最小值，除以各轮平均速度的中位数，再乘 100。忽略预热和不完整的短尾。秒级数据取自 A，所以下行看接收端，上行看发送端。
- 若部分测次失败、秒级统计不足或多次测得的发送端算法不一致，该组不能通过。多种情况并存时，整体结果的优先顺序是 `failed`、`unmet`、`inconclusive`、`passed`。

</details>

## 比较平峰和晚高峰

**平峰时**在 A 上保存一份下行报告。如果上面的 `down.json` 就是平峰时测得的有效报告，可以用 `cp down.json normal.json` 代替这次测速。

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" \
  --bandwidth "$DOWN" --json > normal.json
```

**晚高峰时**用相同条件再测一次。若重新登录，记得回到项目目录并重新设置 `SERVER` 和 `DOWN`。输入和输出必须用不同文件名，否则 Shell 会在程序读取前清空基准文件。

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" \
  --bandwidth "$DOWN" --baseline normal.json --json > evening.json
```

用下面的命令查看两组各自保留了多少速度。

```bash
jq '.status, ((.single, .multi) | select(. != null) |
    {streams, bandwidth_mbps, retention_pct, verdict, reasons})' evening.json
```

`retention_pct` 是本次速度除以平峰速度再乘 100。例如单流从 960 降至 806.4 Mbps，保留率为 84%。虽然超过千兆套餐的单流目标 800 Mbps，仍低于默认的 85% 保留率要求。

- 两次报告的服务器地址、端口、方向、容量、最大并发数、MSS、正式时长和重复次数必须一致。建议也保持相同的线路、设备和筛选参数。
- 基准必须是 `peak` 报告。每个必测组须有至少 3 次成功测量、正的接收速度及 `quality_ok: true`。单流和单流比，多流和多流比，选出的多流并发数可以不同。
- 比较上行时，两次都加 `--direction forward`，使用 `"$UP"` 和另一对文件名。一次对比只能反映这两个采样时段。

## 参数速查

所有选项都放在子命令后面。运行 `bash ./iperf3-tune.sh --help` 查看完整帮助。

| 选项 | 用法与默认值 |
| --- | --- |
| `--server`、`--port` | `bench` 和 `optimize` 必填服务器地址。端口默认 5201 |
| `--time`、`--repeats` | 正式采样默认 30 秒 × 3 次。时长至少 5 秒，`--duration` 与 `--time` 等价 |
| `--max-parallel N` | 范围 1–32。普通模式默认上限 32，`peak` 默认 8。例如，设为 6 时依次尝试 1、2、4、6 流，可能提前结束 |
| `--single` | 只测 1 流，即使同时指定扫描也不会增加流数 |
| `--scan-time`、`--scan-repeats` | 每个候选默认短测 10 秒 × 1 次。时长至少 3 秒 |
| `--bandwidth` | 按 Mbps 填整数。默认 0 表示未知，此时 `peak` 仍可测量，但无法通过验收 |
| `--json`、`-v` | 前者输出 JSON，后者增加日志并按流数保留最近一次解析用的 iperf3 原始 JSON |
| `--dry-run` | 主脚本预演。可以核对调优内容、参数和基准文件，无法验证网络或 SSH 登录 |

<details>
<summary>如何筛选拥塞算法、窗口和 CPU？</summary>

普通 `bench` 不加扫描参数时，连通性探测后直接做正式测量。开启扫描后先短测候选，再复测选中的配置。普通扫描达到目标后可能提前结束，默认目标利用率为 85%，重传率阈值为 3%。`peak` 会独立检查两组，即使单流已达标也会继续多流，除非你只要求单流。

| 想改变什么 | 选项和效果 |
| --- | --- |
| 拥塞算法 | `--scan-congestion` 比较默认算法和 `--congestion-list bbr,cubic` 中的候选。`peak` 默认已比较。显式请求的算法须与发送端报告一致 |
| TCP 窗口 | `--window 16M` 指定窗口。`--scan-window` 扩大候选范围，`--window-list 4M,16M,32M` 自选候选。手动固定窗口优先 |
| 窗口上限 | `--window-max 96M` 为默认上限。可用内存、内核收发缓冲上限和流数还会进一步约束窗口，必要时退回内核自动调节 |
| 单流绑核 | `--cpu 2` 指定 A 的 CPU，搭配 `--cpu-remote 3` 指定 B 的 CPU。`peak` 默认不绑核。`--scan-cpu` 比较候选核心，枚举 B 的核心需配置 SSH |
| 扩大扫描 | `--scan` 同时开启算法、窗口和 CPU 扫描。会明显增加用时和流量 |
| 零拷贝 | 正式测试默认尝试使用 iperf3 的 `-Z`。若不兼容，加 `--no-zerocopy` |
| 发送速率 | `--no-pacing` 关闭 `peak` 的限速对照。`--retrans-penalty` 调整评分中的重传惩罚，默认 10，不改变验收门槛 |

例如，只在单流中比较几个窗口，不修改系统配置。

```bash
bash ./iperf3-tune.sh bench --server "$SERVER" --single \
  --scan-window --window-list 4M,16M,32M --scan-time 5
```

`peak` 先测默认算法，再试其他算法和窗口。未固定窗口时，它保留内核自动调节作为候选。能测到往返时延（RTT）时，还会按每条流的带宽与时延乘积估算窗口。优先选择速度和质量都过线的配置，同档再比较得分。

若没有合格方案且高速候选存在质量问题，程序可能以实测速率和所填容量中的较小值为基准，依次尝试 97%、92%、85% 的总发送速率，按流均分。质量恢复便停止降速，原验收门槛仍有效。正式复测不理想时，每组最多再试一组配置。

`.probe` 是连通性短测，`.trials` 是候选记录，`.all` 是所有正式复测。`.single` 和 `.multi` 保存最终选中的两组结果。检查下面的输出，可以看到实际算法、各轮样本和复现单次测试的参数。`settings.per_stream_bps` 为 0 表示未限速。

```bash
jq '(.single, .multi) | select(. != null) |
  {streams, effective_congestion, settings, runs, argv}' down.json
```

这些参数只用于本次 iperf3 连接。测速选中的算法和窗口不会自动设成系统默认值。

</details>

## 检查本机

在 A 上运行 `detect` 不需要 root。它检查 CPU、内存、TCP 缓冲区和主网卡。先看 `primary_bottleneck` 指向哪一项，再读对应的 `recommend`。安装 `ethtool` 和 `sysstat` 可以获取更完整的网卡和 CPU 信息。

```bash
bash ./iperf3-tune.sh detect --json > host.json
jq '{primary_bottleneck, cpu, memory, nic}' host.json
```

多网卡主机先核对 `.nic.iface`。脚本先查 IPv4 默认路由，再查 IPv6 默认路由。可用 `PRIMARY_IFACE=ens3 bash ./iperf3-tune.sh detect` 指定检查对象。此变量不改变测速流量的实际路由。

## 系统调优

**只测速的用户可以跳过本节。** 调优可能影响同一台主机上的其他连接。先保存调优前的报告，确认有可用的恢复方式，再在业务低峰期操作。下行的发送端是 B，只调整 A 无法改变 B 的系统默认拥塞算法。

### 安装系统命令

在 A 的项目目录中运行下面的命令。安装器会安装依赖，尝试加载 BBR 模块，复制主程序、定时任务脚本和测速模块。默认安装到 `/usr/local/sbin`，不会自动启用定时任务。

```bash
sudo bash ./install.sh
/usr/local/sbin/iperf3-tune --version
/usr/local/sbin/iperf3-tune selftest
```

安装器支持通过 apt、dnf、yum、pacman、apk 或 zypper 安装依赖。主脚本平时遇到本机缺失依赖会提示安装。以 root 运行并显式加 `--auto-install` 才允许它在本机自动补装。

### 选择档位并预演

**单独运行 `tune` 的默认档位是 `aggressive`。运行 `optimize` 的默认档位是 `peak`。** 下表的 peak 行描述单独执行 `tune --peak` 的行为。 建议先预演 `peak`，确认要改的内核参数。`--peak` 等同于 `--profile peak`。

```bash
/usr/local/sbin/iperf3-tune tune --peak --dry-run
```

| 档位 | TCP 收发缓冲上限的设置方式 | 还会做什么 |
| --- | --- | --- |
| `peak` | 按可用内存的 1/16 计算，目标限制在 4–128 MiB，保留更大的已有上限 | 尝试使用已可用的 BBR，否则保留当前算法。尝试设置默认队列规则 `fq`，不替换已有队列，不调网卡硬件 |
| `balanced` | 64 MiB | 调整 TCP、队列和端口范围。默认也会调网卡 |
| `aggressive` | 256 MiB | 进一步调整内核网络处理预算、发送限制等 |
| `extreme` | 1 GiB | 还会修改 ECN、Fast Open 并将 `all`、`default` 的 `rp_filter` 设为 0。先评估对业务和路由策略的影响 |

后三档默认会尝试开启网卡卸载、增大环形缓冲区、调整收发队列与中断分配，并停止 `irqbalance`。`--no-nic-tune` 跳过网卡步骤，`--no-stop-irqbalance` 保留服务。`--mtu` 和 `--enable-lro` 要显式指定，`peak` 拒绝这两项。更改 MTU 前要确认整条路径都支持。

### 选择一种执行方式

**方式一 · 只改 A，再用相同条件复测。** 适合对比调优前后。用前面保存的 `down.json` 作为调优前记录。

```bash
sudo /usr/local/sbin/iperf3-tune tune --peak
bash ./iperf3-tune.sh bench --peak --server "$SERVER" \
  --bandwidth "$DOWN" --json > after.json
jq -s '.[] | {timestamp, status, single: .single.bandwidth_mbps,
  multi: .multi.bandwidth_mbps, streams: .multi.streams}' down.json after.json
```

**方式二 · 检测 A 并实测选择系统配置。** B 已运行 iperf3 时可以直接使用。第一条只预演，第二条会修改 A。

```bash
/usr/local/sbin/iperf3-tune optimize --peak --server "$SERVER" --bandwidth "$DOWN" --dry-run
sudo /usr/local/sbin/iperf3-tune optimize --peak --server "$SERVER" --bandwidth "$DOWN"
```

执行 `tune` 或 `optimize` 时，先阅读影响清单再确认。没有交互终端时，只有在已确认修改范围后才加 `--yes`。`optimize --peak` 先试用 `--congestion` 指定的可用算法，再按 `--congestion-list` 和当前算法补充候选。无 SSH 的下行只调整接收端。

<details>
<summary>我也管理 B，如何通过 SSH 同时调两端？</summary>

先核实 B 的主机身份，确保 A 有 `ssh`、`scp`，B 有 Bash，登录账号是 root 或能使用 sudo。下面假设 `admin` 允许免密 sudo，私钥路径按实际情况替换。`--server` 指定测速地址，`--ssh-host` 指定管理地址，二者应对应同一台 B。

```bash
REMOTE=(--ssh-host "$SERVER" --ssh-user admin --ssh-port 22 --ssh-key "$HOME/.ssh/id_ed25519")
/usr/local/sbin/iperf3-tune optimize --peak --server "$SERVER" \
  --bandwidth "$DOWN" "${REMOTE[@]}" --dry-run
```

确认后再执行双端调优。

```bash
sudo /usr/local/sbin/iperf3-tune optimize --peak --server "$SERVER" \
  --bandwidth "$DOWN" "${REMOTE[@]}"
```

- 远端 sudo 需要密码时，加 `--sudo-ask-pass`。用 SSH 密码登录时，将 `--ssh-key` 及路径替换为 `--ssh-ask-pass`。涉及密码时在 A 上准备 `sshpass`。没有单独提供 sudo 密码时，脚本会尝试复用 SSH 密码。
- 可用 `--ssh-pass-file`、`--sudo-pass-file` 读取受保护的密码文件，建议权限为 `600` 或 `400`。避免把密码直接写入命令行。
- 3.2.0 的双端 peak 模式用 SCP 上传管理脚本和系统参数模块。B 校验文件摘要，保存在 `/var/lib/iperf3-tune`。远端会按需安装依赖，必要时临时启动 iperf3，退出时尝试回收本次启动的服务。
- 双端 peak 模式遇到 SSH 准备失败会停止。试用过程中连接中断时查看两端的 `adaptive.pending.json` 和首页的恢复说明。显式指定其他档位时，旧流程仍可能在远端失败后继续本机测速。

</details>

### 系统参数怎样比较

只适用于 `optimize --peak`。试用时会改动运行中的内核，最后再写入胜出组的配置文件。原配置和候选都用相同方向、时长和次数。每组分别复测单流并筛选适合这一组的多流数，随后做多流正式测量。使用 `--single` 会省去整段多流流程。对可管理的发送端，实测算法必须与内核读回值一致。

- 先用原配置获取正式基准。在发送端已有的算法中比较首选项、候选清单和原算法。一般会尝试 BBR、CUBIC。内存目标按当前可用内存及可见的容器限制估算，按 1/16 取值并限制在 4 到 128 MiB 内。第一类方案只提高不足的上限。
- 若仍未达标且还有轮次，使用当前领先组的算法，结合 RTT 和探测速度尝试另一组缓冲上限。首选约两倍带宽时延积，RTT 缺失时按 50 毫秒估算。新上限只针对发送方的 `tcp_wmem` 和接收方的 `tcp_rmem` 自动调节上界，可能低于原值，保留最小值和默认值。系统不替换现有接口队列，不修改 MTU、IRQ、网卡卸载或硬件队列。
- 参与排名的必须有正式样本。优先比较整体验收是否通过、有效分组数、完整分组数，然后比较综合分、合计速度。仍并列时保留先测的方案。临时覆盖算法、固定窗口、绑核和按连接限速等测试请用 `bench` 单独执行。
- 单组得分取接收 Mbps 中位数，乘稳定度比例和成功测次比例，再除以 `1 + 重传惩罚系数 × 最差重传率比例`。默认系数 10，1% 按 0.01 参与计算。重传或稳定度缺失的对应权重设为 0.5。单流与多流分数以几何平均合并。分数只用于同一轮排名，不是实测带宽。
- 领先的新方案若有足够预算，再按同样的流数和条件复核一次。两次取排名较低的一次重新与其他组对比。复核无法验证则剔除该方案。到达预算时使用已完成的组。没有有效结果时尝试恢复本轮前的状态。
- 每个样本前按已测最高速率与填写的容量中较大者，乘包含预热的时长预留。二者未知时按千兆估算。实际收发字节较多时向上修正。未计入所有协议开销、重传和其他业务，单次测速也可能超出估算。命令行参数 `--max-rounds` 设候选尝试上限（1–8），`--max-seconds` 设测速阶段秒数（1–86400），`--budget-mib` 设本次估算额度。若候选已用完也会提前结束。
- 报告的 `.optimization.rounds` 是各组详情，`.deployment.settings` 是已确认的内核参数。保留 `.best` 用于兼容旧工具，它只代表最终方案中的一个测速分组。显式指定其他档位时沿用固定调优，无法根据综合分自动落盘。

## 回退与卸载

**3.2.0 的 peak 择优会保留实测胜出方案，即使验收未通过。** 只运行过 `detect` 或 `bench` 的用户无需回退。已启用定时任务的用户先[停用定时任务](#定时任务)，避免下一次执行又改回去。

调整过 A 时，在 A 上执行以下命令。`rollback` 会直接尝试恢复，执行前可先用 `--dry-run` 查看提示。

```bash
sudo /usr/local/sbin/iperf3-tune rollback
sudo /usr/local/sbin/iperf3-tune status
```

如果当时同时调整了 B，请用下面这条**替换**上面的回退命令。沿用双端示例中设置的 `REMOTE` 数组，或重新填写相同的 SSH 选项。

```bash
sudo /usr/local/sbin/iperf3-tune rollback "${REMOTE[@]}"
```

- 内核配置写在 `/etc/sysctl.d/99-iperf3-tune.conf`。默认备份是 `/var/lib/iperf3-tune/sysctl.before.txt` 和按需创建的 `nic.before.json`。连续调优会保留已有原值，回退不会逐次撤销每次操作。
- 远端回退依赖 A 上的 `remote.json` 和 B 的管理脚本。记录缺失时在 B 上确认备份仍在，执行 `sudo bash /var/lib/iperf3-tune/adaptive-tune.sh rollback`，也可使用同版完整源码。
- 若 `peak` 在应用系统参数时写入或校验失败，脚本会尝试重新加载本次操作前的值。请检查两端的警告与实际配置。`status` 显示的是当前配置和最近一次测速，回退不会自动产生新测速结果。

**卸载**前先确认回退成功。在 A 的源码目录执行 `sudo bash ./uninstall.sh`。它会移除定时任务、尝试本机回退并删除已安装的程序。回退出错时保留程序。卸载不会替你回退 B，也会保留配置、状态、日志目录和已安装的依赖。

## 后台运行

3.2.0 的 `--detach` 和 `stop` 都要求 root。后台方式建议使用 Bash 4.4 或更新版本。以下示例使用安装后的命令，避免源码脚本缺少执行权限。后台只支持 `bench` 和 `optimize`。后者还需要 `--yes` 才能跳过交互确认。

```bash
sudo /usr/local/sbin/iperf3-tune bench --peak --server "$SERVER" \
  --bandwidth "$DOWN" --detach
sudo /usr/local/sbin/iperf3-tune watch
```

`Ctrl+C` 只退出观察界面。按需选择下面的命令，查看同一账号的任务。

| 命令 | 作用 |
| --- | --- |
| `sudo /usr/local/sbin/iperf3-tune tail` | 跟随最新的后台日志 |
| `sudo /usr/local/sbin/iperf3-tune status` | 查看任务状态和最近结果 |
| `sudo /usr/local/sbin/iperf3-tune stop` | 提前终止任务，不会撤销调优 |
| `sudo jq '.status, .single.verdict, .multi.verdict' /var/lib/iperf3-tune/state.json` | 任务完成后读取验收结论 |

**最近报告会被下一次测速覆盖。** 普通用户默认使用 `~/.local/state/iperf3-tune/`（遵循 `XDG_STATE_HOME`），日志在其 `log/` 子目录。root 的状态目录为 `/var/lib/iperf3-tune/`，日志目录为 `/var/log/iperf3-tune/`。`progress.json` 记录进度，`state.json` 保存最近报告。需要长期对比时，用前台 `--json` 分别保存，或在下次运行前复制报告。

## 定时任务

`iperf3-tuned` 依赖 systemd，定期执行的主任务是 **`optimize`，会修改网络配置**。只想比较两个时段的速度，使用前面的 [`--baseline` 方法](#比较平峰和晚高峰) 即可。

<details>
<summary>启用、检查和停用定时调优</summary>

下面假设已经按默认路径安装，B 上的 iperf3 会持续可用。3.2.0 安装器已经创建定时任务需要的文件链接。旧配置中的 peak 任务升级后会执行新择优流程，增加试用次数和流量。核对现有任务并安排合适的时间再启用。

`init` 会重写 `/etc/iperf3-tune/config.json`。如有旧配置，请先备份。定时任务使用密钥时要确保运行账号可读取密钥且能非交互登录。交互初始化输入的密码可能以明文保存在配置文件中。

```bash
sudo /usr/local/sbin/iperf3-tuned init --peak --yes \
  --server "$SERVER" --bandwidth "$DOWN" --repeats 3
sudo /usr/local/sbin/iperf3-tuned install
sudo /usr/local/sbin/iperf3-tuned status
```

- 主任务按本机时间每周日 22:00 触发，另有最多 10 分钟随机延迟。`run` 会立即执行一次完整调优。成功且有有效结果时，主任务将最近报告保存为 `baseline.json`。
- `canary` 在开机约 1 小时后触发，随后每 6 小时检查一次。没有基线时跳过。它用基线中的 `.best` 配置短测 10 秒，写入 `canary.json`，与手工 `--baseline` 分组比较的用途不同。
- 吞吐下降超过 20%，或重传率相对增幅超过 100% 且当前重传率超过 0.5% 时，`peak` 会提示复测，其他档位可能自动回退。详细记录见 `/var/log/iperf3-tune/daemon.log`。

停用时执行 `sudo /usr/local/sbin/iperf3-tuned uninstall`。这只移除定时任务，已经应用的系统参数仍需单独回退。

</details>

## 常见问题

| 现象 | 先做什么 |
| --- | --- |
| 超时或拒绝连接 | 在 B 用 `ss -ltn 'sport = :5201'` 检查监听。在 A 用 `iperf3 -c "$SERVER" -p 5201 -t 5 -R` 直测，再核对端口、防火墙和安全组 |
| `server is busy` 或第二轮连不上 | 等其他客户端结束。B 要保持监听，别用只接受一次测试的 `iperf3 -s -1` |
| 多流达标，单流很慢 | 查 `.single.runs` 的重传和秒级低速值，再看发送端的 CPU、算法、往返时延和窗口。下行要检查 B |
| 个别算法筛选失败 | 检查发送端能否使用该算法。单个候选失败时仍可能选出其他配置，以最终的 `verdict` 为准 |
| `--baseline` 报错 | 确认输入文件没有被重定向清空，核对两次条件、`.mode`、`samples` 和 `quality_ok` |
| JSON 为空或看不到刚才的结果 | 检查终端报错、是否只做了预演、后台任务是否已结束，以及是否混用了普通账号与 root |
| 找不到命令或测速模块 | 检查 `type -a iperf3-tune` 和 `--version`。源码运行要保留同目录的 Python 文件，系统安装可用完整路径 |
| 调优提示无权限或部分参数未生效 | 容器或 VPS 可能限制内核、网卡操作。查看读回校验和警告，必要时只使用 `bench` |

## 开发与验证

[主脚本](./iperf3-tune.sh) 处理参数、主机检测、调优、SSH 和回退。[测速模块](./iperf3_bench.py) 调用 iperf3 并计算报告。[定时任务脚本](./iperf3-tuned.sh) 管理 systemd 服务。[系统择优模块](./iperf3_optimize.py) 负责试用、核验、排名和保存。安装和移除分别见 [install.sh](./install.sh) 与 [uninstall.sh](./uninstall.sh)。

在源码根目录运行以下检查。前两项不需要联网或 root，系统写入测试使用模拟配置。最后一项需要原生 iperf3 和 jq，只在本机 `127.0.0.1` 验证两个方向的兼容性，不能据此判断公网线路是否达标。

```bash
bash ./iperf3-tune.sh selftest
python3 -B -m unittest discover -s tests -v
bash tests/real_iperf3.sh
```

[测试代码](./tests/) · [项目验证记录](./VALIDATION.md) · [iperf3 官方参数手册](https://software.es.net/iperf/invoking.html) · [回到第一次测速](#第一次测速)
