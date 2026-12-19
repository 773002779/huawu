# 03 · 工具链使用方法

## 0. 工具装在哪

| 工具 | 位置 | 用途 |
|---|---|---|
| sngrep | kamailio 容器 | 终端里看呼叫流、按 Call-ID 过滤 |
| tcpdump | kamailio / rtpengine / ua / natsim | 抓包、环形缓冲 |
| tshark | kamailio 容器 | 无界面提取时间线、统计 |
| Wireshark | Windows 宿主机 | 图形化读包、听 RTP、画流程图 |
| baresip | ua-a / ua-b | 模拟终端，发/收媒体、发 DTMF |
| SIPp（包名 sip-tester，Debian 12 里是 3.6.1） | ua 容器 | 压测、造单条呼叫 |
| kamcmd | kamailio 容器 | 查注册、事务、分发状态 |
| fs_cli | freeswitch 容器 | 查通道、抓 SIP trace、改日志级别 |
| rtpengine-ctl | rtpengine 容器 | 查媒体会话 |
| openssl | kamailio 容器 / Windows Git Bash | 验 TLS 证书 |

原则：**能在容器里抓就在容器里抓**，因为容器只看到自己网卡的流量，天然做了"分段"。

---

## 1. sngrep：排障第一入口

实时看当前所有呼叫：

```bash
docker compose exec -it kamailio sngrep -d eth0
```

只看有对话的报文（过滤掉 OPTIONS/REGISTER 噪音）：

```bash
docker compose exec -it kamailio sngrep -d eth0 -c
```

边看边落盘，事后还能用 Wireshark 复盘：

```bash
docker compose exec -it kamailio sngrep -d eth0 -O /tmp/live.pcap
```

读一个已有 pcap：

```bash
docker compose cp kamailio:/tmp/live.pcap ./data/live.pcap
docker compose exec -it kamailio sngrep -I /tmp/live.pcap
```

界面里最常用的动作：

| 动作 | 说明 |
|---|---|
| 方向键 + `Enter` | 打开一条对话，看完整报文 |
| `F7` | 输入过滤表达式，例如 `call-id`、`ip 172.21.0.3`、`port 5060` |
| `Tab` | 在呼叫列表 / 报文详情 / 原始报文之间切换 |
| `q` / `Esc` | 返回上一层 |

看一条呼叫先看三件事：**状态码序列、SDP、谁先发 BYE**。

---

## 2. tcpdump：留证据

在某一跳抓 5060 + 媒体端口，限包数，避免把容器磁盘写满：

```bash
docker compose exec -T kamailio \
  tcpdump -i any -s0 -w /tmp/call.pcap \
  '(udp port 5060 or udp portrange 30000-30100)' -c 5000
```

按时间轮转（长时间观察用）：

```bash
docker compose exec -T kamailio \
  tcpdump -i any -s0 -w /tmp/sip_%Y%m%d_%H%M.pcap -G 300 -C 50 -W 12 \
  'udp port 5060'
```

`-G` 按秒轮转、`-C` 按 MB 轮转、`-W` 保留文件数。生产上这三个参数是硬要求。

抓完拉回宿主机：

```bash
docker compose cp kamailio:/tmp/call.pcap ./data/call.pcap
```

常用过滤：

```bash
'udp port 5060'                          # 只看信令
'udp portrange 30000-30100'              # 只看媒体
'host 172.21.0.3 and udp'                # 只看 NAT 后的终端
'udp and not port 5060 and not port 8021' # 排除信令和 ESL
```

---

## 3. tshark：不出图形界面也能出结论

一条呼叫的完整时间线：

```bash
tshark -r data/call.pcap -Y 'sip' \
  -T fields -e frame.time_relative -e ip.src -e ip.dst \
  -e sip.CSeq.method -e sip.Status-Code -e sip.Call-ID \
  | sort -n
```

SIP 统计（响应码分布、重传）：

```bash
tshark -r data/call.pcap -q -z sip,stat
```

RTP 流统计（判断单向/丢包最直接）：

```bash
tshark -r data/call.pcap -q -o "rtp.heuristic_rtp:TRUE" -z rtp,streams
```

> 只含媒体包（无 SIP/SDP）的 pcap，RTP 不会被自动解码成 RTP（显示为 `data`），
> `rtp,streams` 会是空的。要么加 `-o "rtp.heuristic_rtp:TRUE"`，要么抓包时连 5060 一起抓，
> 有 SDP 上下文 Wireshark 才自动识别。

只看某个 Call-ID：

```bash
tshark -r data/call.pcap -Y 'sip.Call-ID == "abc123@172.20.0.101"' -V
```

只看 INVITE / 200 / ACK / BYE：

