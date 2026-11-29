# 指令修改操作手册

**使用方式**：下次要改指令时，直接对 AI 说一句

> 读 `~/src/syncdaq/doc/instruction_change_prompt.md`，按它做：<你要改的指令>

**不需要粘贴任何东西**，这个文件本身就是完整指令。AI 读完应能独立完成整条链路。

---

## 一、四个工程（改任何东西都必须是这四份）

| 工程 | 路径 | 采样 | 特性 |
|---|---|---|---|
| `sync_daq_100MSps_iq` | `/home/user/fpga/sync_daq_100MSps_iq` | 100 MSps / 16 bit | 无 Truncater IP |
| `sync_daq_320MSps_iq` | `/home/user/fpga/sync_daq_320MSps_iq` | 320 MSps / 16 bit | 无 Truncater IP |
| `sync_daq_640MSps_iq` | `/home/user/fpga/sync_daq_640MSps_iq` | 640 MSps / 8 bit | **有** Truncater（bit-shift 8 端口）|
| `sync_daq_100MSps_iq_8bit` | `/home/user/fpga/sync_daq_100MSps_iq_8bit` | 100 MSps / 8 bit | 无 Truncater IP |

**核心纪律**：`udp_server.c/.h`、`gpio.c/.h` 在四个工程里必须**逐字节相同**（md5 一致）。
差异只允许出现在 `config.h`（采样率等）和 PL 侧资源差异（如 Truncater 由 `xparameters.h`
里的宏自动判定，见 `gpio.h` 的 `BIT_SHIFT_BASEADDR`）。

改完必做：

```bash
for f in udp_server.c udp_server.h gpio.c gpio.h; do
  md5sum /home/user/fpga/sync_daq_*/sw/daq_sys/src/$f | awk '{print $1}' | sort -u | wc -l
done
# 每个都必须是 1（四份相同）。注意 .bak_/back_ 备份目录也会被 glob 到，用精确路径。
```

---

## 二、代码分布

| 层 | 位置 | 内容 |
|---|---|---|
| **协议** | `~/src/syncdaq/src/ctrl_msg.rs` | binrw 枚举，magic 直接映射 C struct |
| **固件** | `<工程>/sw/daq_sys/src/` | `udp_server.c/.h`（handler + struct）、`gpio.c/.h`（硬件访问） |
| **主机命令** | `~/src/syncdaq/cmd/*.yaml` | send_cmd 的 YAML |
| **dummy 服务** | `~/src/syncdaq/src/bin/dummy_server.rs` | 无板卡时的假回复 |

---

## 三、硬性约定

1. **命名对称**：`SetXxx` / `GetXxx` 配对。不要用 `Query` 前缀（历史遗留的
   `Query` 是唯一例外，新指令一律 Set/Get）。
2. **magic 规则**
   - 请求：`0x00_00_xx_xx`（旧格式）或 `0x00_xx_xx`（新格式）
   - 回复：`0xff_00_xx_xx`
   - 分配前先 `grep -n "brw(magic" src/ctrl_msg.rs` 查重，按功能分组、留间隔
   - **magic 一旦发布就不要再改**；纯改名（如 `BitShift`→`SetBitShift`）不要动 magic
3. **结构对齐**
   - 字段顺序 = 线上顺序；**u64 在前、u32 在后**
   - C struct **不要** `__attribute__((packed))`，靠字段顺序天然对齐
   - 用 `_Static_assert(sizeof(...) == N, "...")` 在编译期钉住
   - Rust 侧配一个单测钉死 `size_of` 与各字段 `offset_of`
4. **硬件访问**：固件里只用 `XGpioPs_*` 这类高层 API，不直接 `Xil_Out32` 写控制寄存器
   （读状态寄存器可以）。

---

## 四、标准流程（按顺序做，不要跳）

1. 读 `ctrl_msg.rs` 里同类指令，照其风格改
2. **协议层**：枚举变体 + `Display` + `set_msg_id`/`get_msg_id` + 单测
3. **固件层**
   - `udp_server.h`：struct 定义（+ `_Static_assert`）
   - `udp_server.c`：handler + 分发表 `case` + 串口打印
   - `gpio.c/.h`：硬件访问封装（如需）
4. **主机端**：`dummy_server.rs` 分支 + `cmd/*.yaml`
5. **四工程同步**：`cp` 后 md5 核对（见第一节）
6. **编译四工程**：各工程 `scripts/force_compile.sh` + `gen_boot.sh`
7. **测试**（见第五节）
8. **提交**（仅在用户明确说"提交"时）+ 补 Readme

