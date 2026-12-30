# iperf3-tune 3.1.0

在两台 Linux 主机之间测 TCP 吞吐、重传和稳定性。可以只测速，也可以先调整主机网络参数再测速。**第一次用，先跑 `bench`，不需要 SSH，也不改系统网络配置。**

| 你想做什么 | 用哪个命令 | 会改网络配置吗？ |
|---|---|---|
| 看 CPU、网卡和系统参数 | `detect` | 否 |
| 快速测一次单连接速度 | `bench --single` | 否 |
| 分别判断单流、多流是否达标，或比较平峰与晚高峰 | `bench --peak` | 否 |
| 只调整本机，不测速 | `tune --peak` | 是 |
| 检测 → 调整本机 → 可选调整对端 → 测速 | `optimize --peak` | 是 |
| 恢复调优前的配置 | `rollback` | 是 |

## 1. 跑通第一次测速

以下以 Debian / Ubuntu 为例。**A 是你敲测速命令的客户端，B 是配合测速的服务端**。上行、下行都以 A 为准。只在有权使用的机器之间测试。

### B：启动 iperf3 服务

```bash
sudo apt-get update
sudo apt-get install -y iperf3
iperf3 -s -p 5201
```

看到 `Server listening on 5201` 后，保持这个终端开着，切到 A。防火墙和云安全组只允许 A 的来源地址访问 B 的 TCP 5201。若已有服务监听该端口，直接复用，不要再启动一个。测试全部结束后，按 Ctrl+C 停止手动启动的服务。

### A：下载项目，安装测速依赖

```bash
sudo apt-get update
sudo apt-get install -y git python3 jq iperf3 iproute2 iputils-ping util-linux
git clone https://github.com/lucifer988/iperf3.git
cd iperf3
bash ./iperf3-tune.sh --version
bash ./iperf3-tune.sh selftest
```

需要 Bash 4+ 和 Python 3.8+。两端建议使用 iperf3 3.16 或更新版本，多流测试才能更好地利用多个 CPU 核。已下载 [GitHub ZIP](https://github.com/lucifer988/iperf3/archive/refs/heads/main.zip) 的用户可跳过 `git clone` 和 `cd iperf3`，在解压后的 `iperf3-main` 目录操作。**不要只下载 `.sh`**，同目录还需要 `iperf3_bench.py`。

### A：先测下行，再测上行

把 `192.0.2.10` 换成 **B 的实际 IP 或域名**。以下示例都在 A 的同一个 Bash 终端、项目根目录运行。重新登录后需要重新进入目录并设置变量。

```bash
SERVER=192.0.2.10
# 下行：B 发送，A 接收（默认方向）
bash ./iperf3-tune.sh bench --server "$SERVER" --single --time 10 --repeats 1
# 上行：A 发送，B 接收
bash ./iperf3-tune.sh bench --server "$SERVER" --direction forward --single --time 10 --repeats 1
```

这两条命令各测一条 TCP 连接。看终端的「正式结果」，速度单位是 Mbps。`--time 10` 是正式采样时间，另外还有连通性探测和预热。若 B 使用其他端口，在每条命令中加 `--port 端口号`。普通测速成功只代表拿到了数据，不代表线路达标。

> **流量提醒：** 测试会抢占业务带宽。1 Gbps 跑满一分钟约传输 7.5 GB。完整扫描会反复测速，按流量计费时请先核对余量。`--bandwidth` 是验收参照值，不是限速器。

## 2. 判断线路是否达标

`--peak` 是一套验收规则，**不会自动等到晚高峰**。只想看当前表现，运行下面这一组即可。假设 A 的实际套餐为下行 1000 Mbps、上行 100 Mbps，按套餐填写，不要填 VPS 网卡标称速率。

```bash
DOWN=1000
UP=100
# 预演：只核对参数，不连接 B，也不能证明端口可用
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" --dry-run
# 实测下行并保存报告
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" --json > down.json
rc=$?
echo "下行验收退出码：$rc"
jq '{status, error, single: .single.verdict, multi: .multi.verdict,
     single_reasons: .single.reasons, multi_reasons: .multi.reasons}' down.json
```

测上行时改方向和容量，另存一份报告：

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --direction forward \
  --bandwidth "$UP" --json > up.json
```

只关心单连接就加 `--single`。想缩短初测时间可加 `--max-parallel 4 --scan-time 3 --time 10 --repeats 3`。正式对比建议使用默认值。运行中看到多次「筛选」是正常的，等到「本时段」验收结果再看结论。

### 比较平峰和晚高峰（可选）

在平峰时保存下行基准。如果上面的 `down.json` 就是平峰时测的合格报告，可用 `cp down.json normal.json`，不必重复跑。

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" --json > normal.json
```

到晚高峰后，在相同网络环境下执行：

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" \
  --baseline normal.json --json > evening.json
jq '.status, (.single, .multi | select(. != null) |
    {streams, bandwidth_mbps, retention_pct, verdict, reasons})' evening.json
