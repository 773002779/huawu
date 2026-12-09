#!/usr/bin/env bash
# ============================================================================
# 8 类故障的开关脚本
#
#   ./faults/fault.sh f1 on      构造故障
#   ./faults/fault.sh f1 off     恢复
#   ./faults/fault.sh all off    全部恢复（force-recreate 相关容器）
#   ./faults/fault.sh status     查看当前残留的注入点
#
# 约定：f3/f4/f5/f7/f8 会改动容器内配置文件，off 用 force-recreate 回到镜像原始状态；
#       f1/f2/f6 是 iptables，off 删除规则。
# ============================================================================
set -euo pipefail

cd "$(dirname "$0")/.."

if docker compose version >/dev/null 2>&1; then
  DC="docker compose"
else
  DC="docker-compose"
fi

if [ -f .env ]; then set -a; . ./.env; set +a; fi
FS_CONF="${FS_CONF:-/usr/local/freeswitch/conf}"
KAM_CFG="/etc/kamailio/kamailio.cfg"

kam() { $DC exec -T kamailio "$@"; }
fs()  { $DC exec -T freeswitch "$@"; }
nat() { $DC exec -T natsim "$@"; }

fscli() {
  $DC exec -T freeswitch sh -c \
    "if command -v fs_cli >/dev/null 2>&1; then fs_cli -x '$1'; else /usr/local/freeswitch/bin/fs_cli -x '$1'; fi"
}

