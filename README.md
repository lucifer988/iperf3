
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

## 3. 客户端安装或升级（A）

以下命令在客户端执行。无论以前有没有安装过，都可以使用这套流程。每次下载到新的目录，不覆盖旧源码。任何一步失败，后续安装都不会执行。

```bash
sudo apt-get update &&
sudo apt-get install -y git &&
NEW_DIR=$(mktemp -d "$HOME/iperf3-new.XXXXXXXX") &&
git clone --depth 1 https://github.com/lucifer988/iperf3.git "$NEW_DIR" &&
cd "$NEW_DIR" &&
test "$(bash ./iperf3-tune.sh --version)" = "3.1.0" &&
sudo bash ./install.sh &&
test "$(/usr/local/sbin/iperf3-tune --version)" = "3.1.0" &&
/usr/local/sbin/iperf3-tune selftest
```

最后应看到 3.1.0 的自检全部通过。如果失败，不要继续测速。检查终端报错和 `/usr/local/sbin/iperf3-tune --version`。

已有定时调优任务的用户，应先停用旧任务并备份配置和状态目录，再升级。安装器会安装依赖、尝试加载 BBR 模块，但不会自动开启定时任务或应用调优档位。

以下统一使用安装后的完整命令路径，避免误调用旧版本。示例中的 `192.0.2.10` 是占位地址，每条命令都要换成自己的测速服务器 IP。5201 是测速端口，1000 是示例套餐带宽（Mbps），按实际情况修改。无需设置 Shell 变量。

## 4. 开始测速

### 下载测速

```bash
/usr/local/sbin/iperf3-tune bench --server 192.0.2.10 --port 5201 --single --time 10 --repeats 1
```

### 上传测速

```bash
/usr/local/sbin/iperf3-tune bench --server 192.0.2.10 --port 5201 --direction forward --single --time 10 --repeats 1
```

看终端末尾的“正式结果”。800 Mbps 约等于 100 MB/s。测试还包含探测和预热，实际用时超过 10 秒。

## 5. 单流和多流一起测

下行验收（假设下行 1000 Mbps）：

```bash
/usr/local/sbin/iperf3-tune bench --peak --server 192.0.2.10 --port 5201 --bandwidth 1000 --json > down.json
```

上行验收（假设上行 100 Mbps）：

```bash
/usr/local/sbin/iperf3-tune bench --peak --server 192.0.2.10 --port 5201 --direction forward --bandwidth 100 --json > up.json
```

默认分别筛选单流和多流，多流候选为 2、4、8 流，每组正式测 3 次，每次 30 秒。筛选和重试另计。

`bench --peak` 不修改系统参数，也不会等待晚高峰。`--bandwidth` 是验收目标，不是限速参数。

流量有限时，可在 `--json` 前增加 `--max-parallel 4 --scan-time 3 --time 10 --repeats 3`。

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
/usr/local/sbin/iperf3-tune bench --peak --server 192.0.2.10 --port 5201 --bandwidth 1000 --json > normal.json
```

晚高峰时再执行：

```bash
/usr/local/sbin/iperf3-tune bench --peak --server 192.0.2.10 --port 5201 --bandwidth 1000 --baseline normal.json --json > evening.json
```

查看结果：

```bash
jq '.status, ((.single, .multi) | select(. != null) | {streams, bandwidth_mbps, retention_pct, verdict, reasons})' evening.json
```

`retention_pct` 是晚高峰相对于平峰的速度保留率，默认要求至少 85%。例如平峰 950 Mbps、晚高峰 760 Mbps，保留率就是 80%。

两次必须使用相同服务器、端口、方向、容量和正式测试参数。基准报告的每个必测组至少有 3 次成功测量、正速度且 `quality_ok: true`。不要把输出重定向到基准文件本身。

测上行时，两条命令都加 `--direction forward`，将 `1000` 换成 `100`，并使用另一组报告文件名。

## 8. 网络调优：单端还是双端？

只想测速就跳过本节。调优会修改系统网络参数，先保存调优前报告，保留应急控制台。

| 方式 | 修改哪台机器 | 需要 SSH 登录对端吗 |
| --- | --- | --- |
| 单端 | A | 不需要 |
| 双端 | A 和 B | 需要 |

下载时 B 是发送端，上传时 A 是发送端。如果两台机器都由你管理，可以选择双端调优。两种方式任选一种，不需要先做单端再做双端。

### A. 双端调优（SSH 密码登录）

在客户端 A 安装密码登录依赖：

```bash
sudo apt-get install -y sshpass
```

以下假设 B 的 SSH 用户为 root，SSH 端口为 22，测速端口为 5201。替换示例 IP 和实际带宽。先通过正常 SSH 登录核实对端主机身份，确保有权限管理 B。

先预演：

```bash
sudo /usr/local/sbin/iperf3-tune optimize --peak \
  --server 192.0.2.10 --port 5201 --bandwidth 1000 \
  --ssh-host 192.0.2.10 --ssh-user root --ssh-port 22 \
  --ssh-ask-pass --dry-run
