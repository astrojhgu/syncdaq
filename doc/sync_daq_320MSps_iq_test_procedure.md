# sync_daq_320MSps_iq 测试规程

对象：`sync_daq_320MSps_iq`（XCZU47DR，8 通道 320 MSps 16 bit，8 个 100G 虚端口）。
目标：每次改动位流或固件后，用一小时内可重复的流程判定三件事——
**ARP 是否响应、数据面是否无损、确定性延迟是否仍然成立**。

规程中的数值分三类，不要混用：

| 标记 | 含义 |
|---|---|
| **判据** | 通过/不通过的硬线，与本机历史无关 |
| 参考基线 | 历史实测值，用于发现"变了"，**不是判据** |
| 实测 | 2026-11-25 在本机得到的数，仅作对照 |

---

## 0 环境与前置

| 项 | 值 |
|---|---|
| 板卡 | XCZU47DR，8 个 QSFP（8 个虚端口 10.100.11.20–27）|
| 主机 100G | `eno1np0`（Mellanox CX5，10.100.11.1/24，MTU 9000）|
| 板卡管理口 | SFP `172.20.2.167` / RJ45 `192.168.20.165`，UDP 3000 |
| 时钟 | `clk_src=2`（EXT_10M）+ `pps_src=1`（EXT_PPS），`clk_state=15` |
| 断电 | `~/pdu/reboot.sh`（断电约 6 s 自动恢复）|
| 数控 | `~/src/syncdaq/target/release/{send_cmd,fold_pps}` |
| 拨码 | JTAG 模式用于烧录验证；SD1 模式用于 `upgrade_fw` 与 PPS 跨上电测试 |

### 0.1 本工程的固定参数（写错不会报错，只会让数据悄悄错位）

| 参数 | 值 |
|---|---|
| `smp_rate` / `smp_bits` | 320 MSps / 16 |
| 初始化 | `init_rfsoc.yaml` |
| 每包点数 | 2048 复点 |
| 包长 | 8224 B（含头），每端口 156 kpps |
| 8 端口合计 | 1.25 Mpps ≈ 82 Gbps |
| `fold_pps` 参数 | `--fs 320000000 --fold-len 320000000 --iir-k 1e-2`（**不加** `--sample-bits`）|
| 监听端口 | 4000 / 4002 / 4004 / 4006（只测通道 0/2/4/6，这四个才有信号）|
| 相位参考基线 | **26**（等效 81 ns），幅度 147–163 |

---

## 1 工件流水（改动位流后必走）

```bash
P=sync_daq_320MSps_iq

# 1) GUI（或 batch）综合→实现→生成位流，出 .runs/impl_1/top_design_wrapper.bit
# 2) 导出 XSA（顺序不能颠倒：必须先有位流）
vivado -mode batch -source $P/scripts/wdt_export_xsa.tcl -tclargs $P/$P.xpr
# 3) 重建平台 + 重编 app + 打包
cd $P && scripts/update_platform.sh && scripts/force_compile.sh && scripts/gen_boot.sh
```

`gen_boot.sh` 自带三道防呆（位流指纹、XSA 一致性、ELF 新鲜度），过不了就是前面某步没做。

### 1.1 工件核对（每次都必须对一遍）

```bash
# 位流指纹：XSA / platform / ide / runs 四处必须相同
grep "位流指纹" <force_compile 或 gen_boot 的输出>

# 本次实测
#   位流 md5(前12)  b11f3a28ccb4
#   BOOT.bin md5    e4db5caff63f96308f7b7fd56da2cdf9
#   时序            Setup 2.170 ns / Hold 0.012 ns，0 失败端点
```

> 只并行编两个工程会在共享的 `~/.Xilinx` IP 缓存上撞车，写出损坏的 DCP
> （`top_design_smartconnect_0_1.dcp` 被截断）。**一次只编一个工程**。

### 1.2 两种上板方式

| 方式 | 命令 | 用于 |
|---|---|---|
| JTAG | `P=$P; scripts/jtag_run_force.sh` | 快速验证位流+app，不动 SD |
| SD | `./upgrade_fw --addr <IP> --fw $P/sw/daq_sys/sd_card/BOOT.bin --storage sd` 然后 PDU 断电 | PPS 跨上电测试、长期运行 |

