# PPS 相位跨上电周期重复性测试规程

范围：**每次 PDU 断电冷启动后**，PPS 触发点相对采样时钟的相位是否逐轮完全相同。
工具用 `fold_pps`（用法见 `fold_pps_usage.md`），一键脚本是 `run_round.sh`。

---

## 0 与另外两份文档的边界（先看这个，别做重）

| 文档 | 测什么 | 判据 | 工具 |
|---|---|---|---|
| **本文** | **跨上电周期**：断电→上电→init→开流，循环 N 轮 | 前 100 点 `argmax(|IQ|)` 严格相等 | `fold_pps` |
| `~/fpga/doc/单次开机反复触发绝对延迟测试规程.md` | **一次开机内**反复触发（原文 §0 明确「不含上下电」） | `idx50`/`peak`/`corr` | `capture_pipeline_async` |
| `~/src/syncdaq/doc/pps_capture_procedure.md` | **JTAG 烧录**→初始化→开流，10 轮 | 同上（峰位） | `fold_pps` |

三者互补，不重复：一个管"上电后可重复"，一个管"开机内触发抖动"，一个管"烧录后可重复"。

**为什么不能用《单次开机》那套判据**：它取的是 101 帧里的**第 0 帧**（每帧 8192 B 一次性抓取），
而 `fold_pps` 是连续流按 1 秒折叠。前者的"帧"与后者的"index"语义不同，`idx50` 这套阈值搬不过来。

---

## 1 前置检查

### 1.1 确认固件与采样率（必须先做）

```bash
cd ~/src/syncdaq
./target/release/send_cmd -a <板卡IP>:3000 -c cmd/Query.yaml -t 2 | grep -E "smp_rate|smp_bits|fmt|fw_ver"
```

三者决定后面全部参数，写错不会报错、只会让数据悄悄错位：

| 固件 | `smp_rate` | `smp_bits` | `--fs` | `--fold-len` | 每包点数 | 每通道映射 | init 文件 | NCO |
|---|---|---|---|---|---|---|---|---|
| 100 MSps | 100 MSps | 16 | 100000000 | 100000000 | 2048 | 800 MB | `cmd/init_rfsoc_100.yaml` | **312.5 MHz** |
| 320 MSps | 320 MSps | 16 | 320000000 | 320000000 | 2048 | 2.56 GB | `cmd/init_rfsoc_320.yaml` | **351.5625 MHz** |
| 640 MSps | 640 MSps | 8 | 640000000 | 640000000 | 4096 | 5.12 GB | `cmd/init_rfsoc_640.yaml` | **351.5625 MHz** |

三个 init 文件的**条数不一样**，差别就在 `SetBitShift`：

| init 文件 | 条数 | 组成 |
|---|---|---|
| `cmd/init_rfsoc_100.yaml` | **19** | `SetClk` + 8×`XGbeCfgSingle` + `Sync` + `SetMixer` + 8×`SetDSA=0` |
| `cmd/init_rfsoc_320.yaml` | **19** | 同上 |
| `cmd/init_rfsoc_640.yaml` | **27** | 同上 + 8×`SetBitShift=3` |

**为什么 100/320 不能带 `SetBitShift`**：这条指令只对带 `mkTruncaterArrayCfg_8_0` 的
8 bit 工程有效（`manual.md` §4.1）。16 bit 工程里整条链路被 `#ifdef` 裁掉，
发过去会收到 `msg_type=0xffffffff` 的 `InvalidMsg`，`send_cmd` 因此返回 `HasInvalidReply`
并中止后续命令，`run_round.sh` 的 `grep "all replied"` 会判 init 失败。

100/320 的两份 init 里这 8 条**已经删掉**（原件备份为 `*.bak_setshift`），别再加回去。
640 保留 8×`SetBitShift=3`：那条链路在 640 上真实存在，删了会改 8 bit 数据的取位。

