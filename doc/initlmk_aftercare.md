# InitLmk 之后要恢复哪些现场

`InitLmk`（magic `0x00001401`）让固件重新走一遍 LMK04828 的完整配置流程：
软复位 → 136 条寄存器 → 等 PLL 首锁 → 对齐 DCLKout 分频器（SYNC）→ 等重锁，
然后自己把被冲掉的配置装回去。

**TL;DR：绝大多数现场固件已经替你恢复了，你只需要重新开流。**
下面是精确清单，以及几个它不管的例外。

---

## 1 固件替你恢复的（不用再发命令）

| 项目 | 谁被冲掉 | 固件怎么恢复 |
|---|---|---|
| PPS 源选择 `PPS_SEL` | PL 里的 `axi_gpio`，LMK 停时钟期间被复位 → 回默认（`GPS_PPS`） | handler 里先读旧值，`lmk04828_reinit()` 后写回 |
| 时钟源选择 `clk_sel` | PS GPIO 33/34（其实不在 PL，不受影响，纯保险） | 同上，读旧值写回 |
| PPS 等待器 `mkPpsWaiter` | PL，同 `PPS_SEL` 一起被复位 | `init_rfdc()` 内部的 `set_lmk_sync(1)` 写回 |
| NCO / mixer | `init_rfdc()` 里的 `XRFdc_Reset(ADC_TILE, -1)` 会把它清成默认 | 先 `get_mixer_settings()` 存下 freq/phase，重配后 `reset_mixer()` 装回 |
| RFDC MTS（多 tile 同步） | 采样时钟来自 LMK，重配后相位变了 | `init_rfdc()` 重做，串口日志里能看到 `ADC Multi-Tile-Sync completed successfully` |
| 数据流状态 | `STREAM_CTRL` 被复位成"关流" | 若调用时正在发流，handler 会先 `stop_stream()` |

**所以你不需要在 `InitLmk` 之后补发：**

- ~~`SetClk`~~
- ~~`SetMixer`~~
- ~~`Sync`~~（`InitLmk` 内部已经做了一次 `init_rfdc()`）
- ~~`SetDSA`~~（见 §3，`init_rfdc()` 本来就不动 DSA）

`GetDSA` / `GetMixer` / `GetClk` 在 `InitLmk` 前后读出来是完全一致的——这是实测过的，
不是设计意图。

---

## 2 你需要自己做的

### 2.1 重新开流（唯一必须做的事）

`InitLmk` 会**停掉**正在跑的数据流，但**不会**替你重新开。因为开流前必须先起好接收端
（`fold_pps` 之类），这个时序主机才清楚。

```bash
# 1) 先起接收端
cargo run --bin fold_pps --release -- --local 0.0.0.0:4000 \
    --output /dev/shm/pps0.bin --fs 320000000 --fold-len 320000000

# 2) 再开流
send_cmd -a <IP>:3000 -c cmd/StreamStart.yaml -t 3
```

顺序反了会丢掉 `seq=0` 那一包，折叠图 index 0 就不再是 PPS 边沿。

### 2.2 如果你在跑多通道采集

`InitLmk` 期间 PL 时钟会中断，所有通道的流都会停。恢复后要重新
`StreamStart`，且**重新检查首包**（见 §4 的坑）。

---

## 3 几个它不管的例外

### 3.1 mixer 的 `sync` 参数被固定成 1

`get_mixer_settings()` 只返回 `freq` / `phase`，不返回 `EventSource`。
`reset_mixer()` 调用时 `sync` 参数在固件里写死为 `1`（SYSREF 同步）。

**如果你原来用的是 `sync: 0`（TILE 事件触发），`InitLmk` 之后会变成 1。**
要严格保真得先给 `get_mixer_settings()` 加上 EventSource 读回。

### 3.2 它恢复的是"当前值"，不是"你想要的值"

如果 `InitLmk` 之前**从来没设过** mixer（freq = 0），那恢复出来还是 0——
它不负责凭空补一个 257 MHz。同理 DSA 保持原值，不会被拉回某个"标准值"。

### 3.3 DSA 不受影响

`init_rfdc()` 不会改 DSA。实测 `InitLmk` 前后 `GetDSA` 都是 `27`。
但如果你的应用依赖某个特定衰减值，请在 `InitLmk` 之后确认一次。

### 3.4 `InitLmk` 不做的事