```bash
tshark -r data/call.pcap \
  -Y 'sip.CSeq.method == "INVITE" or sip.CSeq.method == "ACK" or sip.CSeq.method == "BYE" or sip.Status-Code == 200' \
  -T fields -e frame.number -e frame.time_relative -e ip.src -e ip.dst -e sip.CSeq.method -e sip.Status-Code
```

---

## 4. Wireshark（宿主机）

把 pcap 拉到 `data/` 后直接双击打开。

三个必会入口：

| 菜单 | 用途 |
|---|---|
| Telephony → VoIP Calls | 列出所有呼叫，选中后点 **Flow Graph** 看时序 |
| Statistics → Flow Graph | 任意协议流的时序图，排查"谁先断"最快 |
| Telephony → RTP → Show All Streams | 每条 RTP 流的包数、丢包、抖动；选中可 **Play Streams** 听声音 |

读 SDP 时重点看：

- `c=IN IP4 ...` 是不是私网/不可达地址
- `m=audio <port> RTP/AVP ...` 端口是否为 0
- `a=rtpmap` 两边有没有交集
- `a=sendrecv / sendonly / recvonly / inactive`
- `a=rtcp:` 与实际 RTCP 端口是否一致

---

## 5. baresip：把终端变成可控实验对象

进入：

```bash
docker attach $(docker compose ps -q ua-a)
```

| 命令 | 作用 |
|---|---|
| `/dial 1002` | 呼叫 |
| `/accept` | 接听 |
| `/hangup` | 挂断 |
| 数字键、`*`、`#`；`/sndcode 123` | 通话中发 DTMF（1.0.0 没有 `/dtmf` 命令） |
| `/ausrc ausine` | 用内置 1 kHz 音源（默认） |
| `/reginfo` | 看注册状态 |
| `/quit` | 退出（容器自动重启） |

退出 attach 但保留进程：`Ctrl-P` `Ctrl-Q`。

---

## 6. SIPp：单条呼叫和压测

一条经 Kamailio 到 FreeSWITCH echo 的呼叫：

```bash
docker compose exec -T ua-a sipp -sf /sipp/uac_rr.xml -m 1 -d 800 -nostdin \
  172.20.0.10:5060 -s 9196
```

直接压 FreeSWITCH（绕过 Kamailio，测媒体/会话上限）：

```bash
docker compose exec -T ua-a sipp -sn uac -r 20 -m 200 -l 50 -d 5000 \
  172.20.0.20:5060 -s 9196
```

参数含义：

| 参数 | 含义 |
|---|---|
| `-sf <xml>` | 用自己的场景文件（`lab/sipp/uac_rr.xml`，挂在容器的 `/sipp`） |
| `-sn uac` | 用内置 UAC 场景 |
| `-r 20` | 每秒 20 通（CPS） |
| `-m 200` | 总共 200 通 |
| `-l 50` | 最大并发 50 |
| `-d 5000` | 接通后保持 5 秒 |
| `-s 9196` | 被叫号码 |
| `-trace_msg` / `-trace_err` | 输出报文 / 错误，压测排查时加 |

经过 Kamailio 的呼叫要用 `sipp/uac_rr.xml`，不能用内置的 `-sn uac`：内置场景发 ACK/BYE 时不带 Route，
Request-URI 也不换成 FreeSWITCH 的 Contact，这两条请求会被 Kamailio 回 `404 Not here`（INVITE 本身是通的）。
直连 FreeSWITCH、中间没有代理时，内置场景才能用。

注意：Kamailio 侧关了鉴权，所以 SIPp 不用带鉴权就能打通；生产压测必须带鉴权，别拿这套参数直接打真实环境。

还有一点容易踩坑：**SIPp 默认不发 RTP**。它的 `-mp`（默认 6000）是给 `-rtp_echo` 用的——只把收到的 RTP 原样回给发送方，不加这个参数就只有信令。
所以 `verify.sh` 的 9196 呼叫只验证信令链路，这种呼叫里抓不到媒体包是正常的。
要观察媒体（RTP 双向包数、`rtp,streams`）必须用两个 baresip 终端真实互拨（docs/01 第 6 节）。

---

## 7. kamcmd：Kamailio 内部状态

```bash
docker compose exec -T kamailio kamcmd core.version
docker compose exec -T kamailio kamcmd core.ps
docker compose exec -T kamailio kamcmd core.shm
docker compose exec -T kamailio kamcmd ul.dump            # 注册表
docker compose exec -T kamailio kamcmd tm.stats           # 事务统计（重传/超时）
docker compose exec -T kamailio kamcmd sl.stats           # 无状态响应码统计
docker compose exec -T kamailio kamcmd dispatcher.list    # 后端 FS 状态
```

`ul.dump` 输出很长，数注册数：

```bash
docker compose exec -T kamailio kamcmd ul.dump | grep -c Contacts
```

---

## 8. fs_cli：FreeSWITCH 内部状态

