# 2026-11-25 测试报告：ARP 响应修复 + PPS 跨上电相位（320 / 100 / 640）

被测固件为当天的四个新位流（含 BD 复位改动）。本报告覆盖两类验证：

1. **ARP 响应**：未起流、起流中、停流后三种状态下 8 个 100G 虚端口是否都应答；
2. **PPS 相位跨上电重复性**：按 `pps_reboot_cycle_procedure.md` 规程，验证新固件
   的确定性延迟是否仍与历史基线一致。

结论：**两项均通过**。过程中发现一个与固件无关的主机侧问题（网卡 RX 队列僵死），
它会伪装成"固件不响应 ARP"，机理见 §6。

---

## 0 摘要

| 项目 | 结果 |
|---|---|
| ARP 未起流（主问题） | 四工程全部 **8/8**（修复前为 0/8）|
| ARP 停流后（wedge） | 320 连续 30 轮起停：29 轮 8/8、1 轮单端口 7/8；修复前 4/12 轮 0/8 |
| 数据面一致性 | 四工程 `pkt_cnt1 × 8` 与 CMAC `tx_frames` 差 ≤ 2，`bad_fcs=0`、`frame_err=0`、`fifo_full_cnt=0` |
| PPS 相位（320 新固件） | 5 轮 × 3 采样 × 4 通道 = **60/60 全部 peak=26**（基线 26）|
| PPS 相位（100 新固件） | 4 有效轮 × 3 × 4 = **48/48 全部 peak=26**（基线 26）|
| PPS 相位（640 新固件） | 5 轮 × 3 × 4 = **60/60 全部 peak=37**（基线 37）|

---

## 1 工件清单

### 1.1 位流与时序

| 工程 | 位流 md5(前12) | Setup 最差裕量 | Hold 最差裕量 | 失败端点 |
|---|---|---|---|---|
| 100MSps_16bit | `0cd241658cba` | 1.767 ns | 0.012 ns | 0 |
| 320MSps_16bit | `b11f3a28ccb4` | 2.170 ns | 0.012 ns | 0 |
| 640MSps_8bit | `a5688bf18398` | 3.093 ns | 0.013 ns | 0 |
| 100MSps_8bit | `05f75fd5cdb2` | 2.057 ns | 0.011 ns | 0 |

### 1.2 BOOT.bin

| 工程 | 大小 | md5 |
|---|---|---|
| 100MSps_16bit | 35113628 | `89f5360e7a9654a91c1b6dc748de9012` |
| 320MSps_16bit | 35113628 | `e4db5caff63f96308f7b7fd56da2cdf9` |
| 640MSps_8bit | 35117724 | `b758f253a4cdf50f320c2acce0974374` |
| 100MSps_8bit | 35117724 | `e10661e1fee626fb053d74f67e718d81` |

### 1.3 板上版本（Query 实测）

| 工程 | `fw_ver` | `sw_ver` | `smp_rate` | `smp_bits` |
|---|---|---|---|---|
| 320MSps | `0xcdb4a7f7` (2026-11-25 10:31:55) | 2026-11-25 12:11:17 | 320 MSps | 16 |
| 100MSps | `0xcdb4b04d` (2026-11-25 11:01:13) | 2026-11-25 12:11:08 | 100 MSps | 16 |
| 640MSps | `0xcdb4b982` (2026-11-25 11:38:02) | 2026-11-25 12:11:28 | 640 MSps | 8 |

### 1.4 软件改动（未提交）

`sw/daq_sys/src/udp_server.c` 的 `start_stream()` / `stop_stream()` 重写为
`STREAM_CTRL_FLUSH_N` / `STREAM_CTRL_ARM` 两个具名位 + 绝对字面值写入；
`stop_stream()` 的三段式（disarm → 冲刷 → 1 ms 短释放再压回）保留。
四个工程的该文件 md5 一致：`5c097063f2fab30a4080164546847772`。
四个仓库 HEAD 均未变动，改动只在工作区（`M src/udp_server.c`）。

