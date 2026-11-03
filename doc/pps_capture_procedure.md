# PPS 捕获稳定性测量流程

本文记录 2026-11-02/03 这一轮针对 **100MSps / 320MSps 固件** 的 PPS 捕获稳定性测量方法、
判据、结果，以及踩过的坑。目的是让任何人（或未来的我）能照着复现，不用再摸一遍。

---

## 1. 测什么

板卡的数据流是**用 PPS 启动**的：`StreamStart` 只是 arm，PL 里的 `AXISGate`
（`bsv/AXISGate.bsv` 的 `arm1` 规则）**只在 PPS 上升沿**把 `_transmit <= _armed` 开闸。

所以：

- 数据流第一包的 `seq = 0` 就是 PPS 边沿
- 把连续数据按 1 秒长度折叠（fold）之后，**PPS 应该固定落在同一个相位上**
- 这个相位在 100MSps 和 320MSps 上都是 **第 26 点附近**（0–50 之间）

测量目标：确认多次「烧录 → 初始化 → 开流」循环后，这个相位**不漂移**。

---

## 2. 环境与命令

### 2.1 硬件/网络

- 板卡控制口：`192.168.5.164:3000`（DHCP）
- 数据口：100G 网口，板卡发往主机 `10.100.11.1:4000`
- 主机接收口：`eno1np0`

### 2.2 烧录 + 初始化

```bash
# 1) JTAG 烧录（PL + FSBL + app），H 板上必须断电冷启动过再烧，避免 PL 状态残留
cd <工程>/scripts && ./jtag_run.sh

# 2) 初始化（网口参数 + 本振 257MHz + Sync）
cargo run --bin send_cmd --release -- -a 192.168.5.164:3000 -c ./init_rfsoc.yaml -t 15
```

> ⚠ **`-t 15` 不能省**。`init_rfsoc.yaml` 有 10 条命令，其中 `Sync` 要重配 RFDC，
> 用 `-t 4` 会报 `NotAllReplied`（看起来像板子挂了，其实只是超时）。
> 也别用广播地址 `192.168.5.255` 配长超时——单播更可控。

### 2.3 捕获（先起监听，再开流）

```bash
# 1) 先启动 fold_pps（监听 4000 端口）
cargo run --bin fold_pps --release -- \
    --local 0.0.0.0:4000 \
    --output ./test_data/pps.bin \
    --fs 100000000 --fold-len 100000000 \
    --duration 60 --snapshot-sec 5

# 2) 再开数据流（顺序不能反，否则丢起始包）
cargo run --bin send_cmd --release -- -a 192.168.5.164:3000 -c cmd/StreamStart.yaml -t 3

# 3) 结束后停流
cargo run --bin send_cmd --release -- -a 192.168.5.164:3000 -c cmd/StreamStop.yaml -t 3
```

**参数说明**

| 参数 | 100MSps | 320MSps | 含义 |
|---|---|---|---|
| `--fs` | `100000000` | `320000000` | 采样率，仅用于打印换算 |
| `--fold-len` | `100000000` | `320000000` | 折叠长度 = 1 秒的点数 |
| `--duration` | 60 | 60 | 总捕获秒数 |
| `--snapshot-sec` | 5 | 5 | 每 N 秒落一次盘 |
| 内存占用 | 1.6 GB | 5.12 GB | 双缓冲（累加 + 快照） |
| 输出文件 | 800 MB | 2.56 GB | `fold-len × 2 × 4 B`（f32 交错 I/Q） |

> ⚠ `--snapshot-sec` 的行为是**覆盖同一个输出文件**（`write_snapshot` 用临时文件 +
> 原子 `rename`）。想保留每个快照，得在外部每 N 秒 `cp` 一次——`rename` 是原子的，
> 所以 `cp` 读到的永远是完整文件。

### 2.4 数据格式

`pps.bin` 是 **`complex<float>` 交错 I/Q**（`[I0,Q0,I1,Q1,...]`），
**没有文件头**，长度 = `fold-len` 个复点。每个点是折叠后同一相位的**平均值**
（`fold_pps` 写盘时除以圈数）。

---

## 3. 判据：找「跳变沿」，不是找「最大幅度」

**这是本轮最大的坑。** PPS 是脉冲，正确判法是看**相邻点的幅度跳变**：

```python
import numpy as np
N = 100_000_000                      # 320MSps 用 320_000_000
a = np.memmap('pps.bin', dtype=np.float32, mode='r', shape=(N, 2))

best = (-1, -1); prev = None
for s in range(0, N, 10_000_000):
    e = min(N, s + 10_000_000)
    m = np.sqrt(np.asarray(a[s:e,0], dtype=np.float64)**2 +
                np.asarray(a[s:e,1], dtype=np.float64)**2)
    if prev is not None:              # 跨块拼接，避免漏掉块边界上的跳变
        m = np.concatenate(([prev], m)); base = s - 1
    else:
        base = s
    d = np.abs(np.diff(m))
    if len(d):
        j = int(np.argmax(d))
        if d[j] > best[0]: best = (d[j], base + j)
    prev = m[-1]
print(best)   # (跳变幅度, 相位) -> 期望相位 26
```

