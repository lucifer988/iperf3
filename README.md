# iperf3-tune 3.1.0 · 低重传与晚高峰测试

本包基于上传的 3.0.0 修改，适用于 Linux。新档位 `--peak` 分别测单条 TCP 连接和多条并行连接。单流不达标时，多流再快也不能抵消。原来的普通档位仍可使用。

**先运行 `bench --peak`。** 它只修改测速连接参数，保存本地报告。`tune` 和 `optimize` 才会写入系统设置。程序无法增加运营商分给你的晚高峰容量，也不能保证游戏、视频、UDP 或其他业务获得相同结果。真实线路只有在目标时段实测后才能判断。

## 1. 准备两端

使用你有权测试的两台机器。建议两端 iperf3 3.16 或更新版，以便并行流利用不同 CPU 核。旧版可测多连接，不能据此断言多线程性能。测试对端自身带宽、CPU 和方向也会影响结果。

在对端安装 iperf3 并启动服务，只允许测试客户端访问该端口。测试后按 Ctrl+C 停止。以下命令使用默认 TCP 5201。

```bash
iperf3 -s -p 5201
```

在本机解压本次下载的压缩包并进入 `iperf3-tune-3.1.0` 目录。不要从原仓库重新拉取来覆盖本包。直接测速需要 Bash、Python 3.8+、jq、iperf3 及常用 Linux 工具。ping 不可用时可继续使用自动窗口。以 Debian / Ubuntu 为例，缺少依赖时可安装。

```bash
sudo apt-get update
sudo apt-get install -y python3 jq iperf3 iproute2 iputils-ping
bash ./iperf3-tune.sh --version
bash ./iperf3-tune.sh selftest
```

脚本和 `iperf3_bench.py` 要在同一目录。也可运行 `sudo bash install.sh` 安装全部依赖和命令。安装器会尝试加载 BBR 模块，不启动定时任务。安装后可用 `iperf3-tune` 代替 `bash ./iperf3-tune.sh`。

## 2. 先测实际线路

**费用与业务影响**　测试会竞争带宽。1 Gbit/s 持续满速 1 分钟约传输 7.5 GB，一次完整扫描可能消耗数十 GB。`--bandwidth` 是验收参照值，不限制总流量。请确认对端和计费额度允许，避免业务敏感时段长时间满载。

把示例地址替换为实际对端。以 1000 Mbps 下行作为示例。若 VPS 网卡标称 10 Gbps、实际套餐 1000 Mbps，应填 1000。默认 `reverse` 由对端发、本机收。

```bash
SERVER=192.0.2.10
DOWN=1000
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" --dry-run
```

平峰时执行一次，生成单独的基准记录。

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" \
  --direction reverse --json > normal.json
```

晚高峰在同一台客户端、同一网络、同一对端上执行。若更换了终端，请重新设置 SERVER 和 DOWN。没有平峰数据时可以省去 `--baseline normal.json`，此时只能判断当前时段。

```bash
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --bandwidth "$DOWN" \
  --direction reverse --baseline normal.json --json > evening.json
echo "验收退出码 $?"
jq '{status, single: .single.verdict, multi: .multi.verdict,
     single_reasons: .single.reasons, multi_reasons: .multi.reasons}' evening.json
```

上行需另测，按实际上行容量填写，例如 100 Mbps。两次报告分别保存，不能和下行报告混用。

```bash
UP=100
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --direction forward \
  --bandwidth "$UP" --json > normal-up.json
# 到上行晚高峰后再运行下一条
bash ./iperf3-tune.sh bench --peak --server "$SERVER" --direction forward \
  --bandwidth "$UP" --baseline normal-up.json --json > evening-up.json
```

首次可用 `--max-parallel 4 --scan-time 3 --time 10 --repeats 3` 缩短测试。正式验证建议使用默认时长。不要把 `--baseline` 输入文件和 `>` 输出文件设为同一文件，否则 shell 会先清空文件。

## 3. 验收标准

以下是本包的可调起点。没有自动识别晚高峰的时钟，测试时段由操作者选择。建议至少比较几个不同晚上的记录并留意异常低值。每次保存新的文件名。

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

## 4. 调优原理和复用结果

1. 用无额外参数的单流短测确认连通性。peak 分别筛选 1、2、4、8 流，即使单流已达标也继续多流。`--max-parallel` 接受 1 到 32 之间的整数，非 2 的幂也会测到上限。
2. 对每档流数先测系统默认算法，再用 iperf3 `-C` 尝试 BBR、CUBIC 或 `--congestion-list` 指定的候选。显式请求的算法必须与发送端报告一致，否则丢弃该候选。该步骤不切换系统全局算法。窗口比较包含内核自动调节，已知 RTT 时再按每流带宽时延积估算。固定窗口会受本地内核、可用内存、真实流数及 `--window-max` 约束。对端不接受的配置会记录失败。
3. 单流可用 `--scan-cpu` 增加绑核对照。默认 peak 不绑核，多流不会被统一钉在同一核心。`--scan` 还会加测多个窗口，增加时间和流量。`--scan-time` 默认 10 秒，`--scan-repeats` 默认 1。
4. 若不限速时重传或波动过大且没有合格方案，尝试按实测速度与容量较小值的 97%、92%、85% 控制总速率，按流数均分给 `-b`，质量恢复就停止降速。`--no-pacing` 关闭此项。限速后仍需通过原速度目标。仅正式测量出现拥塞时，最多追加一次对照复测，避免无限压测。
5. 优先采用质量和速度均过线的结果，同档按吞吐、重传和稳定度评分。多流组选择一个优选并发数做完整复测。报告保留筛选记录和复测记录。只通过选中的多流档位不能证明每个并发数都达标。

查看正式测量使用的参数和实测值。

```bash
jq '.single,.multi | select(.!=null) |
  {streams, bandwidth_mbps, worst_retrans_pct, stability_pct, retention_pct,
   effective_congestion, settings, verdict, reasons, argv}' evening.json