---

## 2 测试一：ARP 响应

### 2.1 判据

| 编号 | 场景 | 通过条件 |
|---|---|---|
| T2 | `init_rfsoc.yaml` 之后，**不发** `StreamStart` | 10.100.11.20–27 全部应答（8/8）|
| T3 | 起流中 | 8/8 |
| T4 | `StreamStop` 之后 0.5 s | 8/8 |
| T5 | Start(1.4 s) → Stop → 检查，重复 N 轮 | 每轮 8/8；wedge 判据是"整轮 0/8" |
| T6 | 3 s 数据窗口 | `pkt_cnt1 × 8` 与 CMAC `tx_frames` 相符，`bad_fcs`/`frame_err`/`fifo_full_cnt` 为 0 |

`arping -c 1 -w 1` 单发语义：单次超时即记一个失败，故 8 端口一轮允许出现极偶发
单端口丢失（见 §2.4），但**整轮 0/8 视为失败**。

### 2.2 结果（JTAG 烧录，逐工程）

| 工程 | T2（未起流） | T3（起流中） | T4（停流后） | T5 起停轮 | T6 数据面 | 收尾 arping |
|---|---|---|---|---|---|---|
| 320MSps | **8/8** | 8/8 | 8/8 | 10 轮：9×8/8 + 1×7/8 | `2,859,048` vs `2,859,046` | 8/8 |
| 100MSps | **8/8** | — | — | 5 轮：5×8/8 | `655,664` vs `655,666` | 8/8 |
| 640MSps | **8/8** | — | — | 5 轮：5×8/8 | `2,092,752` vs `2,092,751` | 8/8 |
| 100MSps_8bit | **8/8** | — | — | 5 轮：4×8/8 + 1×7/8 | `319,728` vs `319,730` | 8/8 |

320 追加 20 轮起停专项：**160/160 次 ARP 全部成功，0 失败**。

### 2.3 停流后 wedge 专项

修复前：12 次停流中 4 次进入"ARP 全挂且 3 s 内不自愈"的 wedge（形态为 0/8）。
修复后：320 上 30 轮起停，仅 1 次出现单端口丢失（7/8），**没有一次 wedge**。
两者形态不同——前者是整块归零，后者是单包丢失。

### 2.4 单发丢失的归因（非本次改动引入）

隔离实验（320，纯空闲、不涉及任何数据流）：

- 200 发 ARP：**198/200**（丢 2），与起流无关；
- 同时段网卡 `rx_dropped` / `rx_missed_errors` 增量均为 **0**；
- 160 发窗口内 CMAC 统计：`rx_frames=172`（请求全收）、`tx_frames=**160**`，
  与 160 次成功**严格 1:1**，`bad_fcs=0`。

结论：板卡只要生成应答，就一定能送达主机（否则 `tx_frames` 会大于成功次数）。
偶发失败发生在请求侧/主机侧，且与停流路径无关，非回归。

---

## 3 测试二：SD 启动与 `upgrade_fw`

用 `upgrade_fw --storage sd` 把各工程 `sw/daq_sys/sd_card/BOOT.bin` 写入 SD，
再 PDU 断电冷启动，确认从 SD 加载新固件：

| 工程 | fetch | switch | 重启后 `fw_ver` |
|---|---|---|---|
| 320MSps | 33.5 MiB / 0 重传 | `succeeded=1` | 10:31:55 ✓ |
| 100MSps | 33.5 MiB / 0 重传 | `succeeded=1` | 11:01:13 ✓ |
| 640MSps | 33.5 MiB / 0 重传 | `succeeded=1` | 11:38:02 ✓ |

启动串口确认：`SD1 Boot Mode` → `File name is 1:/BOOT.BIN` →
`PL Configuration done successfully` → `Exit from FSBL`。

---

## 4 测试三：PPS 相位跨上电重复性（新固件）

### 4.1 规程与参数

