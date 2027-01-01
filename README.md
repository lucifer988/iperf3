[Uploading README.md…]()
# iperf3-tune

Linux 网络测速与 TCP 调优工具。可以测 VPS 的上传、下载、单连接速度和多连接总速度，也可以对比平峰与晚高峰的线路表现。

当前版本：**3.1.0**

只想测速，不需要修改系统参数，也不需要配置 SSH。想尝试提速，再使用调优功能。

## 1. 准备两台机器

下面以 Debian / Ubuntu 为例。

- A：客户端，也就是你想测试网速的机器。
- B：服务端，作为测速对端，只需要安装 iperf3。

所有测速命令都在 A 上执行。下载是 B → A，上传是 A → B。

只测试自己管理或获得授权的服务器。测速会占用带宽，千兆跑满一分钟约消耗 7.5 GB 流量。

## 2. 服务端安装（B）

登录 B，执行：

```bash
sudo apt-get update
sudo apt-get install -y iperf3
iperf3 -s -p 5201
```

看到 `Server listening on 5201` 就可以了。保持终端打开，不要退出。

如果是云服务器，在安全组和系统防火墙中允许 A 的 IP 访问 B 的 TCP 5201 端口。不要对所有公网来源开放测速服务。

如果已经有 iperf3 在 5201 监听，直接使用即可，不必重复启动。

## 3. 客户端安装（A）

登录 A，执行：

```bash
sudo apt-get update
sudo apt-get install -y git python3 jq iperf3 iproute2 iputils-ping util-linux
git clone --depth 1 https://github.com/lucifer988/iperf3.git
cd iperf3
bash ./iperf3-tune.sh --version
bash ./iperf3-tune.sh selftest
```