`upgrade_fw` **绝不自动重启**；它结束后必须自己断电。重启后核对 `fw_ver` 是新的
（`Send cmd/Query.yaml`）。

---

## 2 主机侧前置自检（最容易被忽略，必做）

主机网卡的 RX 队列会**逐个死掉且不自愈**（机理见
`~/fpga/主机100G接收队列僵死_20261125.md`）。它伪装成"板卡只发一路"或
"固件不响应 ARP"。**不先做这一节，后面所有结论都不可信。**

```bash
# 2.1 静态配置
sudo ethtool -l eno1np0        # combined 期望 16
sudo ethtool -g eno1np0        # RX ring 期望 8192（默认 1024 太小）
sudo sysctl net.core.netdev_max_backlog   # 期望 300000

# 2.2 起流状态下动态判据（关键）
#   活跃完成向量：应接近 8 个（8 路流各占一个队列）
for i in 1 2; do grep mlx5_comp /proc/interrupts | grep 01:00.0 > /tmp/irq_$i.txt; sleep 3; done
#   丢包：应为 0
cat /sys/class/net/eno1np0/statistics/rx_missed_errors
#   drain 速率：应达 78–82 Gbps
cat /sys/class/net/eno1np0/statistics/rx_bytes
```

| 判据 | 通过条件 |
|---|---|
| 活跃 `mlx5_comp` 向量数 | ≥ 8（8 路流）|
| `rx_out_of_buffer` / `rx_missed_errors` 增量 | **0**（RQ 层没描述符 —— 这是僵死，属故障）|
| 网卡 drain（`rx_bytes_phy`）| ≥ 78 Gbps |
| `rx_discards_phy` 增量 | **允许非 0**，见下 |

> **两个丢包计数含义不同，不要混用：**
>
> | 计数 | 含义 | 是否异常 |
> |---|---|---|
> | `rx_out_of_buffer` / `rx_missed_errors` | 接收队列没有空闲描述符 | **异常**。驱动漏补描述符、队列僵死，只有 `-L` 重建能恢复 |
> | `rx_discards_phy` | 端口层丢弃（主机来不及收） | **正常**。82 Gbps 连续灌入、软件消费不过来时必然出现；本机实测满速时约 28% |
>
> 这台机器的 320 历史上一直是 21–35% 丢包，就是 `rx_discards_phy` 这一项。
> **本板卡是采集卡，ADC 连续产数、没有大缓存，用 802.3x pause 反压等于把丢包
> 从主机挪到采集端，更糟 —— 所以板卡不响应 pause 是设计上正确的行为，不是缺陷。**
> 主机侧实测每秒收到 7.5k 个 pause 请求而板卡照发不误，这是预期现象，不要当故障报。

不满足时的恢复（秒级生效，实测 21 → 78.6 Gbps）：

```bash
sudo ethtool -L eno1np0 combined 8 && sudo ethtool -L eno1np0 combined 16
```

> 这两条**不持久**：主机重启或网口 down/up 后退回 ring=1024。长期方案见上述文档。

---

## 3 测试一：ARP 响应

判据一律是 10.100.11.20–27 **八个端口全部应答**。`arping -c 1 -w 1` 是单发语义，
单次超时记一个失败，因此允许极偶发单端口丢失（§6.3），但**整轮 0/8 视为失败**。

```bash
chk(){ ok=0; for i in 0 1 2 3 4 5 6 7; do
        sudo -n arping -I eno1np0 10.100.11.2$i -c 1 -w 1 >/dev/null 2>&1 && ok=$((ok+1))
      done; echo $ok; }
```

| 编号 | 步骤 | 判据 |
|---|---|---|
| T1 | `send_cmd -c init_rfsoc.yaml -t 15`；`Query` | `trans_state=0x1`（未起流），`pkt_cnt1` 全 0 |
| **T2** | **不发 `StreamStart`，直接 `chk`** | **8/8** ← 本次修复的主判据 |
| T3 | `StreamStart`；`sleep 2`；`chk` | 8/8 |
| T4 | `StreamStop`；`sleep 0.5`；`chk` | 8/8 |
| T5 | `StreamStart`→1.4 s→`StreamStop`→0.35 s→`chk`，重复 10 轮 | 每轮 8/8；出现整轮 0/8 即为 wedge 回归 |
| T6 | 3 s 数据窗口：清 `GetCmacStat` → Start → 3 s → Stop → 读 `pkt_cnt1`/`GetCmacStat` | 见 §4 |
| T7 | 收尾再 `chk` | 8/8 |