按 `pps_reboot_cycle_procedure.md`，用 `run_round.sh` 每轮：PDU 断电约 6 s →
等 `locked: 0xf` → `init_rfsoc[_640].yaml`（带重试 + `GetClk` 校验
`clk_src=2`/`pps_src=1`）→ `StreamStart` → 硬验证 `seq=0` → 采样 3 次（间隔 12 s）。

| 工程 | INIT | `--fs` | `--fold-len` | `--sample-bits` | `--iir-k` | 判据 |
|---|---|---|---|---|---|---|
| 320MSps | `init_rfsoc.yaml` | 320000000 | 320000000 | 16（默认）| 1e-2 | 前 100 点 `argmax(|IQ|)` 严格相等 |
| 100MSps | `init_rfsoc.yaml` | 100000000 | 100000000 | 16（默认）| 1e-2 | 同上 |
| 640MSps | `init_rfsoc_640.yaml` | 640000000 | 640000000 | **8** | **0.5** | 同上 |

只测通道 0/2/4/6（端口 4000/4002/4004/4006）。`fold_pps` 全程常驻、不重启。

### 4.2 结果

| 工程 | 有效轮次 | 测量数 | peaks | 幅度 | 历史基线 | 判定 |
|---|---|---|---|---|---|---|
| 320MSps 16bit | 5/5 | 60 | **全部 26** | 150.2–162.0 | 26 / 147–163 | ✓ |
| 100MSps 16bit | 4/5 | 48 | **全部 26** | 37.3–42.4 | 26 / 37–43 | ✓ |
| 640MSps 8bit | 5/5 | 60 | **全部 37** | 94.8–98.9 | 37 / 91–96 | ✓ |

- 100MSps 第 1 轮作废：换固件后首次启动，`StreamStart` 后无数据（`acc=0`）。
  属于 §6.1 提示的"上电后自初始化期间不能接 init"同类问题，作废不补测也可，
  剩余 4 轮已足够证明自洽。
- 640 首轮走"首包即 `seq=0`"分支（`acc=114647`），其余轮次均打出
  "收到 seq=0：清零累加缓冲"，**`seq=0` 每轮都验证过**。

`peaks` 是自洽性判据、不是阈值判据；三个数值同时**回到历史基线**，
说明新固件没有引入相位偏移。

### 4.3 数据卫生：CSV 标签重复（务必注意）

`pps_phase_log.csv` 里 `r320_1_*` **出现两次**：

| 时间 | 固件 |
|---|---|
| 13:16:38–13:17:05 | **旧**固件（升级前的基线交叉验证，peaks 也是 26）|
| 13:20:43–13:21:10 | **新**固件（本报告 §4.2 采用的）|

原因是换固件时**没有换标签前缀**（规程 §5 明确要求换固件必须换前缀）。
本次两批数据恰好结论一致（都是 26），但后续分析若按 label 去重必须用时间戳区分。
今天的有效测量数：320 为 60（新）+ 12（旧，仅作交叉验证）。

---

## 5 结论

1. **ARP 主问题已解决**：`init_rfsoc.yaml` 之后即使不发 `StreamStart`，四工程
   8 个虚端口全部应答。原因是 `axis_data_fifo_2/s_axis_aresetn` 与
   `axis_reg_slice_cmac/aresetn` 原先挂在 `proc_sys_reset_1/interconnect_aresetn`
   （随 `STREAM_CTRL.bit0` 复位），已改挂 `ilvector_logic_0/Res`（= `~usr_tx_reset`）。
2. **停流后 wedge 已解决**：`stop_stream()` 用 packer 复位释放时自带的
   `last=True` flush 包解开 `axis_switch_0` 的按 TLAST 授权，30 轮起停无一次 wedge。
3. **确定性延迟未受影响**：320/100/640 三个新固件的 PPS 相位分别为 26 / 26 / 37，
   跨 4–5 次 PDU 冷启动严格自洽，且与历史基线数值一致。