```

`retention_pct` 表示晚高峰速度占平峰速度的百分比。上行对比要在**两次**命令中都加 `--direction forward`，改用 `"$UP"` 和独立的文件名。不要把 `--baseline` 和 `>` 指向同一文件，Shell 会先清空它。

## 3. 怎么看报告

先看 `status`，再看 `.single`（单流）和 `.multi`（多流）的 `reasons`。例如下行填 1000 Mbps，默认单流至少要到 800 Mbps、多流合计至少到 900 Mbps，还要满足质量要求。**多流跑满也不能抵消单流不达标。**

| 指标 | 默认门槛 | 参数 |
| --- | --- | --- |
| 单流接收吞吐中位数 | 实际容量的 80% | `--single-target 80` |
| 多流接收总吞吐中位数 | 实际容量的 90% | `--target-utilization 90` |
| 每组最差一次估算重传率 | ≤ 0.1% | `--retrans-threshold 0.1` |
| 每组稳定度 | ≥ 85% | `--min-stability 85` |
| 与平峰同类结果相比的吞吐保留率 | ≥ 85%，有基准时检查 | `--min-retention 85` |
| 正式测次 | 每组默认 30 秒 × 3，另有 2 秒预热 | `--time 30 --repeats 3` |

- 重传率按 `100 × 发送端重传次数 / ceil(发送字节数 / MSS)` 估算，采用发送端汇总值，汇总字段缺失时只接受完整的分流数据。默认 MSS 为 1448 字节，可用 `--mss` 指定数据路径的实际值。该值不等于链路丢包率。隧道、不同 MTU 或回环可能有较大估算偏差。
- 稳定度取每轮平均接收吞吐和每轮秒级吞吐第 10 百分位中最低的值，除以各轮平均接收吞吐的中位数，再乘 100。忽略预热、短尾和异常长度的间隔。下行的秒级数据来自接收端，上行的秒级数据来自发送端，最终速度始终取接收端。
- 平峰比较按单流对单流、多流对多流，允许不同的优选并发数。核对对端、端口、方向、容量、并发上限、MSS、正式时长和次数。基准各组需要至少 3 次成功、通过稳定度及重传检查。建议两次保持其他扫描设置相同。
- 默认同时验证两组。`--single` 或 `--max-parallel 1` 只验证单流。缺少真实容量、重传或有效间隔时不能通过验收。测量工具判断的是本轮采样，结果不能外推到整晚。

| 退出码 | peak 报告 status | 含义 |
| --- | --- | --- |
| 0 | passed | 所要求的组均通过 |
| 1 | failed | 测试失败，例如所需组无成功样本。配置错误也会在启动前报错 |
| 2 | unmet | 有明确未达标项，查看各组 reasons |
| 3 | inconclusive | 缺少足够的有效数据，不能判为通过 |

普通 `bench` 保留原先的成功语义，`ok` 只表示获取到测速结果。

## 4. 怎么选出测速参数

1. 用无额外参数的单流短测确认连通性。peak 分别筛选 1、2、4、8 流，即使单流已达标也继续多流。`--max-parallel` 接受 1 到 32 之间的整数，非 2 的幂也会测到上限。
2. 对每档流数先测系统默认算法，再用 iperf3 `-C` 尝试 BBR、CUBIC 或 `--congestion-list` 指定的候选。显式请求的算法必须与发送端报告一致，否则丢弃该候选。该步骤不切换系统全局算法。窗口比较包含内核自动调节，已知 RTT 时再按每流带宽时延积估算。固定窗口会受本地内核、可用内存、真实流数及 `--window-max` 约束。对端不接受的配置会记录失败。
3. 单流可用 `--scan-cpu` 增加绑核对照。默认 peak 不绑核，多流不会被统一钉在同一核心。`--scan` 还会加测多个窗口，增加时间和流量。`--scan-time` 默认 10 秒，`--scan-repeats` 默认 1。
4. 若不限速时重传或波动过大且没有合格方案，尝试按实测速度与容量较小值的 97%、92%、85% 控制总速率，按流数均分给 `-b`，质量恢复就停止降速。`--no-pacing` 关闭此项。限速后仍需通过原速度目标。仅正式测量出现拥塞时，最多追加一次对照复测，避免无限压测。
5. 优先采用质量和速度均过线的结果，同档按吞吐、重传和稳定度评分。多流组选择一个优选并发数做完整复测。报告保留筛选记录和复测记录。只通过选中的多流档位不能证明每个并发数都达标。

查看下行报告中的正式参数和实测值。要看晚高峰报告，把文件名换成 `evening.json`。

```bash
jq '.single,.multi | select(.!=null) |
  {streams, bandwidth_mbps, worst_retrans_pct, stability_pct, retention_pct,
   effective_congestion, settings, verdict, reasons, argv}' down.json