也可以[下载 ZIP](https://github.com/lucifer988/iperf3/archive/refs/heads/main.zip)，解压后进入 `iperf3-main`，不用再执行 Git 下载命令。

客户端需要 Bash 4+、Python 3.8+。多流测速推荐两端使用 iperf3 3.16 或更新版本。

**只测速到这里就装好了。** 不需要执行 `install.sh`，但不要单独拿走主脚本，旁边的 `iperf3_bench.py` 也必须保留。

## 4. 开始测速

在 A 的项目目录中，先设置 B 的 IP 和端口：

```bash
read -rp '请输入测速服务端 IP 或域名: ' SERVER
PORT=5201
```

如果 B 使用其他端口，就修改 `PORT`。后面的命令可以直接复制。重新登录终端后，需要重新设置这些变量并进入项目目录。

### 测下载（单连接）

```bash
bash ./iperf3-tune.sh bench --server "$SERVER" --port "$PORT" --single --time 10 --repeats 1
```

### 测上传（单连接）

```bash
bash ./iperf3-tune.sh bench --server "$SERVER" --port "$PORT" --direction forward --single --time 10 --repeats 1
```

看终端末尾的“正式结果”。例如 800 Mbps，约等于 100 MB/s。

虽然设置了 10 秒，程序还要进行连通性探测和预热，所以实际运行时间会更长。

## 5. 单流和多流一起测

如果你想知道线路能不能跑满套餐带宽，使用 `bench --peak`。

先输入 A 的实际套餐带宽（单位 Mbps，不是网卡标称速率）：

```bash
read -rp '请输入下行带宽 Mbps: ' DOWN
read -rp '请输入上行带宽 Mbps: ' UP
```

下行验收：

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --port "$PORT" --bandwidth "$DOWN" --json > down.json
```

上行验收：

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --port "$PORT" --direction forward --bandwidth "$UP" --json > up.json
```

程序会分别测单流和多流，自动比较候选算法、窗口和并发数，再正式复测。默认多流候选为 2、4、8 流，每组正式测 3 次，每次 30 秒。筛选和重试还会增加时间。

`--peak` 是验收模式，不是定时任务，也不会修改系统网络配置。`--bandwidth` 是验收目标，不是限速参数。

流量有限时，可在上述命令末尾的 `--json` 前加 `--max-parallel 4 --scan-time 3 --time 10 --repeats 3`，缩短测试。

## 6. 怎么看测速结果

查看下行报告：

```bash
jq '{status, error, single: (.single | {bandwidth_mbps, worst_retrans_pct, stability_pct, verdict, reasons}), multi: (.multi | {streams, bandwidth_mbps, worst_retrans_pct, stability_pct, verdict, reasons})}' down.json
```

上行把文件名换成 `up.json`。

| status | 含义 |
| --- | --- |
| passed | 达标 |
| unmet | 有指标未达标 |
| failed | 探测失败或缺少必测组的成功结果 |
| inconclusive | 数据不足，无法确认达标 |

默认验收标准：

| 指标 | 要求 | 千兆线路举例 |
| --- | --- | --- |
| 单流速度 | ≥ 套餐带宽的 80% | ≥ 800 Mbps |
| 多流总速度 | ≥ 套餐带宽的 90% | ≥ 900 Mbps |
| 最差一轮估算重传率 | ≤ 0.1% | ≤ 0.1% |
| 稳定度 | ≥ 85% | ≥ 85% |

例如单流 760 Mbps、多流 945 Mbps，即使多流很快，整体仍未达标。不要只看最快的一组。

重传率是根据 TCP 发送端统计估算的，不等于网络丢包率。普通 `bench` 的 `ok` 仅表示测量成功，并不代表线路达标。

## 7. 对比平峰和晚高峰

平峰时在 A 上执行：

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --port "$PORT" --bandwidth "$DOWN" --json > normal.json
```

晚高峰时再执行：

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --port "$PORT" --bandwidth "$DOWN" --baseline normal.json --json > evening.json
```

查看结果：

```bash
jq '.status, ((.single, .multi) | select(. != null) | {streams, bandwidth_mbps, retention_pct, verdict, reasons})' evening.json
```

`retention_pct` 是晚高峰相对于平峰的速度保留率，默认要求至少 85%。例如平峰 950 Mbps、晚高峰 760 Mbps，保留率就是 80%。

两次必须使用相同服务器、端口、方向、容量和正式测试参数。基准报告的每个必测组至少有 3 次成功测量、正速度且 `quality_ok: true`。不要把输出重定向到基准文件本身。

测上行时，两条命令都加 `--direction forward`，将 `"$DOWN"` 换成 `"$UP"`，并使用另一组报告文件名。

## 8. 网络调优（可选）

只想测速的用户跳过本节。调优会修改系统网络参数，可能影响其他业务。建议先保存调优前的测速报告，并保留云厂商控制台等应急登录方式。

### 安装管理命令

在 A 的项目目录执行：

```bash
sudo bash ./install.sh
/usr/local/sbin/iperf3-tune --version
/usr/local/sbin/iperf3-tune selftest
```

安装器会安装依赖、尝试加载 BBR 模块并安装程序，不会自动启用定时任务。

支持 apt、dnf、yum、pacman、apk、zypper 系列发行版。

### 检查本机瓶颈

```bash
/usr/local/sbin/iperf3-tune detect
```

### 先预演，再调优

```bash
/usr/local/sbin/iperf3-tune tune --peak --dry-run
```

确认修改内容后执行：

```bash
sudo /usr/local/sbin/iperf3-tune tune --peak
```

按屏幕提示确认。完成后用第 5 节相同条件重新测速，另存报告，不要覆盖调优前的数据。

也可以把检测、调优和测速合在一起：

```bash
sudo /usr/local/sbin/iperf3-tune optimize --peak --server "$SERVER" --port "$PORT" --bandwidth "$DOWN"
```

| 档位 | 适用情况 |
| --- | --- |
| peak | 建议先用；按内存设置缓冲区，尝试 BBR 和 fq，不调整网卡硬件 |
| balanced | 64 MiB 缓冲上限，包含网卡调优 |
| aggressive | 256 MiB 缓冲上限，进一步调整网络参数 |
| extreme | 1 GiB 缓冲上限，还会修改 ECN、Fast Open、rp_filter 等，不建议新手直接使用 |

使用 `--profile balanced` 等参数切换档位。省略档位会使用 `aggressive`，所以新手请明确加 `--peak`。

后三档默认还会尝试调整网卡并停止 irqbalance。可用 `--no-nic-tune` 和 `--no-stop-irqbalance` 跳过相应操作。

下行的发送端是 B，只调 A 不会改变 B 的系统默认拥塞算法。需要双端 SSH 调优时，参见[进阶手册](ADVANCED.md#系统调优)。测速不达标不会自动撤销已应用的配置。

## 9. 后台测速

先完成第 8 节的管理命令安装。后台模式需要 root，适合长时间测试或退出 SSH 后继续运行。

```bash
sudo /usr/local/sbin/iperf3-tune bench --peak --server "$SERVER" --port "$PORT" --bandwidth "$DOWN" --detach
sudo /usr/local/sbin/iperf3-tune watch
```

按 Ctrl+C 只退出观察界面，不停止后台任务。

| 命令（安装后） | 用途 |
| --- | --- |
| `sudo /usr/local/sbin/iperf3-tune watch` | 查看进度 |
| `sudo /usr/local/sbin/iperf3-tune tail` | 跟随日志 |
| `sudo /usr/local/sbin/iperf3-tune status` | 查看状态 |
| `sudo /usr/local/sbin/iperf3-tune stop` | 停止后台任务 |

完成后保存报告：

```bash
sudo cat /var/lib/iperf3-tune/state.json > background.json
```

下一次测速会覆盖最近报告。后台启动成功不等于测速通过。后台 `optimize` 还需要 `--yes`，并且会修改系统。

## 10. 定时调优（可选）

定时任务需要 systemd，执行的是 `optimize`，不是单纯测速。只想比较平峰和晚高峰，请使用第 7 节。

当前 3.1.0 安装器与 systemd 服务使用的 daemon 文件名不一致，需要先检查并补一个兼容链接：

```bash
if [ ! -e /usr/local/sbin/iperf3-tuned.sh ] && [ ! -L /usr/local/sbin/iperf3-tuned.sh ]; then
  sudo ln -s /usr/local/sbin/iperf3-tuned /usr/local/sbin/iperf3-tuned.sh
fi
```

若已有同名文件，先确认它指向正确程序，不要覆盖。

确认 B 会持续运行 iperf3，并备份已有 `/etc/iperf3-tune/config.json` 后执行：

```bash
sudo /usr/local/sbin/iperf3-tuned init --peak --yes --server "$SERVER" --port "$PORT" --bandwidth "$DOWN" --repeats 3
sudo /usr/local/sbin/iperf3-tuned install
sudo /usr/local/sbin/iperf3-tuned status
```

默认每周日 22:00（本机时间）执行主任务，最多随机延迟 10 分钟。另有每 6 小时的短测检查。详情和风险见[进阶手册](ADVANCED.md#定时任务)。

停用：

```bash
sudo /usr/local/sbin/iperf3-tuned uninstall
```

停用定时任务不会恢复已经修改的系统参数。

## 11. 恢复和卸载

如果启用了定时任务，先停用。然后在调整过的机器上执行：

```bash
sudo /usr/local/sbin/iperf3-tune rollback
sudo /usr/local/sbin/iperf3-tune status
```

如果没有安装系统命令，在原源码目录执行 `sudo bash ./iperf3-tune.sh rollback`。

如果同时调整了 B，也要确认 B 已恢复。仅恢复 A 不代表两端都恢复了。双端回退方法见[进阶手册](ADVANCED.md#回退与卸载)。

确认回退成功后，在源码目录卸载：

```bash
sudo bash ./uninstall.sh
```

卸载器会尝试本机回退并移除程序及定时任务，但保留依赖、配置、状态和日志目录，不会替你恢复 B。若第 10 节的兼容链接是你创建的，再手动移除该链接。

## 12. 常见问题

| 问题 | 解决办法 |
| --- | --- |
| 连接超时 | 检查 B 是否监听 5201，安全组是否允许 A |
| server is busy | 等其他测速任务结束，B 不要使用 `-s -1` |
| 单流慢、多流快 | 检查发送端 CPU、重传、算法、RTT 和窗口 |
| BBR 不可用 | 检查内核支持，不必强行开启 |
| JSON 文件为空 | 检查终端报错，确认不是预演或未完成的后台任务 |
| 基准报告不匹配 | 核对两次参数和基准质量，不要覆盖基准文件 |
| 找不到 iperf3-tune | 源码运行用 `bash ./iperf3-tune.sh`；安装后用完整路径 |
| 调优失败 | VPS 或容器可能限制 sysctl、网卡操作，查看警告并检查实际参数 |

连接不通时，在 B 执行：

```bash
ss -ltn 'sport = :5201'
```

在 A 执行：

```bash
iperf3 -c "$SERVER" -p "$PORT" -t 5 -R
```

如果原生 iperf3 都不通，先解决网络连接问题。

## 13. 更多用法

- [完整参数、窗口与算法扫描、SSH 双端调优](ADVANCED.md)
- [项目验证记录](VALIDATION.md)
- [iperf3 官方文档](https://software.es.net/iperf/invoking.html)

查看命令帮助：`bash ./iperf3-tune.sh --help`。

本项目的验证记录包含离线测试和受控 TCP 回环测试；真实公网晚高峰、SSH 双端部署和原生 iperf3 双向兼容性尚未完成验证。测速与调优结果以自己的实际线路为准，不保证提速。