> 判据不受影响：`SetBitShift` 只改幅度/有效位数，不改峰的位置。三个工程用的是同一套
> "前 100 点 `argmax`"判据。

### 1.1.1 NCO 频率必须能被 RFDC 频率字精确表示

RFDC 的 NCO 是 48 位频率字，实际频率 `f = word × fs / 2^48`，所以
**`word = f × 2^48 / fs` 必须是整数**，否则设定值与真实值之间留下量化误差：

| fs | 频率字步长（`fs` 去掉所有 2 的因子后的奇数因子） | 选用 NCO | 频率字 | 是否精确 |
|---|---|---|---|---|
| 100 MSps | `fs = 2^8 × 390625` → **390.625 kHz** | 312.5 MHz | `0x3200000000000`（50 bit） | ✓ |
| 320 MSps | `fs = 2^12 × 78125` → **78.125 kHz** | 351.5625 MHz | `0x1194000000000`（49 bit） | ✓ |
| 640 MSps | `fs = 2^13 × 78125` → **78.125 kHz** | 351.5625 MHz | `0x8CA000000000`（48 bit） | ✓ |

反例（旧配置，均已弃用）：

| fs | 旧 NCO | `word` 的小数部分 | 后果 |
|---|---|---|---|
| 100 MSps | 256 MHz | `.375` | 实际 255.999999… MHz |
| 320 MSps | 256 MHz | `.812` | 实际 255.999999… MHz |
| 640 MSps | 481 MHz | `.406` | 实际 480.999999… MHz |

**为什么延迟测试要管这个**：这个测试比的是"每次上电后 PPS 脉冲落在第几个采样点"。
NCO 频率决定脉冲在基带的载波相位，设定值与真实值差一点点，就等于给每次测量叠了一个
不可控的系统项。换成能被频率字精确表示的值之后，**设定值就是硬件里真实跑的值**，
这一项从误差预算里彻底删掉。

验算（改配置后自己复查一遍）：

```bash
python3 -c "
from fractions import Fraction
for fs,f in [(100,312.5),(320,351.5625),(640,351.5625)]:
    w=Fraction(f)*2**48/Fraction(fs)
    print(f'fs={fs:>3} f={str(f):>9} word={w} 整数={w.denominator==1}'
          + (f' 0x{w.numerator:X}' if w.denominator==1 else ''))
"
```

改 NCO 时要同时改 `cmd/init_rfsoc_*.yaml` 里 `SetMixer` 的 `freq`，别只改 `SetMixer*.yaml`
—— 走 `run_round.sh` 的流程只会读 init 文件。

### 1.2 资源

`/dev/shm` 要放得下 4 通道映射（100/320/640 分别是 3.2 / 10.2 / 20.5 GB）：

```bash
df -h /dev/shm        # 640 需要 ≥ 21 GB 可用
pgrep -x fold_pps      # 应为空（上一轮残留先 pkill -INT）
```

### 1.3 端口与通道

只测 **0/2/4/6** 四个通道（这四个才有信号），对应监听端口 **4000/4002/4004/4006**。
通道号由端口唯一决定（`chan = port − 4000`），没有单独参数。

---

## 2 起 fold_pps（只起一次，跨轮常驻）

```bash
# 以 640 为例；100/320 改 --fs/--fold-len、去掉 --sample-bits、iir-k 按需
for P in 0 2 4 6; do
  setsid nohup ./target/release/fold_pps --local 0.0.0.0:400$P \
    --output /dev/shm/pps$P.bin --fs 640000000 --fold-len 640000000 \
    --sample-bits 8 --iir-k .5 > /tmp/fold_$P.log 2>&1 &
done
```

**必须常驻、只起一次。** 每轮靠 `StreamStart` 触发的 `seq=0` 自动清零缓冲。
若每轮重启进程，进程启动时刻就会混进误差源（它会把收到的第一个包当作 index 0）。

`--iir-k`：640 用 `.5`（沿用 `fold640.sh`，时间常数 2 圈）；100/320 用 `1e-2`（100 圈）。
k 只影响幅度收敛，不影响峰位。