```bash
docker compose exec -T freeswitch sh -c 'fs_cli -x "show channels"'
docker compose exec -T freeswitch sh -c 'fs_cli -x "show calls count"'
docker compose exec -T freeswitch sh -c 'fs_cli -x "sofia status"'
docker compose exec -T freeswitch sh -c 'fs_cli -x "sofia status profile internal reg"'
docker compose exec -T freeswitch sh -c 'fs_cli -x "uuid_dump <uuid>"'
```

排障时最有用的两个动作——但注意**这个 FS 镜像往 `docker logs` 只写 WARNING 及以上**，
`fs_cli -x "..."` 单条命令也只返回命令自己的输出；要看 INFO/NOTICE 级的运行日志和
SIP trace，必须开一个**常驻的 ESL 会话**，在里面调日志级别和 siptrace，输出会持续
打在这个会话的终端上：

```bash
# 开 ESL 会话（-i 保持交互；把输出存文件就把 stdin 喂进去）
( printf '/log 7\nsofia global siptrace on\n'; sleep 60 ) \
  | docker compose exec -T freeswitch fs_cli > /tmp/fs.log 2>&1
# 用完改回去
docker compose exec -T freeswitch sh -c 'fs_cli -x "fsctl loglevel warn"'  # 或直接断开会话
```

`/log 7` 是 console 命令，参数顺序和 `fsctl loglevel` 的坑不一样；**不要**在脚本里用
`fs_cli -x "fsctl loglevel debug"` 单独调级别——镜像里这个命令对运行日志的生效路径
不可靠，且 docker logs 的输出级别不受它控制（那是日志驱动/进程启动时的重定向决定的）。

改完拨号方案/ACL 后：

```bash
docker compose exec -T freeswitch sh -c 'fs_cli -x "reloadxml"'
```

> 如果你的镜像里 `fs_cli` 不在 PATH，用 `/usr/local/freeswitch/bin/fs_cli`。

---

## 9. rtpengine-ctl：媒体会话

```bash
docker compose exec -T rtpengine rtpengine-ctl list numsessions
docker compose exec -T rtpengine rtpengine-ctl list sessions
```

`list sessions` 会给出每条媒体会话的 call-id、两个方向的地址/端口、包数。判断：

- 只有一条半会话 → 媒体没建立完整
- 某方向包数不增长 → 单向
- 会话残留不消失 → BYE 没有正确透传

---

## 10. 网络与证书

```bash
# 容器内网卡和路由（看 natsim 是否真的是默认网关）
docker compose exec -T ua-b ip -br a
docker compose exec -T ua-b ip route

# 端口监听
docker compose exec -T kamailio ss -lunp

# NAT 表项
docker compose exec -T natsim conntrack -L -p udp

# DNS SRV（生产排查"呼叫建立慢"必用）
dig +short SRV _sip._udp.example.com
dig +short NAPTR example.com

# TLS 证书
openssl s_client -connect 127.0.0.1:5061 -servername lab.local </dev/null 2>&1 \
  | grep -E "Verify return code|notAfter|subject="
```

---

## 11. 七步读一条呼叫（固定动作）

拿到一个 Call-ID 后，不要东看西看，按顺序走：

1. **拉全链路**：在 kamailio 和 rtpengine 各抓一段，按 `Call-ID` 过滤。
2. **排时间线**：`tshark -e frame.time_relative -e ip.src -e ip.dst -e sip.CSeq.method -e sip.Status-Code`。
3. **看状态码序列**：`100 → 180 → 200 → ACK → BYE` 缺哪一步？4xx/5xx 是谁回的？
4. **看谁先挂**：第一个 `BYE`/`CANCEL` 的方向，基本决定责任边界。
5. **看 SDP**：`c=`、`m=` 端口、`a=rtpmap` 交集、方向属性。
6. **看媒体**：`tshark -z rtp,streams`，双向包数、SSRC、丢包。
7. **对齐日志**：FS `uuid_dump`、Kamailio `ul.dump`/`tm.stats`。

七步走完还定位不到，才需要加日志或改配置——这时你已经知道该在哪一层加。

---

## 12. 生产环境使用纪律

1. **抓包三限**：限端口、限文件大小（环形）、限时长；先看磁盘余量。
2. **时间同步**：所有节点 NTP 对齐，否则多段抓包的时间轴对不上，Call-ID 也对不齐。
3. **先取证再动手**：改配置前把 pcap、`uuid_dump`、关键日志存一份。
4. **一次只改一个变量**，并记录回滚点。
5. **隐私合规**：号码、IP、SDP、录音都是个人信息；抓包要审批、脱敏、限期删除。
6. **不要把实验工具带上生产**：`sipp`、`sipvicious`、无鉴权压测脚本会打真实路由。
7. **结论要可复核**：Call-ID + 时间戳 + 帧号 + 节点日志行号，少一个都不算结论。
