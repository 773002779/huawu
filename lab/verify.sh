#!/usr/bin/env bash
# 环境验收：逐项检查，最后给出通过/失败汇总
set -uo pipefail
cd "$(dirname "$0")"

if docker compose version >/dev/null 2>&1; then DC="docker compose"; else DC="docker-compose"; fi

PASS=0; FAIL=0
ok()   { printf "  [OK]   %s\n" "$1"; PASS=$((PASS+1)); }
bad()  { printf "  [FAIL] %s\n" "$1"; FAIL=$((FAIL+1)); }
step() { printf "\n== %s ==\n" "$1"; }

step "容器状态"
$DC ps --format 'table {{.Service}}\t{{.Status}}' || true
for svc in kamailio freeswitch rtpengine ua-a ua-b natsim; do
  if $DC ps --services --filter status=running | grep -qx "$svc"; then ok "$svc 运行中"; else bad "$svc 未运行"; fi
done

step "Kamailio"
if $DC exec -T kamailio kamcmd core.version >/dev/null 2>&1; then ok "kamcmd 可用"; else bad "kamcmd 不可用"; fi

step "注册"
REG=$($DC exec -T kamailio kamcmd ul.dump 2>/dev/null | grep -c 'Contacts' || true)
if [ "${REG:-0}" -ge 2 ]; then ok "注册终端数 >= 2（当前 $REG）"; else bad "注册终端数不足（当前 ${REG:-0}），检查 ua-a / ua-b"; fi

step "FreeSWITCH"
if $DC exec -T freeswitch sh -c 'command -v fs_cli >/dev/null 2>&1 || test -x /usr/local/freeswitch/bin/fs_cli'; then
  ok "fs_cli 存在"
else
  bad "fs_cli 不存在（镜像不对？）"
fi
CALLS=$($DC exec -T freeswitch sh -c 'if command -v fs_cli >/dev/null 2>&1; then fs_cli -x "show calls count"; else /usr/local/freeswitch/bin/fs_cli -x "show calls count"; fi' 2>/dev/null || true)
if [ -n "$CALLS" ]; then ok "ESL 可查询（show calls count 有输出）"; else bad "ESL 查询失败"; fi

step "RTPengine"
if $DC exec -T rtpengine rtpengine-ctl list numsessions >/dev/null 2>&1; then
  ok "rtpengine-ctl 可用"
else
  bad "rtpengine-ctl 不可用"
fi

step "端到端呼叫（SIPp 打 9196 echo，经 Kamailio -> FreeSWITCH）"
# -trace_err 把"意外收到的报文"写进容器当前目录的 uac_<pid>_errors.log：呼叫被谁拒绝、什么原因，就看它
$DC exec -T ua-a sh -c 'rm -f uac_*_errors.log' 2>/dev/null
if $DC exec -T ua-a sipp -sn uac -m 1 -d 800 -nostdin -trace_err 172.20.0.10:5060 -s 9196 >/tmp/sipp.out 2>&1; then
  ok "9196 echo 呼叫成功"
else
  bad "9196 echo 呼叫失败，看 /tmp/sipp.out 或 docs/01 的排错章节"
  echo "         ---- SIPp 收到的意外报文（谁拒绝的、什么原因）----"
  $DC exec -T ua-a sh -c 'sed -n "1,40p" uac_*_errors.log 2>/dev/null' | sed 's/^/         /'
  tail -20 /tmp/sipp.out 2>/dev/null | sed 's/^/         /'
fi

step "汇总"
printf "  通过 %d 项，失败 %d 项\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
