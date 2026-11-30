#!/usr/bin/env bash
# 单轮 PPS 相位测试：PDU reboot → 等板卡 → init(带重试) → StreamStart → 采样
#
# 用法: ./run_round.sh <轮次号> [采样次数] [采样间隔秒]
#
# 两个坑已经写进流程：
#  1. "能 Query" != "能接 init"。QueryReply 的 locked:0xf 是 GT lane lock，
#     与 LMK 是否锁好无关；冷启动后 LMK 没锁好时发 SetClk 会超时，而 send_cmd
#     一遇 NotAllReplied 就中止后续命令，于是 8 条 XGbeCfgSingle 全被跳过，
#     100G 口没装订，看不到任何数据。所以 init 必须带重试 + 校验 GetClk。
#  2. 首包（seq=0，即 PPS 边沿）丢了的话，fold_pps 的 i_abs 零点就不是 PPS 边沿，
#     相位无意义。所以 StreamStart 之后必须确认 seq=0 真的到了（首轮靠累加包数判断）。
set -u
R=${1:?round number}
TAG=${TAG:-r}   # 轮次标签前缀，用来把不同固件版本的数据分开（如 TAG=r320_）
INIT=${INIT:-init_rfsoc.yaml}   # 初始化用的 yaml（640 要换 init_rfsoc_640.yaml，含 SetDSA/SetBitShift）
NS=${2:-6}
GAP=${3:-20}
cd /home/user/src/syncdaq || exit 1
say() { echo "[$(date '+%T')] $*"; }

# ---- 1. 断电重启 ----
say "R$R reboot"
( cd ~/pdu && ./reboot.sh ) >/dev/null 2>&1 || { say "PDU FAIL"; exit 1; }

# ---- 2. 等板卡回 Query ----
t0=$(date +%s); up=0; CTRL_IP=
while [ $(( $(date +%s) - t0 )) -lt 180 ]; do
  for ip in 192.168.20.165 172.20.2.167; do
    ping -c1 -W1 $ip >/dev/null 2>&1 || continue
    out=$(timeout 6 ./target/release/send_cmd -a "$ip":3000 -c cmd/Query.yaml -t 2 2>&1)
    if echo "$out" | grep -q "locked: 0xf"; then
      up=1; CTRL_IP=$ip; say "board up via $ip +$(( $(date +%s) - t0 ))s"; break
    fi
  done
  [ "$up" -eq 1 ] && break
  sleep 2
done
[ "$up" -eq 1 ] || { say "BOARD NEVER UP"; exit 1; }

# ---- 3. init，重试直到 GetClk 显示外部时钟 + 外部 PPS ----
init_ok=0
for a in 1 2 3; do
  out=$(timeout 60 ./target/release/send_cmd -a "$CTRL_IP":3000 -c "$INIT" -t 15 2>&1)
  clk=$(timeout 10 ./target/release/send_cmd -a "$CTRL_IP":3000 -c cmd/GetClk.yaml -t 3 2>&1)
  if echo "$out" | grep -q "all replied" \
     && echo "$clk" | grep -q "clk_src: 2" \
     && echo "$clk" | grep -q "pps_src: 1"; then
    init_ok=1; say "init ok (attempt $a)"; break
  fi
  say "init attempt $a not clean (replies: $(echo "$out" | grep -c 'Reply')), retry in 8s"
  sleep 8
done
[ "$init_ok" -eq 1 ] || { say "INIT FAILED 3x"; exit 1; }

# ---- 4. 开流 ----
seq_before=$(grep -c "收到 seq=0" /tmp/fold_0.log)
timeout 10 ./target/release/send_cmd -a "$CTRL_IP":3000 -c cmd/StreamStart.yaml -t 3 2>&1 \
  | grep -c StreamStartReply >/dev/null
say "StreamStart sent"

# ---- 5. 硬验证：seq=0 到了，或者（首轮）确实在收包 ----
# 不能固定 sleep 5：fold_pps 恰好每 5 秒打一行统计，卡在边界上会读到 acc=0 而误判。
# 改成轮询，最多等 18 s。
for w in 1 2 3 4 5 6; do
  sleep 3
  seq_after=$(grep -c "收到 seq=0" /tmp/fold_0.log)
  acc=$(grep -o "累加 [0-9]* 包" /tmp/fold_0.log | tail -1 | grep -o "[0-9]*")
  [ "$seq_after" -gt "$seq_before" ] && break
  { [ "$seq_after" -eq 0 ] && [ "${acc:-0}" -gt 1000 ]; } && break
done
if [ "$seq_after" -gt "$seq_before" ]; then
  say "seq=0 seen ($seq_before -> $seq_after), acc=$acc"
elif [ "$seq_after" -eq 0 ] && [ "${acc:-0}" -gt 1000 ]; then
  say "first round: first packet was seq=0 (acc=$acc)"
else
  say "NO seq=0 AND no fresh data (seq $seq_before->$seq_after, acc=$acc) -> round invalid"
  exit 2
fi

# ---- 6. 采样；任何一次跟本轮基准不同就立刻停（判据：严格相等）----
ref=""
for i in $(seq 1 "$NS"); do
  out=$(./pps_check.py --label "${TAG}${R}_s$i" 2>&1 | tail -1)
  echo "$out"
  p=$(echo "$out" | grep -o 'peaks=\[[^]]*\]')
  if [ -z "$ref" ]; then
    ref="$p"
  elif [ "$p" != "$ref" ]; then
    say "PHASE MISMATCH in R$R: $ref -> $p"
    exit 3
  fi
  [ "$i" -lt "$NS" ] && sleep "$GAP"
done
say "R$R done  peaks=$ref"