```

预演不验证 SSH 是否可登录。确认修改范围后正式执行：

```bash
sudo /usr/local/sbin/iperf3-tune optimize --peak \
  --server 192.0.2.10 --port 5201 --bandwidth 1000 \
  --ssh-host 192.0.2.10 --ssh-user root --ssh-port 22 \
  --ssh-ask-pass
```

根据提示输入 B 的 SSH 密码（输入时不显示字符），阅读影响清单并确认。脚本会尝试上传远端调优脚本、补装依赖、调优 B，并在需要时临时启动 iperf3。远端同步失败时，本机仍可能继续测速，务必检查终端警告和 `/var/log/iperf3-tune/remote-tune.*.log`。

### B. 双端调优（SSH 密钥登录）

如果 B 禁止 root 密码登录，使用已有授权的 SSH 账号和密钥，不要为此放宽服务器登录策略。

```bash
sudo /usr/local/sbin/iperf3-tune optimize --peak \
  --server 192.0.2.10 --port 5201 --bandwidth 1000 \
  --ssh-host 192.0.2.10 --ssh-user root --ssh-port 22 \
  --ssh-key /root/.ssh/id_ed25519
```

先在命令末尾加 `--dry-run` 预演。密钥路径和用户名按实际情况替换。非 root 账号需要远端 sudo 权限；需要 sudo 密码时加 `--sudo-ask-pass`。

### C. 只调优本机

没有 B 的 SSH 权限时使用此方式。

```bash
sudo /usr/local/sbin/iperf3-tune tune --peak --dry-run
sudo /usr/local/sbin/iperf3-tune tune --peak
```

或者调优本机后立即测速：

```bash
sudo /usr/local/sbin/iperf3-tune optimize --peak --server 192.0.2.10 --port 5201 --bandwidth 1000
```

出现“未提供 --ssh-host, 跳过远端同步”属于正常提示，表示只调 A。如果本来想双端调优，请使用 A 或 B 方式。`--server` 不等于 `--ssh-host`，脚本不会主动询问远端地址。

### 调优档位

| 档位 | 说明 |
| --- | --- |
| peak | 建议先用；按内存设置缓冲区，尝试 BBR 和 fq，不调整网卡硬件 |
| balanced | 64 MiB 缓冲上限，默认尝试网卡调优 |
| aggressive | 256 MiB 缓冲上限，进一步调整网络参数 |
| extreme | 1 GiB 缓冲上限，还修改 ECN、Fast Open、rp_filter 等，不建议新手直接使用 |

省略档位默认使用 aggressive。后三档默认还会尝试停止 irqbalance，可用 `--no-nic-tune` 和 `--no-stop-irqbalance` 跳过相应操作。

调优完成后按第 5 节相同条件复测，另存报告。测速不达标不会自动撤销已应用的配置。

## 9. 后台测速

先完成第 3 节的安装。后台模式需要 root，适合长时间测试或退出 SSH 后继续运行。

```bash
sudo /usr/local/sbin/iperf3-tune bench --peak --server 192.0.2.10 --port 5201 --bandwidth 1000 --detach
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
sudo /usr/local/sbin/iperf3-tuned init --peak --yes --server 192.0.2.10 --port 5201 --bandwidth 1000 --repeats 3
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

如果之前使用 SSH 密码方式双端调优，可以在 A 执行以下命令（替换实际 SSH 信息）：

```bash
sudo /usr/local/sbin/iperf3-tune rollback --ssh-host 192.0.2.10 --ssh-user root --ssh-port 22 --ssh-ask-pass
```

密钥登录则将 `--ssh-ask-pass` 换成 `--ssh-key /root/.ssh/id_ed25519`。远端回退依赖原有记录和临时脚本，失败时需要在 B 使用同版源码执行 `sudo bash ./iperf3-tune.sh rollback`。确认两端均已恢复。

确认回退成功后，在源码目录卸载：

```bash
sudo bash ./uninstall.sh
```

卸载器会尝试本机回退并移除程序及定时任务，但保留依赖、配置、状态和日志目录，不会替你恢复 B。若第 10 节的兼容链接是你创建的，再手动移除该链接。

## 12. 常见问题

**提示未知选项 `--peak`？** 执行 `/usr/local/sbin/iperf3-tune --version`。如果是 2.9.5 等旧版，按第 3 节重新安装。下载新版源码不等于升级系统命令。

**Debian 12 的 iperf3 是 3.12？** 这是测速工具自身的版本，与管理器 3.1.0 是两个不同版本。多流性能测试建议两端使用 iperf3 3.16 或更新版本。

**提示 Git 目录已存在？** 使用第 3 节的新目录安装命令，不要进入旧目录继续安装。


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
iperf3 -c 192.0.2.10 -p 5201 -t 5 -R
```

如果原生 iperf3 都不通，先解决网络连接问题。

## 13. 更多用法

- [完整参数、窗口与算法扫描、SSH 双端调优](ADVANCED.md)
- [项目验证记录](VALIDATION.md)
- [iperf3 官方文档](https://software.es.net/iperf/invoking.html)

查看命令帮助：`bash ./iperf3-tune.sh --help`。

本项目的验证记录包含离线测试和受控 TCP 回环测试；真实公网晚高峰、SSH 双端部署和原生 iperf3 双向兼容性尚未完成验证。测速与调优结果以自己的实际线路为准，不保证提速。
