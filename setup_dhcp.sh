#!/usr/bin/env bash
#
# setup_dhcp.sh —— 给网口配 C 类子网（/24）的 .1，并在该口前台运行 udhcpd
# 用法：./setup_dhcp.sh，或 PORT=eth0 SUBNET=10.1.2 ./setup_dhcp.sh 覆盖默认值
# Ctrl-C 退出后网口地址保留，只清理临时配置；非 root 自动用 sudo

set -euo pipefail

# ===== 1. 参数（可用环境变量覆盖）=====

PORT=${PORT:-eth1}
SUBNET=${SUBNET:-192.168.30}   # 192.168.30 / 192.168.30.0 / 192.168.30.37 均可，取前三段

# ===== 2. 固定参数 =====

LOCAL_HOST=1
POOL_START=100
POOL_END=150
LEASE_SEC=3600
TMP_PREFIX=/tmp/setup_dhcp

say() { echo "[$(date '+%T')] $*"; }
die() { say "错误：$*" >&2; exit 1; }

# ===== 3. 参数校验 =====

# 网口先查：环境变量或脚本默认值给出的 PORT 都要存在，后面所有操作都依赖它
[ -e "/sys/class/net/$PORT" ] \
    || die "网口 $PORT 不存在（现有：$(ls /sys/class/net | tr '\n' ' ')）"

# 子网校验与归一化
[ -n "$SUBNET" ] || die "SUBNET 为空"
[[ "$SUBNET" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(\.([0-9]{1,3}))?$ ]] \
    || die "SUBNET 格式不对（如 192.168.30 或 192.168.30.0），当前：$SUBNET"
octets=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}")
[ -z "${BASH_REMATCH[5]}" ] || octets+=("${BASH_REMATCH[5]}")
for i in "${!octets[@]}"; do
    octets[$i]=$((10#${octets[$i]}))
    [ "${octets[$i]}" -le 255 ] \
        || die "SUBNET 第 $((i + 1)) 段超过 255：${octets[$i]}"
done
first=$((10#${octets[0]}))
[ "$first" -ne 0 ] || die "第一段为 0，是保留地址"
[ "$first" -ne 127 ] || die "第一段为 127，是回环地址"
[ "$first" -lt 224 ] || die "第一段 >= 224，是组播/保留地址"

PREFIX="${octets[0]}.${octets[1]}.${octets[2]}"
LOCAL_IP="${PREFIX}.${LOCAL_HOST}"
POOL_BEGIN="${PREFIX}.${POOL_START}"
POOL_LAST="${PREFIX}.${POOL_END}"
LEASE_FILE="${TMP_PREFIX}.${PREFIX}.leases"
PIDFILE="${TMP_PREFIX}.${PREFIX}.pid"

# ===== 4. 环境检查 =====

command -v udhcpd >/dev/null || die "找不到 udhcpd"
command -v ip >/dev/null || die "找不到 ip 命令"

if [ "$(id -u)" -eq 0 ]; then SUDO=(); else SUDO=(sudo); fi

if pgrep -x udhcpd >/dev/null 2>&1; then
    die "已有 udhcpd 在运行（pid: $(pgrep -x udhcpd | tr '\n' ' ')），先手动停掉"
fi
if command -v ss >/dev/null 2>&1; then
    # 只有「未绑定设备」或「绑定到同一个口」的占用才真冲突；
    # 绑在别的设备上（如 libvirt 的 virbr0）与 $PORT 不冲突，可共存
    port67=$(ss -ulnH 'sport = :67' 2>/dev/null || true)
    while read -r st rq sq laddr peer; do
        [ -n "$laddr" ] || continue
        case "$laddr" in
            *"%$PORT":*) die "UDP 67 已被 $PORT 上的服务占用（$laddr），先停掉它" ;;
            *%*)         say "提示：UDP 67 被其它设备占用（$laddr），与 $PORT 不冲突，继续" ;;
            *)           die "UDP 67 已被占用（$laddr，未绑定设备），先停掉占用它的服务" ;;
        esac
    done <<< "$port67"
fi

if [ "$(cat "/sys/class/net/$PORT/carrier" 2>/dev/null || echo 0)" = "0" ]; then
    say "警告：$PORT 无 carrier，udhcpd 仍会起但没有客户端"
fi

# ===== 5. 配置网口 =====

# 只公告 1000baseT/Full：USB 网卡（r8152）抖动时会退到 10M Half，DHCP 包全丢
if command -v ethtool >/dev/null 2>&1; then
    "${SUDO[@]}" ethtool -s "$PORT" autoneg on advertise 0x020 2>/dev/null \
        || say "警告：$PORT 速率公告设置失败，保持默认"
fi

say "清空 $PORT 上的 IPv4 地址"
"${SUDO[@]}" ip -4 addr flush dev "$PORT"
say "配置 $LOCAL_IP/24 到 $PORT"
"${SUDO[@]}" ip addr add "$LOCAL_IP/24" dev "$PORT"
"${SUDO[@]}" ip link set "$PORT" up
"${SUDO[@]}" ip -4 -brief addr show "$PORT"

# ===== 6. 生成 udhcpd 配置 =====

CONF=$(mktemp "${TMP_PREFIX}.XXXXXX.conf")
trap 'rm -f "$CONF"' EXIT

cat > "$CONF" <<EOF
start $POOL_BEGIN
end $POOL_LAST
interface $PORT
opt lease $LEASE_SEC
lease_file $LEASE_FILE
pidfile $PIDFILE
EOF

# udhcpd 以 root 运行，租约文件不存在也能自己建；这里只尽力预建，失败不致命
touch "$LEASE_FILE" 2>/dev/null || true

say "udhcpd 配置（$CONF）："
sed 's/^/    /' "$CONF"

# ===== 7. 前台运行 =====

say "启动 udhcpd：$PORT 上 $POOL_BEGIN–$POOL_LAST，租期 ${LEASE_SEC}s，Ctrl-C 结束"
rc=0
"${SUDO[@]}" udhcpd -f "$CONF" || rc=$?
[ "$rc" -eq 0 ] || say "udhcpd 退出，rc=$rc"
say "$PORT 仍保留 $LOCAL_IP/24；清理：sudo ip -4 addr flush dev $PORT"