修复前的对照（用于判断是否回归）：T2 = **0/8**；T5 的 12 次停流里 4 次进入
wedge（整轮 0/8，3 s 内不自愈）。修复后 30 轮起停无一次 wedge。

> **判据优先级：以 T2（未起流）、T4、T5（停流后）为准，不要用 T3 下结论。**
>
> 起流满速时 ARP 成功率天然偏低且不稳定（实测 3/8、4/8、5/8、8/8 都出现过），
> 而且**每发一轮 ARP 都会在主机侧引发 4–5 万帧的额外 `rx_missed`**
> （空跑基线为 0/8 s，见 §6.7）。这是主机在 82 Gbps 下的接收余量问题，
> 不是板卡的响应问题——停流后同一批端口立即稳定 8/8。

---

## 4 测试二：数据面一致性与丢包

```bash
send_cmd -c cmd/GetCmacStat.yaml -t 3      # 清零
send_cmd -c cmd/StreamStart.yaml -t 3; sleep 3
send_cmd -c cmd/StreamStop.yaml -t 5; sleep 0.5
send_cmd -c cmd/Query.yaml -t 3            # pkt_cnt1 / fifo_full_cnt
send_cmd -c cmd/GetCmacStat.yaml -t 3      # tx_frames / bad_fcs / frame_err
```

| 判据 | 通过条件 |
|---|---|
| `pkt_cnt1[i] × 8` vs CMAC `tx_frames` | 差 ≤ 2（本轮实测 `2,859,048` vs `2,859,046`）|
| `bad_fcs` / `frame_err` | 0 |
| `fifo_full_cnt` | 0 |
| 8 个 `pkt_cnt1` 是否相等 | 相等（±1 可接受）|

主机侧丢包用 `fold_pps` 日志里的比例看：320 的历史区间是 **21–35%**
（8 bit 的 640 是 33–42%）。若明显高于此，先回 §2 查队列。

---

## 5 测试三：PPS 跨上电相位（确定性延迟）

严格按 `pps_reboot_cycle_procedure.md` 执行，本节只固定 320 的参数。

### 5.1 起 `fold_pps`（跨轮常驻，只起一次）

```bash
for P in 0 2 4 6; do
  setsid nohup ./target/release/fold_pps --local 0.0.0.0:400$P \
    --output /dev/shm/pps$P.bin --fs 320000000 --fold-len 320000000 \
    --iir-k 1e-2 > /tmp/fold_$P.log 2>&1 &
done
```

`/dev/shm` 需 ≥ 10.2 GB（4 通道 × 2.56 GB）。**`fold_pps` 每轮重启会污染误差源**。

### 5.2 每轮

```bash
TAG=r320_ INIT=init_rfsoc.yaml ./run_round.sh <轮次> 3 12
```

单轮流程：PDU 断电 → 等 `locked: 0xf` → `init_rfsoc.yaml`（带重试 + `GetClk`
校验 `clk_src=2`/`pps_src=1`）→ `StreamStart` → 硬验证 `seq=0` → 采样 3 次（间隔 12 s）。

### 5.3 判据

| 项 | 判据 |
|---|---|
| 主判据 | 每通道前 100 点 `argmax(|IQ|)`，**所有轮次 × 所有通道严格相等** |
| 前置 | 每轮 `seq=0` 必须真的到达（`grep -c "收到 seq=0"` 必须增加；首轮看 `累加 包数 > 0`）|
| 参考基线 | 26（等效 81 ns），幅度 147–163。**不是判据**，若全部落在 27 且自洽也算稳定，但需单独解释 |
| 轮数 | ≥ 3 轮可判自洽；正式回归建议 5 轮 |

**不要做全图搜索**：只看开头 100 点。PPS 峰紧邻数据流起点，全图会被 10 Hz 干扰带偏。