- 不动 CMAC（它的 GT 参考时钟是板上独立的 156.25 MHz，不走 LMK）
- 不动网络配置（`XGbeCfg` 那套）
- 不复位 PL 逻辑（`pl_reset_pulse` 不参与）
- 不重启 PS

---

## 4 验证方法

### 4.1 看锁状态

```bash
send_cmd -a <IP>:3000 -c cmd/InitLmk.yaml -t 60
# → InitLmkReply{msg_id: ..., locked: 0xf}
```

`locked` 的编码与 `QueryReply.locked` 相同：`0x0c | PLL1锁<<1 | PLL2锁`，
`0x0f` 才是双锁。返回非 `0x0f` 说明 LMK 没锁上，后面的一切都别信。

### 4.2 看时钟/PPS 源有没有回来

```bash
send_cmd -a <IP>:3000 -c cmd/GetClk.yaml -t 3
# → clk_src: 2 (EXT_10M), pps_src: 1 (EXT_PPS), clk_state: 15
```

**这一步是必须的。** `pps_src` 掉了意味着 `PPS_SEL` 没恢复成功，
此时数据照流、包照收，但折叠图会塌成噪声——详见 §5。

### 4.3 看折叠图

按 `fold_pps_usage.md` §5 的判据：开头 100 点内 `argmax(|IQ|)`。
`InitLmk` 前后应该是同一个值（本工程实测 320 MSps 恒为 26）。

注意幅度：正常约 150。如果掉到 10 左右，那不是"信号弱"，是**前 100 点里根本没有
PPS 脉冲**，只剩 ADC 噪声。

---

## 5 为什么需要恢复：PL 有一片会被复位

这是本功能最容易踩的坑，值得单独记一笔。

```
DCLKout6 (80 MHz, LMK) → pl_clk (AG17) → IBUFDS → BUFG → clk_wiz_0 (MMCM)
                                                              ↓ clk_out1
                            PPS_SEL / STREAM_CTRL / mkAXISGate8 / mkPpsWaiter … 的 s_axi_aclk
```

而：

```verilog
proc_sys_reset_0 (
    .aux_reset_in     (clk_wiz_0_locked),     // MMCM 一失锁就断言复位
    .ext_reset_in     (pl_resetn0),
    .slowest_sync_clk (clk_wiz_0_clk_out1)
);
```

LMK 重配期间 DCLKout 中断 → MMCM 失锁 → `clk_wiz_0_locked` 掉低 →
**`proc_sys_reset_0` 复位整个 `clk_wiz_0` 时钟域**，这些 AXI 从设备的寄存器全部回默认值。

受影响的就是 §1 表里前几项。其中 `PPS_SEL` 最阴：它复位后 PPS 改从板载 GPS 模块取，
而不是外部输入的 EXT_PPS —— 闸还是会开，只是开错时刻，于是：

- 包照收（看起来完全正常）
- 折叠平均后互相抵消，幅度塌到 7–15
- 全窗口找峰只找到随机噪声

**"有数据"不能证明"PPS 正确"。** 必须看折叠图和 `GetClk`。

---

## 6 实测数据（320 MSps，`sw_ver 2026-11-17 15:45:38` 之后）

| 项 | InitLmk 前 | InitLmk 后（不补发任何命令） |
|---|---|---|
| 耗时 | — | **7 s** |
| `locked` | 0xf | **0xf** |
| DSA | 27 | **27** |
| mixer | 257 MHz × 8, phase 0 | **257 MHz × 8, phase 0** |
| `clk_src` / `pps_src` | 2 / 1 | **2 / 1** |
| PPS 折叠相位 | `26,26,26,26` | **`26,26,26,26`** |
| \|IQ\| 幅度 | 148–156 | **148–155** |

`InitLmk` 前后折叠相位一致（都是 26），说明重跑 SYNC 后 DCLKout 回到了同一个确定相位。
另一条旁证：把 SYNC 的实现方式从"翻 `SYNC_POL`"换成"连续 SYSREF 边沿"时，320 的相位
变成 24（差半个 DCLKout6 周期）——**对齐方式不同则相位不同，对齐方式相同则相位复现**。

---

## 7 命令速查

```bash
# 就这一条
send_cmd -a <IP>:3000 -c cmd/InitLmk.yaml -t 60

# 之后确认（强烈建议两步都做）
send_cmd -a <IP>:3000 -c cmd/GetClk.yaml -t 3
# 然后重新 StreamStart，看折叠图
```

超时给足：正常 7 s 左右，LMK 锁超时最坏约 25 s，所以 `-t` 不要低于 40。