**不要**用 `np.argmax(mag)` 找最大幅度：那个位置是信号自身的特征（实测在 523.8 ms 附近），
和 PPS 无关。用错方法会得出「PPS 漂移到了 0.52 秒」的错误结论。

---

## 4. 标准测量流程（单轮）

```bash
# 0) 干净起点
send_cmd -a 192.168.5.164:3000 -c cmd/StreamStop.yaml -t 3

# 1) 烧录
cd <工程>/scripts && ./jtag_run.sh

# 2) 等板卡起来（DHCP + app 启动约 15-20 秒）
send_cmd -a 192.168.5.164:3000 -c cmd/Query.yaml -t 2     # 确认 smp_rate 正确

# 3) 初始化（-t 15！）
send_cmd -a 192.168.5.164:3000 -c ./init_rfsoc.yaml -t 15

# 4) 先起 fold_pps
cargo run --bin fold_pps --release -- --local 0.0.0.0:4000 \
    --output ./test_data/pps.bin --fs <fs> --fold-len <fold_len> \
    --duration 60 --snapshot-sec 5 &

# 5) 再开流
sleep 2
send_cmd -a 192.168.5.164:3000 -c cmd/StreamStart.yaml -t 3

# 6) 等 fold_pps 结束（60 秒），保存结果
wait
cp test_data/pps.bin test_data/run_<N>.bin

# 7) 停流
send_cmd -a 192.168.5.164:3000 -c cmd/StreamStop.yaml -t 3
```

**10 轮循环**就是把上面第 1–7 步重复 10 次，每轮结果存成 `run_01.bin … run_10.bin`。

---

## 5. 本轮结果（2026-11-02/03）

### 100MSps（10 轮）

| 轮次 | 相位 | 幅度 | 丢包 | 快照数 |
|---|---|---|---|---|
| run_01 … run_10 | **全部 26** | 34.8 – 35.7 | **0** | 11 |

### 320MSps（10 轮）

| 轮次 | 相位 | 幅度 | 丢包 | 快照数 |
|---|---|---|---|---|
| run320_01 … run320_10 | **全部 26** | 96.7 – 115.2 | 72 万 – 360 万包 | 10–11 |

**相位分布：两个工程都是 `[26]`，零漂移。**

### 关于 320 的丢包

320 MSps 数据率约 2.6 GB/s，主机侧 `fold_pps` 单线程收 UDP + 每 5 秒写 2.4 GB
快照，跟不上，所以每轮丢几十万到几百万包。

**但丢包不影响相位判定**：`fold_pps` 用包头 `seq` 做点索引，丢包只减少某相位的
累加次数，不会让后续数据错位。320 的幅度看起来比 100MSps 大（1e2 vs 3.5e1），
正是因为写盘时除以的圈数（`cycles`）更少。

---

## 6. 已知的坑（务必先看）

1. **判据用错**：用最大幅度找 PPS → 得到 523.8 ms 的假峰。必须用相邻点跳变。
2. **`init_rfsoc.yaml` 必须含 `SetClk`**：它是 `clk_src: 2 (EXT_10M)`、`pps_src: 1 (EXT_PPS)`。
   外部 PPS 走 EXT 通道，跳过 `SetClk` 会让时钟停在 GPS 域，数据流和 PPS 对不齐。
3. **`-t 4` 会超时**：`init_rfsoc.yaml` 有 10 条命令，`Sync` 较慢，用 `-t 15`。
4. **`--snapshot-sec` 覆盖写同一文件**：要保留快照需外部 `cp`（原子 `rename` 保证完整）。
5. **顺序不能反**：先起 `fold_pps` 监听，再 `StreamStart`，否则丢起始包。
6. **PL 复位（`pl_reset_pulse()`）与 PPS 相位无关**：做过 A/B/C 三组对照
   （`main()` 最前 / 不存在 / `init_lmk04828()` 之后），两个工程各 3 次，
   **18 次捕获全部相位 26**。它的价值仅是预防无法复现的偶发 PPS 故障，不改变相位。

---

## 7. 数据与清理

- 100MSps：`run_01..10.bin` 各 800 MB
- 320MSps：`run320_01..10.bin` 各 2.56 GB
- 合计约 **34 GB**，都在 `~/src/syncdaq/test_data/`

测完建议只留 1–2 轮代表数据，其余删掉（磁盘容易吃满）。
