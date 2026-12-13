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
# Kamailio 刚（重）启动时注册表是空的（内存模式），终端要到下一次刷新才会重新注册。最长等 45 秒。
REG=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  REG=$($DC exec -T kamailio kamcmd ul.dump 2>/dev/null | grep -c 'Contacts' || true)
  [ "${REG:-0}" -ge 2 ] && break
  sleep 3
done
if [ "${REG:-0}" -ge 2 ]; then ok "注册终端数 >= 2（当前 $REG）"; else bad "注册终端数不足（当前 ${REG:-0}），检查 ua-a / ua-b"; fi

step "分发"
# Kamailio 刚（重）启动时，dispatcher 要先探测到 FreeSWITCH 才会往它分发；这期间呼叫被直接回
# 503 No FreeSWITCH Available。最长等 40 秒。
DS=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  DS=$($DC exec -T kamailio kamcmd dispatcher.list 2>/dev/null)
  case "$DS" in *"FLAGS: A"*) break ;; esac
  sleep 2
done
DSFLAGS=$(echo "$DS" | grep FLAGS | tr -d '\t\n ')
case "$DSFLAGS" in
  FLAGS:A*) ok "dispatcher 里 FreeSWITCH 可用（$DSFLAGS）" ;;
  *) bad "dispatcher 里 FreeSWITCH 不可用（${DSFLAGS:-查不到}）：Kamailio 刚重启要等探测；或 FreeSWITCH 连 OPTIONS 都回 503（F5）" ;;
esac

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
# 场景用 sipp/uac_rr.xml（compose 挂在容器的 /sipp），不用内置的 -sn uac：内置场景的 ACK/BYE
# 不带 Route，会被 Kamailio 回 404 Not here，原因见该文件开头。
# -trace_err 把"意外收到的报文"写进容器当前目录的 <场景名>_<pid>_errors.log：谁拒绝的、什么原因，看它
SIPP_XML=/sipp/uac_rr.xml
if ! $DC exec -T ua-a test -f "$SIPP_XML" >/dev/null 2>&1; then
  bad "ua-a 里没有 $SIPP_XML（compose 新增了 sipp 目录挂载，先执行 $DC up -d）"
else
  $DC exec -T ua-a sh -c 'rm -f uac_*_errors.log' 2>/dev/null
  if $DC exec -T ua-a sipp -sf "$SIPP_XML" -m 1 -d 800 -nostdin -trace_err 172.20.0.10:5060 -s 9196 >/tmp/sipp.out 2>&1; then
    # SIPp 返回只说明 BYE 的 200 OK 到了（场景里应答按事务严格匹配）。FS 拆通道可能慢半拍，最多等 3 秒。
    LEFT=""
    for _ in 1 2 3 4 5 6; do
      LEFT=$($DC exec -T freeswitch sh -c 'fs_cli -x "show calls count"' 2>/dev/null)
      case "$LEFT" in *"0 total"*) break ;; esac
      sleep 0.5
    done
    case "$LEFT" in
      *"0 total"*) ok "9196 echo 呼叫成功（BYE 已到达 FreeSWITCH，无残留呼叫）" ;;
      *) bad "SIPp 报告成功，但 FreeSWITCH 上还有残留呼叫（$(echo "$LEFT" | tr -d '\n')）：BYE 没到达 FS" ;;
    esac
  else
    bad "9196 echo 呼叫失败（排查见 docs/01 第 8 节）"
    echo "         ---- SIPp 收到的意外报文（CSeq: 1 INVITE 是去程被拒，CSeq: 2 BYE 是回程被拒）----"
    $DC exec -T ua-a sh -c 'sed -n "1,40p" uac_*_errors.log 2>/dev/null' | sed 's/^/         /'
    tail -20 /tmp/sipp.out 2>/dev/null | sed 's/^/         /'
  fi
fi

step "汇总"
printf "  通过 %d 项，失败 %d 项\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