```

`.single` 和 `.multi` 是两组结论，`.best` 仅供兼容。`.trials` 为筛选结果，`.all` 为所有正式测试，`.single.runs` 和 `.multi.runs` 保留各轮统计。各组的 `argv` 可用于复现单次命令。限速、窗口、零拷贝和绑核只影响本次 iperf3 连接，不会改变其他业务的发送策略。若两组选出不同算法，应验证业务实际使用的默认算法。可用 `--congestion-list` 只列出当前默认算法，并加 `--no-pacing --no-zerocopy` 作对照。

## 5. 安装到系统并调优（可选）

只测速可跳过安装。下面在 A 的项目根目录运行。安装器会安装依赖、尝试加载 BBR 模块，并将命令装到 `/usr/local/sbin`，不会自动启动定时任务。

```bash
sudo bash ./install.sh
sudo /usr/local/sbin/iperf3-tune detect
sudo /usr/local/sbin/iperf3-tune tune --peak --dry-run
```

先保存调优前的报告，再从以下两种方式中**任选一种**。改系统需要 root，交互确认前请检查影响范围。省略 `--peak` 时默认是 `aggressive`，可能调整网卡、中断和 irqbalance，不是同一套配置。

**方式一：只调整本机，再按第 2 节用相同参数复测。**

```bash
sudo /usr/local/sbin/iperf3-tune tune --peak
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" --json > after.json
```

`peak` 主要提高 TCP 自动调节缓冲上限，优先使用已可用的 BBR，否则保留现有算法；尝试设置默认 `fq`，不替换现有队列，不调网卡卸载、IRQ 或 MTU。系统参数写入 `/etc/sysctl.d/99-iperf3-tune.conf`。新默认算法主要影响新连接。

**方式二：一次完成检测、调优和测速。** 第一条预演，第二条才实际执行。

```bash
sudo /usr/local/sbin/iperf3-tune optimize --peak --server "$SERVER" --bandwidth "$DOWN" --dry-run
sudo /usr/local/sbin/iperf3-tune optimize --peak --server "$SERVER" --bandwidth "$DOWN"
```

默认只调整 A。下行时 B 才是发送端，改 A 不会改变 B 的拥塞控制。若你也管理 B，且已配置密钥登录，可在上述两条 `optimize` 命令末尾都加 `--ssh-host "$SERVER" --ssh-user root --ssh-key "$HOME/.ssh/id_ed25519"`，按实际情况替换用户名和密钥路径。实际执行时可能安装远端依赖、修改 B 的网络参数并临时启动 iperf3。远端调整失败时仍可能继续测速，请检查日志。

### 回退和卸载

**测速未达标不会自动撤销调优。** 如需恢复，先执行回退；若调整过 B，给 `rollback` 也加上相同的 SSH 参数。只用过 `bench` 不需要回退。

```bash
sudo /usr/local/sbin/iperf3-tune rollback
```

不再使用时，在源码目录运行 `sudo bash ./uninstall.sh`。它会移除定时任务、尝试本机回退并删除已安装的程序，保留配置、状态和日志。卸载脚本会忽略回退错误，不能用“卸载完成”代替回退检查。

## 6. 后台运行和定时任务

长时间测速可放到后台。用启动任务的同一账号查看进度，普通用户与 root 的记录不互通。

```bash
chmod +x ./iperf3-tune.sh  # 后台进程会直接执行脚本
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" --detach
bash ./iperf3-tune.sh watch
```

- `bash ./iperf3-tune.sh tail`：跟随日志。`bash ./iperf3-tune.sh status`：查看状态和最近结果。需要提前结束时执行 `bash ./iperf3-tune.sh stop`。
- 最近报告为 `state.json`，下一次测速会覆盖。普通用户默认保存在 `~/.local/state/iperf3-tune/`（遵循 `XDG_STATE_HOME`）；root 默认在 `/var/lib/iperf3-tune/`，日志在 `/var/log/iperf3-tune/`。长期对比请用前面的 `--json > 文件名` 单独保存。

### systemd 定时调优（非必需）

`iperf3-tuned` 定时运行的是 **`optimize`，不是只读测速**。要求 B 在任务运行时可用。主任务在本机时间每周日 22:00 触发，另有最多 10 分钟随机延迟；短测在开机约 1 小时后触发，此后每 6 小时一次。有有效基线才会短测，`peak` 不会因一次短测异常自动回退。

3.1.0 的安装器生成 `iperf3-tuned`，但服务文件调用 `iperf3-tuned.sh`。使用默认安装路径时，先补齐这个链接，再初始化和启用。已有同名文件时先检查，不要覆盖。`init` 会重写 `/etc/iperf3-tune/config.json`。

```bash
cd /usr/local/sbin
sudo ln -s iperf3-tuned iperf3-tuned.sh
sudo ./iperf3-tuned init --peak --yes --server "$SERVER" --bandwidth "$DOWN" --repeats 3
sudo ./iperf3-tuned install
sudo ./iperf3-tuned status
cd -
```

停止并移除定时任务：`sudo /usr/local/sbin/iperf3-tuned uninstall`。如果手动创建了上面的链接，卸载主程序时再执行 `sudo unlink /usr/local/sbin/iperf3-tuned.sh`。停用定时任务不会回退已经应用的参数。

## 7. 常见问题

| 现象 | 怎么处理 |
|---|---|
| 连接超时、拒绝连接 | 在 A 执行 `iperf3 -c "$SERVER" -p 5201 -t 5 -R`。若也失败，检查 B 是否监听、端口是否一致及防火墙规则。 |
| `server is busy` | 等 B 上的其他测试结束；不要让多台客户端同时抢同一个服务。 |
| `--baseline` 校验失败 | 检查输入文件是否为空、是否为 `peak` 报告，按第 3 节核对测试条件和样本质量。 |
| JSON 为空 | 看终端报错。预演不输出正式报告，参数校验失败时也可能尚未生成 JSON。 |
| 多流快，单流慢 | 先看 `.single.reasons` 和 `.single.runs`，再检查发送端 CPU、重传、往返时延和窗口。不要只看 `.best`。 |
| 找不到命令或模块 | 使用 `/usr/local/sbin/iperf3-tune` 完整路径，或在完整源码目录运行 `bash ./iperf3-tune.sh --help`。 |

更多参数见 `bash ./iperf3-tune.sh --help`。开发者验证说明见 [VALIDATION.md](VALIDATION.md)，底层选项见 [iperf3 官方手册](https://software.es.net/iperf/invoking.html)。