本轮实测（新固件，5 轮 × 3 采样 × 4 通道 = 60 个测量）：**全部 peak=26**，
幅度 150.2–162.0。

---

## 6 坑（工程相关，踩过）

### 6.1 init 可能静默跳过 8 条 `XGbeCfgSingle`

冷启动后板卡自跑 `pl_reset → LMK → RFDC MTS → ADC Sync`，这期间发 `SetClk`/`Sync`
会超时；`send_cmd` 遇 `NotAllReplied` **中止后续命令**，于是 8 条 `XGbeCfgSingle`
全被跳过 —— 100G 头没装订，主机一个包都收不到，而 `send_cmd` 看起来"成功"。

**`Query` 的 `locked: 0xf` 只是 GT lane lock，不代表可以接 init。**
判据必须看 init 回包数：应为 **11**（1 SetClk + 8 XGbeCfgSingle + 1 Sync + 1 SetMixer）。

```bash
send_cmd -c init_rfsoc.yaml -t 15 | grep -oiE "[A-Za-z]*Reply" | sort | uniq -c
# 期望：1 SetClkReply / 8 XgbeCfgSingleReply / 1 SetMixerReply / 1 SyncReply
```

### 6.2 "只有一路流"通常不是板卡的问题

先回 §2 查主机队列。板卡侧自证：`GetCmacStat` 的 `tx_frames ≈ 8 × pkt_cnt1`
就说明 8 路都在线上。

### 6.3 偶发单端口 ARP 丢失不是回归

空闲状态打 200 发也会丢约 2 发，且同时段网卡 `rx_dropped`/`rx_missed_errors`
增量为 0。板卡侧 `tx_frames` 与成功次数严格 1:1（实测 160/160 窗口 `tx=160`），
说明"发了就一定到"，偶发失败在请求侧。

### 6.4 采样期间不要动板卡

一轮里只发一次 `StreamStart`。中途再发 `Sync`（内部会 `stop_stream`）或重复
`StreamStart` 都会让 `seq=0` 重来、缓冲清零，本轮数据作废。

### 6.5 换固件必须换 `TAG` 前缀

`pps_phase_log.csv` 是追加写的。2026-11-25 因为换固件没换前缀，`r320_1_*`
出现了两次（旧的 13:16 / 新的 13:20），只能靠时间戳区分。换固件一律
`TAG=r320_<版本>`。

### 6.7 起流中 ARP 失败的位置已定：主机 NIC 内部，不是板卡

受控 A/B 窗口（各 6 s，同一流、同一机器，重复 3 次）：

| 计数 | 空闲窗口 | 发 ARP 窗口 |
|---|---|---|
| `rx_packets_phy` | 1,250,000 /s | 1,251,000 /s |
| `tx_pause_ctrl_phy`（主机→板卡）| 7,450 /s | 7,460 /s |
| `rx_discards_phy` | 217k–261k /s（21%）| 278k–348k /s（24–28%）|
| `rx_out_of_buffer`（= sysfs `rx_missed_errors`）| 0 | 0 / 0 / 3,576 |
| 板卡 `rx_frames` | 7.65k /s | 26k /s |
| arping | — | 3–5 / 8 |

**先更正一条我先前报错的数据**：早前说过"起流中每发一轮 ARP 会多丢 4–5 万帧"，
那是**未受控窗口**（时长不固定、且中间可能跨越一次队列僵死）造成的假象。
受控窗口里 `rx_out_of_buffer` 三次有两次为 0，另一次 3,576 / 6 s。**那个数字不成立。**

真正可复现的是这两条：

**1. ARP 应答到了网卡，但没进内核。** 数"网卡收到的 64–127 B 小帧"（ARP 应答
就是 64 B）：

| 状态 | arping | 网卡收到小帧 | 内核邻居解析 |
|---|---|---|---|
| 停流后 | **8/8** | +8 | **8/8**，邻居表 `REACHABLE`（lladdr `10:70:fd:b3:60:ef`）|
| 起流中 | 3–7/8 | **+8 ~ +11** | **3/8**，邻居表 `FAILED` |

起流时网卡在 PHY 层数到了 8–11 个小帧（即 8 个应答都到了线上），但内核的 ARP
层没收到（`ip neigh` 显示 FAILED）。**所以板卡确实发了，丢在主机 NIC 从 PHY 到
协议栈这一段。** 这条也解释了为什么停流后立刻恢复 8/8。