```

`.single` 和 `.multi` 是两组结论，`.best` 仅供兼容。`.trials` 为筛选结果，`.all` 为所有正式测试，`.runs` 保留各轮统计。`.argv` 可用于复现单次命令。限速、窗口、零拷贝和绑核只影响本次 iperf3 连接，不会改变其他业务的发送策略。若两组选出不同算法，应验证业务实际使用的默认算法。可用 `--congestion-list` 只列出当前默认算法，并加 `--no-pacing --no-zerocopy` 作对照。

## 5. 可选的主机系统调优

先在受控主机上预演，确认后才应用。建议先保留原始测速数据。若已经在用旧档位，请先回退再切换，避免旧参数继续影响结果。

```bash
sudo bash ./iperf3-tune.sh tune --peak --dry-run
sudo bash ./iperf3-tune.sh tune --peak
```

如需回退，执行 `sudo bash ./iperf3-tune.sh rollback`。peak 保留原有 TCP 缓冲初值和全局内存水位，适度提高自动调节上限，默认优先使用本机已加载的 BBR。未加载则保留当前算法。可通过 `--congestion cubic` 显式选择。尝试设置默认 fq，不替换已有网卡队列，不改 MTU、IRQ、网卡卸载、ECN 或反向路径过滤。新的默认算法主要影响新建连接。写入前备份，读回校验失败时尝试恢复本次之前的值。重复调优保留第一份回退基线。

`optimize --peak` 按检测、应用系统档位、可选远端同步、测速的顺序执行。它不会将某个短测胜出的算法强制写成整个系统的默认值。**测速未达标不会自动撤销已成功应用的主机配置**，需要时使用 `rollback`。如只想测量，使用 `bench`。

```bash
sudo bash ./iperf3-tune.sh optimize --peak --server "$SERVER" --bandwidth "$DOWN" --dry-run
```

确认有权管理两端后，才考虑在 `optimize` 增加 `--ssh-host "$SERVER" --ssh-user root --ssh-key "$HOME/.ssh/id_rsa"`。这会经 SSH 尝试安装远端缺失依赖、修改远端系统参数并按需启动临时服务。远端回退需对 `rollback` 提供对应 SSH 参数。优先使用密钥，其他方式见 `--help`。仅运行测试时不需要 SSH。反向测试中对端才是发送方，仅改本机无法控制对端业务使用的拥塞算法。

## 6. 其他命令及验证

- `detect` 检查主机和网卡。`status` 查看最近结果。`--detach`、`watch`、`tail`、`stop` 用于后台任务。
- 默认系统档位仍为 `aggressive`。旧版 `balanced`、`aggressive`、`extreme` 的系统影响和 peak 不同。旧版极限档会改反向路径过滤及大缓冲，不建议为了晚高峰直接启用。
- 普通用户状态默认在 `~/.local/state/iperf3-tune/`，遵循 `XDG_STATE_HOME`。root 默认状态在 `/var/lib/iperf3-tune/`，配置在 `/etc/iperf3-tune/`，日志在 `/var/log/iperf3-tune/`，系统参数文件为 `/etc/sysctl.d/99-iperf3-tune.conf`。最近一次报告会覆盖 `state.json`，请单独保留平峰和晚高峰文件。
- 原有 `iperf3-tuned` 支持 systemd 的 `init`、`install`、`run`、`canary`、`status` 和 `uninstall`。安装主程序不会自动启用。peak 的金丝雀只短测一次上次选出的配置，不能代替正式验收，也不会据一次波动自动回退。配置中可能保存 SSH 密码，请优先使用密钥。
- `sudo bash uninstall.sh` 会尝试回退并移除已安装的脚本，保留日志和状态目录。

```bash
# 离线测试，模拟 iperf3 输出和 sysctl，无需 root
python3 -B -m unittest discover -s tests -v

# 可选的原生 iperf3 双向兼容性测试，只在本机回环上跑，缺少依赖时返回 77
bash tests/real_iperf3.sh
```

参考 [ESnet iperf3 参数说明](https://software.es.net/iperf/invoking.html) 与 [多线程版本说明](https://software.es.net/iperf/faq.html)。