require_up() {
  if ! $DC ps --services --filter status=running | grep -qx "$1"; then
    echo "!! 服务 $1 未运行，先执行 docker compose up -d" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------- F1 单通
f1_on() {
  require_up natsim
  nat iptables -I FORWARD 1 -s 172.20.0.30 -d 172.21.0.3 -p udp ! --dport 5060 -j DROP
  echo "F1 已注入：RTPengine -> 172.21.0.3 的 RTP 被丢弃（B 侧听不到声音）"
}
f1_off() {
  nat iptables -D FORWARD -s 172.20.0.30 -d 172.21.0.3 -p udp ! --dport 5060 -j DROP 2>/dev/null || true
  echo "F1 已恢复"
}

# ---------------------------------------------------------------- F2 30 秒断线
f2_on() {
  require_up kamailio
  kam iptables -I INPUT 1 -s 172.20.0.101 -p udp --dport 5060 \
      -m string --string "ACK sip:" --algo bm -j DROP
  echo "F2 已注入：终端 A 的 ACK 被丢弃，等待约 32 秒观察断线"
}
f2_off() {
  kam iptables -D INPUT -s 172.20.0.101 -p udp --dport 5060 \
      -m string --string "ACK sip:" --algo bm -j DROP 2>/dev/null || true
  echo "F2 已恢复"
}

# ---------------------------------------------------------------- F3 488
f3_on() {
  require_up kamailio
  kam sed -i 's|^[[:space:]]*#FAULT_F3# ||' "$KAM_CFG"
  $DC restart kamailio >/dev/null
  echo "F3 已注入：所有编解码被剥离，呼叫应收到 488 Not Acceptable Here"
}
f3_off() {
  $DC up -d --force-recreate --no-deps kamailio >/dev/null
  echo "F3 已恢复"
}

# ---------------------------------------------------------------- F4 DTMF
f4_on() {
  require_up freeswitch
  fs sed -i 's/name="dtmf-type" value="[^"]*"/name="dtmf-type" value="info"/' \
     "$FS_CONF/sip_profiles/internal.xml"
  if ! fs grep -q 'name="dtmf-type"' "$FS_CONF/sip_profiles/internal.xml"; then
    fs sed -i 's|</settings>|<param name="dtmf-type" value="info"/></settings>|' \
       "$FS_CONF/sip_profiles/internal.xml"
  fi
  fscli "reloadxml" >/dev/null
  fscli "sofia profile internal restart" >/dev/null
  echo "F4 已注入：FS 只认 SIP INFO，RFC2833 按键将被忽略"
}
f4_off() {
  $DC up -d --force-recreate --no-deps freeswitch >/dev/null
  echo "F4 已恢复"
}

# ---------------------------------------------------------------- F5 503
f5_on() {
  require_up freeswitch
  fs sed -i 's/name="max-sessions" value="[0-9]*"/name="max-sessions" value="2"/' \
     "$FS_CONF/autoload_configs/switch.conf.xml"
  if ! fs grep -q 'name="max-sessions"' "$FS_CONF/autoload_configs/switch.conf.xml"; then
    fs sed -i 's|</settings>|<param name="max-sessions" value="2"/></settings>|' \
       "$FS_CONF/autoload_configs/switch.conf.xml"
  fi
  $DC restart freeswitch >/dev/null
  echo "F5 已注入：FS 最多 2 个 leg（=1 通呼叫），第二通应收到 503"
}
f5_off() {
  $DC up -d --force-recreate --no-deps freeswitch >/dev/null
  echo "F5 已恢复"
}

# ---------------------------------------------------------------- F6 NAT 老化
f6_on() {
  require_up natsim
  $DC exec -d natsim sh -c \
    'sleep 15; iptables -I FORWARD 1 -s 172.20.0.30 -d 172.21.0.3 -p udp ! --dport 5060 -j DROP'
  echo "F6 已注入：15 秒后 B 侧入向 RTP 永久丢弃，模拟 NAT 表项失效"
}
f6_off() {
  nat iptables -D FORWARD -s 172.20.0.30 -d 172.21.0.3 -p udp ! --dport 5060 -j DROP 2>/dev/null || true
  echo "F6 已恢复"
}

# ---------------------------------------------------------------- F7 注册掉线
f7_on() {
  require_up kamailio
  kam sed -i 's/modparam("registrar", "max_expires", 3600)/modparam("registrar", "max_expires", 30)/' "$KAM_CFG"
  $DC restart kamailio >/dev/null
  sleep 6
  kam iptables -I INPUT 1 -p udp --dport 5060 \
      -m string --string "REGISTER sip:" --algo bm -j DROP
  echo "F7 已注入：注册有效期 30 秒 + 续注册被丢弃，30 秒后呼叫应 404"
}
f7_off() {
  $DC up -d --force-recreate --no-deps kamailio >/dev/null
  echo "F7 已恢复"
}

# ---------------------------------------------------------------- F8 证书过期
f8_on() {
  require_up kamailio
  $DC exec -T kamailio sh -c '
    cd /etc/kamailio/tls
    cp -n kamailio.crt kamailio.crt.orig 2>/dev/null || true
    cp -n kamailio.key kamailio.key.orig 2>/dev/null || true
    faketime "2020-01-01 00:00:00" openssl req -x509 -newkey rsa:2048 -nodes -sha256 \
      -days 30 -keyout expired.key -out expired.crt \
      -subj "/CN=lab.local" \
      -addext "subjectAltName=IP:172.20.0.10,DNS:lab.local"
    cp expired.crt kamailio.crt
    cp expired.key kamailio.key
  '
  $DC restart kamailio >/dev/null
  echo "F8 已注入：TLS 证书有效期落在 2020 年，客户端应握手失败"
}
f8_off() {
  $DC up -d --force-recreate --no-deps kamailio >/dev/null
  echo "F8 已恢复"
}

# ---------------------------------------------------------------- 汇总
revert_all() {
  $DC up -d --force-recreate --no-deps kamailio freeswitch natsim >/dev/null
  echo "全部故障已恢复（kamailio / freeswitch / natsim 已重建）"
}

status() {
  echo "== natsim FORWARD =="
  nat iptables -S FORWARD 2>/dev/null || true
  echo
  echo "== kamailio INPUT =="
  kam iptables -S INPUT 2>/dev/null || true
  echo
  echo "== F3 编解码剥离 =="
  if kam grep -q '#FAULT_F3#' "$KAM_CFG" 2>/dev/null; then
    echo "(未启用)"
  else
    kam grep -n 'sdp_remove_codecs_by_name' "$KAM_CFG" 2>/dev/null || echo "(未启用)"
  fi
  echo
  echo "== F7 注册有效期 =="
  kam grep -n 'max_expires' "$KAM_CFG" 2>/dev/null || true
  echo
  echo "== F4 dtmf-type =="
  fs grep -n 'dtmf-type' "$FS_CONF/sip_profiles/internal.xml" 2>/dev/null | head -3 || true
  echo
  echo "== F5 max-sessions =="
  fs grep -n 'max-sessions' "$FS_CONF/autoload_configs/switch.conf.xml" 2>/dev/null || true
}

usage() {
  cat <<'EOF'
用法：
  ./faults/fault.sh <f1..f8> <on|off>
  ./faults/fault.sh all off
  ./faults/fault.sh status

故障索引：
  f1 单通（RTP 单向丢弃）          f5 中继/会话满 503
  f2 ACK 丢失导致 30 秒断线        f6 NAT 表项老化导致中途单通
  f3 488 编解码不匹配              f7 注册过期掉线
  f4 DTMF 方式不匹配               f8 TLS 证书过期
EOF
}

[ $# -ge 1 ] || { usage; exit 1; }

case "$1" in
  f1|f2|f3|f4|f5|f6|f7|f8)
    [ $# -eq 2 ] || { usage; exit 1; }
    case "$2" in
      on)  "${1}_on"  ;;
      off) "${1}_off" ;;
      *)   usage; exit 1 ;;
    esac
    ;;
  all)
    [ "${2:-}" = "off" ] || { usage; exit 1; }
    revert_all
    ;;
  status) status ;;
  *) usage; exit 1 ;;
esac