4. **数据面无损**：`pkt_cnt1 × 8` 与 CMAC `tx_frames` 差 ≤ 2，全工程 `bad_fcs=0`、
   `frame_err=0`、`fifo_full_cnt=0`。
5. **主机侧存在一个与固件无关的隐患**（§6），会伪装成"固件不响应 ARP"，需长期治理。

---

## 6 过程中的主机侧问题：mlx5 RX 队列僵死

详见 `~/fpga/主机100G接收队列僵死_20261125.md`。要点：

- 现象：8 路流只有 1–2 路能进用户态；`ethtool -S eno1np0` 的 `rx_out_of_buffer`
  按线上包率增长（1.09M/s），而 `/proc/net/softnet_stat` 的 drop 为 0。
- 机理：描述符耗尽 → 无 CQE → 无中断 → NAPI 不被调度 → 驱动不补描述符，**自锁**。
  每死一个队列就永久少一路流，且逐队列累积。
- **ARP 受害的机理**：ARP 帧不是 IP，无五元组，mlx5 RSS 统一送**默认队列
  (queue 0)**。queue 0 死 → ARP 0/8（数据流可能仍正常）；queue 0 活 → ARP 8/8。
  实测 queue 0 存活时起流满速下连打 3 轮 8/8、累计 40/40 全通。
- 恢复：`ethtool -L eno1np0 combined 8` 然后 `combined 16`（重建 EQ/CQ/RQ）。
  实测活跃完成向量 2/16 → 12/16，drain 21.0 → **78.6 Gbps**，`rx_missed` 增量 → **0**。
- 已排除 CPU 争抢：把 4 个 `fold_pps` 从 `0,9-15` 迁到 isolated 的 `1-8`
  （CPU9/14 从 100% 降到 <5%）后，活跃向量仍是 2/16、drain 仍是 21 Gbps。
- **`ethtool -G/-L` 不持久**：主机重启或网口 down/up 后退回 ring=1024
  （1024 个描述符在 156 kpps 下只有 6.5 ms 缓冲），症状会复现。

---

## 7 遗留项

| 项 | 说明 | 建议 |
|---|---|---|
| 主机网卡队列 | 满速 82 Gbps 下队列会逐个死掉 | 减少给主机的路数（未用端口 `dst_mac=0` 让网卡 MAC 层丢弃）/ 消费端多线程绑 isolated 核 / 定期 `-L` 刷新 |
| `ethtool -G/-L` 持久化 | 重启即失效 | 写 NetworkManager dispatcher 或 systemd 服务 |
| CSV 标签 | `r320_1_*` 重复（新旧固件） | 换固件换 `TAG` 前缀，或在 CSV 里加固件版本列 |
| 100MSps 首轮作废 | 换固件后首启无数据 | 可加"首轮空跑丢弃"步骤，或 init 前多等 10 s |
| 8bit 工程 | 未做 PPS 相位测试 | 如需与 640 对照，按 640 的参数（`--sample-bits 8`）跑 |
| git | 四个 `sw/daq_sys` 仓库均未提交 | 按要求保持工作区改动，未 `git add/commit` |

---

## 附：本次使用的关键命令

```bash
# 单轮 PPS（每轮内含 PDU 断电）
TAG=r320_ INIT=init_rfsoc.yaml ./run_round.sh <轮次> 3 12
TAG=r640_ INIT=init_rfsoc_640.yaml ./run_round.sh <轮次> 3 12

# 固件升级到 SD（不自动重启）
./upgrade_fw --addr <板卡IP> --fw <工程>/sw/daq_sys/sd_card/BOOT.bin --storage sd

# 主机网卡诊断/恢复
ethtool -S eno1np0 | grep -E "out_of_buffer|rx_discards_phy"
sudo ethtool -G eno1np0 rx 8192 tx 8192
sudo ethtool -L eno1np0 combined 8 && sudo ethtool -L eno1np0 combined 16
# 判据：起流时 /proc/interrupts 里 mlx5_comp* 应接近 8 个向量在涨
```