### 第 6 步的陷阱

`compile.sh` / `force_compile.sh` 在**编译失败时也会打印**
`[compile] DONE; ELF = ... (exists)`，且退出码可能是 0。

**唯一可靠的确认方式**：

```bash
# 1) 看日志里有没有真错误
grep -icE "error:|build failed|undefined reference|ninja: build stopped" /tmp/build.log   # 必须是 0

# 2) 看 ELF 里有没有新加的字符串（ASCII 部分；中文会被 strings 截断）
strings <工程>/sw/daq_sys/build/daq_sys.elf | grep "你的新打印"

# 3) 看 .obj 里的符号（改库函数时尤其重要）
aarch64-none-elf-nm <工程>/sw/daq_sys/build/CMakeFiles/daq_sys.elf.dir/gpio.c.obj | grep " T "
```

---

## 五、测试要求

| 项目 | 要求 |
|---|---|
| 实机验证 | 至少 100MSps 工程跑 `jtag_run.sh` + 实际收发 |
| 读回类指令 | 写入 → 读回 → 逐字段对比 |
| **断电冷启动** | `~/pdu/reboot.sh` → 等 8 秒 → `jtag_run.sh`，**这条最容易暴露问题，必做** |
| 串口观察 | `/dev/ttyUSB1 @115200`，用 `cat` 捕获；**测完必须释放** |

串口操作规范：

```bash
stty -F /dev/ttyUSB1 115200 raw -echo
setsid nohup timeout 600 cat /dev/ttyUSB1 > /tmp/ser.log 2>&1 & echo $! > /tmp/ser.pid
# ... 测试 ...
kill $(cat /tmp/ser.pid)          # 用 pid，别用 pkill -f（会匹配到自己的 shell）
```

---

## 六、已知的坑（都是踩过的）

1. **启动路径上绝不读 PL 寄存器**
   `main()` 早期的 `Xil_In32(PL地址)` 在**断电冷启动**时会让 AXI 事务挂起，CPU 卡死，
   后续 `init_lmk04828()` 永远跑不到 —— 现象伪装成"LMK 配置失败"。
   要验证 PL 状态，请放到 app 完全起来之后（如主机侧读 `GetCmacStat` 的 `cycle_count`）。

2. **改函数体要用大括号配平定位边界**
   不要用 `s.index("return 0;")` 之类的文本搜索：函数末尾若不是 `return 0;`，
   搜索会越界，把后面几个函数一起删掉（曾因此删掉 `set_lmk_rst`/`set_lmk_sync`/
   `set_bit_shift`/`get_bit_shift`，链接报 `undefined reference`）。
   正确做法：从函数头的大括号开始数层，配平到 0 即结束，并断言范围内不含其他函数名。

3. **C 注释不能嵌套**：注释里别写 `/* ... */`，否则外层注释被提前闭合，文字变成代码。

4. **`init_rfsoc.yaml` 用 `-t 15`**
   `Sync` 要重配 RFDC，`-t 4` 会超时并报 `NotAllReplied`，看起来像板子挂了。

5. **`--snapshot-sec` 是覆盖写同一个文件**（fold_pps），要保留历史需外部 `cp`。

6. **640 工程的坑**：`fold_pps` 必须 `--sample-bits 8`（每包 4096 点而非 2048）；
   PPS 相位是 **37** 而非 100/320 的 **26**。

---

## 七、提交规范

- **不主动 commit**，等用户明确说"提交"
- commit message 要说清四件事：
  1. 改了什么（协议 / 固件 / 主机端分别列）
  2. 为什么（解决什么问题、依据是什么）
  3. 怎么验证的（实测数据、轮次）
  4. 兼容性（magic/字段是否变化、旧固件能否互通）
- 提交后补 `<工程>/Readme.txt`（该文件不在 git 里，追加即可）：
  `2026MMDD <一句话标题>：<改了什么>。<为什么>。<验证结果>。`

---

## 八、反面教材（2026-11 那次绕的弯路）

1. **判据用错**：用「幅度最大值」找 PPS，找到的是信号自身特征（523.8 ms），
   得出「PPS 漂移」的错误结论；正解是「开头 100 点内找峰值」。
2. **初始化少跑一步**：为"保护 PPS"删掉了 `SetClk`，时钟停在 GPS 域，
   而外部 PPS 走 EXT 通道，全部测试跑在错的时钟源上。
3. **验证放错位置**：把 PL 复位的验证读放在启动路径最前，断电冷启动时 AXI 挂起，
   整个 app 卡死。

**教训：先确认测量方法正确，再确认环境正确，最后才相信结论。**