---

## 3 每轮流程

```
1. ~/pdu/reboot.sh                       # PDU 断电约 6 s 再上电
2. 轮询直到 Query 回 locked: 0xf          # 两个 GEM 口都试，谁先通用谁
3. send_cmd -c cmd/init_rfsoc_{100,320,640}.yaml -t 15   # 按固件选
4. GetClk 校验 clk_src: 2 (EXT_10M) + pps_src: 1 (EXT_PPS)
   ——不满足则等 8 s 重试（最多 3 次），见 §6.1
5. send_cmd -c cmd/StreamStart.yaml -t 3
6. 确认 seq=0 到达（见 §4.2），然后采样约 30 s
7. 直接断电进下一轮（不发 StreamStop，reboot 会清掉流）
```

一键：

```bash
INIT=cmd/init_rfsoc_640.yaml TAG=r640_ ./run_round.sh <轮次> 3 12
#                                  轮次↑     采样次数↑ 间隔秒↑  → 5 + 2×12 ≈ 29 s
```

100/320 换成 `INIT=cmd/init_rfsoc_100.yaml` / `_320.yaml`，`TAG` 相应改成 `r100_` / `r320_`。
注意根目录那个老的 `init_rfsoc.yaml`（NCO 257 MHz、无 SetDSA/SetBitShift）**不要再用**。

**采样时长**：30 s 足够。640 用 `k=.5`（2 圈时间常数），丢包 30–40% 时有效时间常数约 6 圈，
30 s ≈ 30 圈，远超需要。100/320 若要看得更稳可给 `6 20`（2 分钟）。

---

## 4 判据

### 4.1 主判据：严格相等，不锚定已知值

对每个通道，取折叠图**前 100 点**的 `argmax(|IQ|)`：

```python
head = np.asarray(np.memmap('/dev/shm/pps0.bin', dtype=np.complex64, mode='r')[:100])
peak = int(np.argmax(np.abs(head)))
```

通过条件：**所有轮次 × 所有通道的 `peak` 完全相同**。

不要写成"必须等于 26/38"——那是**参考值不是判据**。若全部落在 27 而自洽，那也是稳定的，
只是需要单独解释为什么跟历史基线差 1。用自洽性判据才能区分"板卡变了"和"我们记错了"。

**不要做全图搜索**：640 上全图最大跳变落在 `64,000,036`（10 Hz 周期干扰），
真正的 PPS 峰在 37–38（取决于 NCO）。只看开头 100 点（PPS 紧邻数据流起点，峰离起点不到 40 点）。

### 4.2 前置判据：`seq=0` 必须真的到达

`fold_pps` 只在收到 `seq=0` 时清零缓冲。**若 StreamStart 后第一包（就是 `seq=0` 那包）丢了，
它不会清零**，上一轮的图会原样留着，argmax 还是 26/38 —— 于是"完美稳定"其实是假象。

所以每轮必须验证：

```bash
# 轮次 ≥2：日志里应新增一行"收到 seq=0：清零累加缓冲"
grep -c "收到 seq=0" /tmp/fold_0.log
# 首轮：这一行不会打印（acc_frames==0 时跳过），改看"累加包数 > 0"
grep -o "累加 [0-9]* 包" /tmp/fold_0.log | tail -1
```

不满足就是这一轮作废，不能拿旧图凑数。`run_round.sh` 已内置这条（不满足直接 `exit 2`）。

### 4.3 参考基线（当前实测）

**当前配置**（`cmd/init_rfsoc_*.yaml`，NCO 均为可精确表示的频率字）：