**2. 小帧的丢失率（约 62%）明显高于数据帧的平均丢失率（21–28%）。**
ARP 帧不是 IP、无五元组，mlx5 RSS 统一送**默认队列**，该队列同时承载一路
156 kpps 的数据流，环形缓冲长期满，小帧挤不进去的概率更高。

> **判据结论：ARP 只以"未起流/停流后"（T2/T4/T5）为准。**
> 起流中（T3）测 ARP 没有意义 —— 它测的是主机接收路径的余量，不是板卡的响应。

### 6.8 `rx_missed_errors` 对应哪个硬件计数

实测同窗口内两者的增量**逐位相同**（3,576 / 3,576）：

```
/sys/class/net/eno1np0/statistics/rx_missed_errors   ==   ethtool -S 的 rx_out_of_buffer
```

查丢包时用哪个都行，但要记住它只覆盖"RQ 没有描述符"这一类，不覆盖端口层丢弃。

### 6.9 本机免密 sudo 清单（踩过坑）

`sudo -l` 显示 NOPASSWD 的有：`/usr/bin/tcpdump`、`/usr/sbin/ethtool`、`/usr/sbin/sysctl`、
`/usr/sbin/arping`、`/usr/sbin/ip`、`/bin/iperf{,3}`、`/home/user/src/dpdk_example/recv`、
`/home/user/src/syncdaq_dpdk/pktloss`。

两个坑：

1. **路径写错就不免密**：`sudo -n /usr/sbin/tcpdump` 要密码（实际二进制在 `/usr/bin/tcpdump`）。
2. **不要把 `timeout` 放 sudo 后面**：`sudo -n timeout 8 tcpdump ...` 是让 sudo 执行
   `timeout`，它不在清单里 → 直接报 `a password is required`，而且看起来像 tcpdump 没权限。
   正确写法：`timeout 8 sudo -n tcpdump ...`。

抓包时加 `-U`（逐包落盘），否则被 `timeout` 杀掉时缓冲丢包 —— 现象是
"received by filter 18" 但文件里只有 2 个包。

### 6.10 `ethtool -G/-L` 不持久

### 6.8 `ethtool -G/-L` 不持久

主机重启或网口 down/up 后 RX ring 退回 1024、队列重新分配。**每次上电后
先跑 §2**。

---

## 7 一次性回归清单

改动位流或固件后，按顺序勾完即可交付：

- [ ] 位流指纹四处一致；时序 Setup/Hold 无失败端点
- [ ] `BOOT.bin` 的 md5 记录在案
- [ ] §2 主机自检：活跃向量 ≥ 8、`rx_missed` 增量 0、drain ≥ 78 Gbps
- [ ] T1 `trans_state=0x1`、`pkt_cnt1` 全 0
- [ ] **T2 未起流 arping 8/8**
- [ ] T3 起流中 8/8、T4 停流后 8/8
- [ ] T5 10 轮起停无 wedge（无整轮 0/8）
- [ ] T6 `pkt_cnt1 × 8` 与 `tx_frames` 差 ≤ 2、`bad_fcs`/`frame_err`/`fifo_full_cnt` = 0
- [ ] §5 PPS 相位 5 轮全部相同（参考 26）
- [ ] 归档 `pps_320_<版本>.png` 与 CSV 行

---

## 8 归档

| 产物 | 位置 |
|---|---|
| 相位趋势图 | `~/src/syncdaq/pps.png`（每次采样刷新，要留就 `cp` 出去）|
| 逐次记录 | `~/src/syncdaq/pps_phase_log.csv`（追加）|
| 测试报告 | `~/src/syncdaq/doc/pps_arp_verify_test_<日期>.md` |
| 板卡侧的坑 | `~/fpga/主机100G接收队列僵死_20261125.md` |
| ARP 根因 | `~/fpga/ARP不响应根因_20261125.md` |

`fold_pps` 退出会删 `/dev/shm` 文件（`Drop` 里 `munmap` + `remove_file`），
要存档必须在运行期间 `cp` 出去。收工：`pkill -INT -x fold_pps`。