| 固件 | NCO | 相位 | 等效时间 | 已验轮数 | 峰值幅度 | 丢包率 | 验证状态 |
|---|---|---|---|---|---|---|---|
| 640 MSps 8 bit | 351.5625 MHz | **38** | 59.4 ns | 20 | 133–135 | 36–63% | ✅ 当前配置已验 |
| 100 MSps 16 bit | 312.5 MHz | 26 | 260 ns | 10 | 37–43 | 0 | ⚠️ **旧 NCO 的结果，新 NCO 下未测** |
| 320 MSps 16 bit | 351.5625 MHz | 26 | 81.25 ns | 10 | 147–163 | 21–35% | ⚠️ **旧 NCO 的结果，新 NCO 下未测** |

> ⚠️ **100/320 那两行不能当作新配置的基线**：它们的 26 是旧 `init_rfsoc.yaml`
> （NCO ≈256 MHz，非精确频率字）下测的。NCO 已换成 312.5 / 351.5625 MHz，
> 而 §4.4 已经证明峰位依赖 NCO，所以这两个数在新配置下**必须重测才算数**。
> 目前只有 640 用当前 `cmd/init_rfsoc_640.yaml` 完整跑过 20 轮。

历史配置（NCO 有量化误差，已弃用；数据保留在 `pps_reboot_test_20261116.md`）：

| 固件 | NCO | 相位 | 已验轮数 |
|---|---|---|---|
| 100 MSps | ≈256 MHz | 26 | 10 |
| 320 MSps | ≈256 MHz | 26 | 10 |
| 640 MSps | 481 MHz | **37** | 20 |

> ⚠ **640 换 NCO 后峰位从 37 变成 38**，这不是笔误，也不是板卡坏了：见 §4.4。

**这些数不能拼成延迟曲线**：三个工程的数据通路配置不同（8 bit vs 16 bit、每包 4096 vs 2048 点、
640 多 SetBitShift、NCO 不同）。要分解模拟/数字延迟，得在同一工程上扫采样率。

### 4.4 峰位依赖 NCO —— 换 NCO 必须重测基线

640 的 NCO 从 481 MHz 换到 351.5625 MHz，峰位就动了 1 个采样点（37 → 38）。原因不在延迟，
在混叠：**NCO 频率决定 PPS 脉冲被搬到基带的哪个位置，而基带位置决定采样波形的载波相位。**

| 工程 | NCO | 复基带采样范围 | 混叠后的基带频率 |
|---|---|---|---|
| 640 | 351.5625 MHz | ±320 MHz | 351.5625 − 640 = **−288.4375 MHz** |
| 640（旧） | 481 MHz | ±320 MHz | 481 − 640 = **−159 MHz** |

两者基带频率差了几个量级，`|IQ|` 峰值所在的采样点当然不同。所以：

1. **峰序号的绝对值不是纯物理延迟**，它包含 NCO 的贡献。
2. **判据必须和 NCO 配置绑定**：换 NCO 之后旧基线作废，必须重新测一轮再拿来比。
3. 跨工程、跨 NCO 的峰位**一律不可比**——能比的只有"同一配置下跨上电是否重复"。

这也是为什么 §4.3 的表格要把 NCO 列写出来：一个相位数字离开 NCO 配置就没有意义。

---

## 5 归档与中间产物

- **`pps.png` 随时可看**：`./pps_check.py /dev/shm/pps*.bin` 重画一次；
  `run_round.sh` 每次采样都会自动刷新。纵轴按实际幅度自动定（`y=±130` 之类会打在输出里）。
- **逐次记录** `pps_phase_log.csv`：每次采样 append 一行一通道，`label` 是轮次标签。
- **换固件必须换标签前缀**（`TAG=r320_` / `TAG=r640_`），否则同一个 CSV 里混两套数据。
- **要保留图**就 `cp pps.png pps_<固件>_r<轮>.png`——`pps.png` 每次刷新都会覆盖。
- **`fold_pps` 退出会删 `/dev/shm` 文件**（`Drop` 里 `munmap` + `remove_file`）。
  要存档必须在运行期间 `cp` 出去；`kill -9` 不走 `Drop`，文件会残留。

---

## 6 坑（都会让一轮数据悄悄失效）

### 6.1 init 可能零回包，而且失败得很安静

板卡上电后自己会跑一遍 `pl_reset → LMK04828 → RFDC MTS → ADC Sync`（串口 `/dev/ttyUSB1`
115200 能看到 `locked:6 2`、`pps sel: 0`、`=== RFDC Initialized`）。这期间发 `SetClk`/`Sync`
会超时，而 `send_cmd` 一遇 `NotAllReplied` 就**中止后面的命令** —— 8 条 `XGbeCfgSingle` 全被跳过，
100G 口没装订，主机一个包都收不到。

**`QueryReply` 的 `locked: 0xf` 只是 GT lane lock，不代表 LMK 锁好、不代表能接 init。**
"能 ping、能 Query"不是就绪判据。

对策：init 重试 + `GetClk` 校验 `clk_src: 2` / `pps_src: 1`。

### 6.2 两个控制口不一定都在线

同一块板卡两个 GEM 口：`[eth RJ45] 192.168.20.165`、`[eth SFP] 172.20.2.167`（MAC 相邻）。
实测有轮次 RJ45 口 60 s 内连 ARP 都没起。写死一个 IP 会把"板卡慢"误判成"板卡坏"。
对策：探测到哪个口就全程用哪个（`run_round.sh` 已内置）。

### 6.3 首轮 `seq=0` 不打印

`fold_pps` 只在 `acc_frames > 0` 时才打"收到 seq=0"，第一轮看不到是正常的（见 §4.2）。

### 6.4 640 的丢包率 33–42%，但不影响相位

8 bit 每包 **4096 点**，包率与 320 相同（156250 包/秒），等于 IIR 更新量翻倍，单线程吃不住。
丢在 UDP socket 层（`/proc/net/udp` 的 drops 列）和网卡 RX 层。`seq` 增量补偿保证不错位，
只影响收敛与幅度稳定性（实测 91–96 会飘）。要压丢包得给 socket 设 `SO_RCVBUF`
或改多队列——`fold_pps` 目前没设。

### 6.6 首次启动容易漏掉 `seq=0`（要预热）

`fold_pps` 进程刚起来后的**第一次** `StreamStart`，`seq=0` 那一包有较大概率收不到。
机制上说得通：收到 `seq=0` 时要 `fill(0.0)` 整个映射区（640 下 5.12 GB，约 1–2 秒），
这期间进程不 `recv`；而首次启动时 socket 缓冲还没被内核自动调优撑大，
最前面那几个包（包括 `seq=0`）更容易被丢。

症状：`run_round.sh` 报 `NO seq=0 AND no fresh data`，但板卡侧 `trans_state` 已经是 `0x703`、
`fold_pps` 也在累加包 —— 数据是通的，只是丢了基准那一包。

对策（任选）：
1. **预热**：起 `fold_pps` 之后先做一次 `StreamStart → 等 10 s → StreamStop`，再开始正式轮次；
   第二次之后的 `StreamStart` 就稳定了（实测第 2–20 轮 `seq=0` 一次没缺）。
2. **重试**：首轮验证失败时，`StreamStop → 等 2 s → StreamStart` 再来一次，不要 reboot
   （reboot 会白费 30 s，而且下一轮同样可能再丢）。

`run_round.sh` 目前是直接判这一轮作废（`exit 2`），不做重试——宁可失败也不拿错位的图充数。

### 6.5 采样期间不要动板卡

一轮里只发一次 `StreamStart`。中途再发 `Sync`（内部 `stop_stream`）或重复 `StreamStart`
都会让 `seq=0` 重来、缓冲被清零，采样数据作废。

---

## 7 结束后

```bash
# 停流（板卡侧），保留本地数据和进程以便继续看
./target/release/send_cmd -a <板卡IP>:3000 -c cmd/StreamStop.yaml -t 3

# 彻底收工：优雅退出（会自己删 /dev/shm 文件并归还内存）
pkill -INT -x fold_pps
```
