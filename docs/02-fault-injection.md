# 02 · 8 类高频故障：构造、判定、修复

每个故障都按同一套动作练：

```
先看现象 → 抓包定位到"哪一段" → 用一条判据确认根因 → 改配置修复 → 复测
```

**统一约定**

- 命令都在 `lab/` 目录执行。
- 抓包文件按 `data/pcap/f<编号>-<时间>.pcap` 命名，方便回看和写报告。
- 所有故障都能一键恢复：`./faults/fault.sh <fN> off`；全量恢复 `./faults/fault.sh all off`。
- 练习前先确认 `bash verify.sh` 全绿，并保证 ua-a / ua-b 都已注册。

## 故障总表

| 编号 | 故障 | 注入点 | 核心判据 |
|---|---|---|---|
| F1 | 单通 | natsim 丢弃单向 RTP | RTP 只有一个方向有包 |
| F2 | 30 秒断线 | Kamailio 丢弃 ACK | 200 OK 重传、无 ACK 到达 FS |
| F3 | 488 编解码不匹配 | Kamailio 剥离 SDP 编码 | 488 + 无共同 codec |
| F4 | DTMF 失效 | Kamailio 剥掉 SDP 的 telephone-event | IVR 收不到 `LAB_DTMF_DIGITS` |
| F5 | 会话/中继满 503 | FS max-sessions=2 | 第二通 503 Maximum Calls In Progress |
| F6 | NAT 老化中途单通 | natsim 15 秒后丢入向 RTP | 通话中途单向静音 |
| F7 | 注册掉线 | registrar 30 秒 + 丢 REGISTER | 注册表清空、呼叫 404 |
| F8 | 证书过期 | 替换成 2020 年的证书 | TLS 握手失败（本镜像有已知问题，见 F8 节） |

---

## F1 · 单通（最经典）

### 现象

A 拨 1002，正常接通、正常振铃、能挂断，但 **只有一边能听到声音**。业务侧通常报"电话通了但听不到对方"。

### 构造

```bash
./faults/fault.sh f1 on
```

原理：natsim 丢弃 `RTPengine → 172.21.0.3` 的所有 UDP（5060 除外），B 侧收不到任何 RTP。

### 抓包与判定

在 rtpengine 容器抓同一条呼叫：

```bash
docker compose exec -T rtpengine \
  tcpdump -i any -s0 -w /tmp/f1.pcap 'udp portrange 30000-30100' -c 400
docker compose cp rtpengine:/tmp/f1.pcap ./data/f1.pcap
```

```bash
tshark -r data/f1.pcap -q -o "rtp.heuristic_rtp:TRUE" -z rtp,streams
```

> 这个 pcap 里只有媒体包、没有 SIP/SDP，Wireshark/tshark 默认**不会**把 UDP 流识别成 RTP
> （Protocol Hierarchy 里显示为 `data`），`rtp,streams` 输出为空，看起来像"没抓到包"。
> `-o "rtp.heuristic_rtp:TRUE"`（或对每个端口 `-d udp.port==N,rtp`）才激活 RTP 解码。
> Wireshark 图形界面同理：菜单 Analyze → Enabled Protocols 里勾上 RTP，或者抓包时把 5060 一并抓进来
> （有 SDP 上下文就自动识别）。

判据：**同一个 SSRC 只有单向包**，或两个方向的包数差一个数量级；`sngrep` 里 SIP 交互完全正常。

### 修复

```bash
./faults/fault.sh f1 off
```

### 生产对应

- 防火墙/安全组只放行了一个方向
- SDP `c=` 是私网地址，媒体没经过中继
- NAT 半开：出向映射在，入向被丢
- 媒体服务器只有一条腿建立成功

### 变体（更贴近"配置错误"）

停掉 rtpengine，让私网 SDP 直接透传：

```bash
docker compose stop rtpengine
# 现象：B 位于 NAT 后，FS 拿到的 c= 是 172.21.0.3，媒体完全不通（可能双向无声）
docker compose start rtpengine
```

---

## F2 · ACK 丢失导致 30 秒断线

### 现象

接通后一切正常，**约 32 秒后自动挂断**。抓包看通话时长固定、发起挂断的是 FreeSWITCH，原因看起来"莫名其妙"。

### 构造

```bash
./faults/fault.sh f2 on
```

然后在 ua-a 上 `/dial 1002`，ua-b `/accept`，保持通话。

抓包：

```bash
docker compose exec -T kamailio \
  tcpdump -i any -s0 -w /tmp/f2.pcap 'udp port 5060' -c 3000
docker compose cp kamailio:/tmp/f2.pcap ./data/f2.pcap
```

### 判定

```bash
tshark -r data/f2.pcap -Y 'sip.CSeq.method == "INVITE" || sip.CSeq.method == "ACK"' \
  -T fields -e frame.time_relative -e ip.src -e ip.dst -e sip.CSeq.method -e sip.Status-Code
```

判据（三条同时成立）：

1. `200 OK` 被 FreeSWITCH **重传十次以上**（间隔 0.5s→1s→2s→4s 逐级翻倍）
2. 抓包里**没有** `ACK` 到达 172.20.0.20
3. 约 32 秒（64 × T1）后 FS 发 `BYE`，或直接拆链

FreeSWITCH 的挂机原因（`docker compose logs freeswitch`，或 ESL 会话里 `show channels` 后看
`uuid_dump`）该通话通常是 `NORMAL_UNSPECIFIED`/`RECOVERY_ON_TIMER_EXPIRE`（随版本略有差异）。
注意这个镜像的 `docker logs` 只有 WARNING 及以上，看不到 INFO 级的挂机细节，要完整日志走
fs_cli 的 ESL 会话（docs/03 第 8 节）。

### 修复

```bash
./faults/fault.sh f2 off
```

### 生产对应

- 防火墙/负载均衡丢大包或丢 ACK
- SBC 改了 Via/branch，ACK 匹配不上
- 会话定时器（RFC 4028）与中间设备不兼容
- 双机切换后对话状态丢失

---

## F3 · 488 Not Acceptable Here

### 现象

主叫刚发 INVITE 就被拒，或被叫侧直接失败，**根本没有振铃**。

### 构造

```bash
./faults/fault.sh f3 on
```

Kamailio 在送 FreeSWITCH 前把 SDP 里的编码全部剥掉（`kamailio.cfg` 里带 `#FAULT_F3#` 标记的行被去掉注释）：

```
sdp_remove_codecs_by_name("PCMU,PCMA,G722,opus,telephone-event");
msg_apply_changes();      # 必须紧跟：sdpops 的改动先挂在修改队列里，
                          # 不应用的话后面的 rtpengine_manage 重写 SDP 时会把结果覆盖回去
```

配置改动后 Kamailio 会重启一次，fault.sh 会等 dispatcher 和注册表就绪再返回，等几秒再拨号。

然后 `/dial 1002` 或 `/dial 6000`。

### 判定

```bash
docker compose exec -T kamailio sngrep -d eth0     # 看到 488
docker compose logs --tail=50 freeswitch | grep -i codec
```

判据：

- 响应码 `488`，`Warning` 头常见 `305 ... Incompatible media format`
- FS 日志出现 `No codec match` / `switch_core_session_get_read_codec failed`
- INVITE 的 SDP `m=audio` 行里 `a=rtpmap` 为空或只剩 `telephone-event`

### 修复

```bash
./faults/fault.sh f3 off
```

### 生产对应

- 终端只开 G.729，平台/中继只允许 G.711
- 转码 license 或 CPU 不足，FS 拒绝分配转码资源
- 运营商侧 SDP 被改写，编码列表被清空
- WebRTC 终端只支持 Opus，落地网关不支持

---

## F4 · DTMF 不生效

### 现象

通话正常，但按 IVR 键没反应，最后超时挂断；或者"按键音能听到、系统不认"。

### 构造

```bash
./faults/fault.sh f4 on
```

Kamailio 在送 FreeSWITCH 的 INVITE 里把 SDP 的 `telephone-event` 属性剥掉（`#FAULT_F4#` 标记行去掉注释），
模拟 SBC / 转码节点不透传 RFC2833：双方协商不上 RFC2833，baresip 的按键事件包没人消费，
IVR 收不到任何 DTMF。

> 早期版本的做法是改 FS internal profile 的 `dtmf-type=info`，但实测造不出故障：只要对端 SDP 里有
> `telephone-event`，FS 就强制协商并接收 RFC2833，`dtmf-type` 只决定 FS **外发** DTMF 的方式。

```bash
# ua-a
/dial 6000
# 听到提示音后，直接按数字键发 DTMF（baresip 1.0.0 没有 /dtmf 命令，不用回车）
1
2
```

### 判定

```bash
docker compose logs --tail=100 freeswitch | grep LAB_DTMF_DIGITS
```

- 故障态：日志里 `LAB_DTMF_DIGITS=` 为空，或根本没有这行（`play_and_get_digits` 超时）
- 正常态：`LAB_DTMF_DIGITS=12`

抓包看协商结果（故障态 INVITE 的 SDP 里没有 `a=rtpmap:101 telephone-event`，
RTP 里也就不会有 PT=101 的事件包）：

```bash
docker compose exec -T rtpengine tcpdump -i any -s0 -w /tmp/f4.pcap 'udp portrange 30000-30100'
```

Wireshark 里 `Telephony → RTP → Show All Streams`：正常态事件包（PT=101）一串，
故障态完全没有——这是**协商失败**，不是"收到了但解析不了"（那是另一种生产故障）。

### 修复

```bash
./faults/fault.sh f4 off
```

### 生产对应

- 终端发 RFC2833，平台配成 INFO（或相反）
- SDP 没协商 `telephone-event/8000`
- 带内 DTMF 被 G.729/Opus 压坏
- 媒体经过转码节点，事件包被丢弃

---

## F5 · 会话/中继满，503

### 现象

平时正常，一到高峰就出现 `503 Service Unavailable`，或者"排队/无法接通"。

### 构造

```bash
./faults/fault.sh f5 on
```

FreeSWITCH 的 `max-sessions=2`。注意 B2BUA 下一通呼叫占 **2 条 leg**，所以：

1. 先拨通 A → B，保持通话（占满 2 条）
2. 再拨 6000 或 9196

### 判定

```bash
docker compose logs --tail=100 freeswitch | grep -iE "max.sessions|503"
docker compose exec -T freeswitch sh -c 'fs_cli -x "show channels count"'
```

判据：

- 第二通 INVITE 收到 `503 Maximum Calls In Progress`（FS 回的原文，带 `Retry-After: 300`）。
  Kamailio 的 tm 默认会把上游 503 改写成 500 再转给主叫，本实验的 cfg 里已用
  `modparam("tm", "remap_503_500", 0)` 关掉，否则你看到的是 500，判据就变了
- FS 日志出现 `Over Session Limit!` / `Maximum sessions exceeded`（镜像里这行是 CRIT 级，docker logs 能看到）
- `show channels count` 已到上限
- dispatcher 里 FS 保持 `AP`：OPTIONS 探测收到 503 也算活着（cfg 里配了
  `ds_ping_reply_codes code=503`；不配的话 FS 满载时连探测的 OPTIONS 都回 503，
  dispatcher 会把 FS 摘掉，故障现象就变成"Kamailio 直接回 503 No FreeSWITCH Available"，混进第二个根因）

### 修复

```bash
./faults/fault.sh f5 off
```

### 生产对应

- SIP 中继并发打满（运营商侧限制，平台侧无感知）
- license / 媒体资源上限
- 网关 `max-sessions`、`max-calls` 配置过小
- 大量呼叫未正常释放，leg 泄漏

### 提醒

生产里遇到 503，先分清是**自己平台满**还是**上游满**：看 503 是本地生成的还是从上游透传的，
抓包看 `Server` 头和响应方向即可。

---

## F6 · NAT 表项老化，通话中途单通

### 现象

通话前 10~30 秒正常，之后**一边突然听不到**，但 SIP 信令还活着；重新拨号又正常。

### 构造

先接通 A → B，保持通话，然后：

```bash
./faults/fault.sh f6 on
```

15 秒后 natsim 开始永久丢弃 B 的入向 RTP，模拟 NAT/conntrack 表项被回收。

### 判定

```bash
# 观察 B 侧收包是否在某一刻停止
docker compose exec -T ua-b tcpdump -i any -n 'udp and not port 5060'
```

判据：

- 15 秒前双向都有包，15 秒后 B 只发不收
- `sngrep` 里呼叫仍然存在，没有任何 SIP 异常
- CDR 正常结束，但用户投诉"中途没声"

### 修复

```bash
./faults/fault.sh f6 off
```

修复后**当前这通电话立刻恢复声音**（实测 `f6 off` 后 RTP 马上双向）——这和真 NAT 表项失效
不完全一样：这里是丢包规则被删了，rtpengine 还持有双方的媒体地址；真 NAT 映射没了之后
中间设备不知道往哪转发，靠 re-INVITE 重新协商才能恢复。所以生产里对应动作是
keepalive 预防 + re-INVITE 恢复，本实验演示的是"中途单通 + 信令正常"的现象本身。

### 生产对应

- 防火墙 UDP 会话超时（常见 30~120 秒）短于 RTP 空闲期
- 没有 SIP/RTP keepalive，或 `rtp_timeout` 设置不当
- 注册有效期过长，NAT 绑定早于注册过期
- 媒体经过多级 NAT/SBC，路径上某一跳先超时

---

## F7 · 注册过期掉线

### 现象

一段时间后所有呼叫失败，但进程都活着；重启终端或重新注册立刻恢复。

### 构造

```bash
./faults/fault.sh f7 on
```

做两件事：

1. `registrar.max_expires` 改成 30 秒
2. 丢弃所有 `REGISTER`，让终端无法续注册

等待 30~40 秒。

### 判定

```bash
# 注册表应为空
docker compose exec -T kamailio kamcmd ul.dump | grep -c Contacts

# 呼叫返回 404
docker compose exec -T ua-a sipp -sf /sipp/uac_rr.xml -m 1 -d 500 172.20.0.10:5060 -s 1002
```

判据：

- `Contacts` 数量掉到 0
- Kamailio 回 `404 User Not Found`（由 FS 转给主叫时，主叫可能看到 404/480）
- 终端日志里有注册超时/401 重试

### 修复

```bash
./faults/fault.sh f7 off
```

恢复后终端会在一个 `regint`（15 秒）内自动重新注册，无需重启。

### 生产对应

- `max_expires`/`min_expires` 配得过短，终端不支持
- NAT 绑定比注册先过期
- 注册请求被限流/风控误杀
- 多节点注册状态不同步，请求打到没有该注册的节点

---

## F8 · TLS 证书过期

### 现象

走 TLS 的终端全部注册失败，UDP 终端不受影响；日志里 TLS 握手失败。

### 构造

```bash
./faults/fault.sh f8 on
```

把 Kamailio 的证书换成用 `faketime` 生成的、有效期在 2020 年的证书。

> **本实验镜像的已知问题**：safarov 镜像里的 Kamailio 5.8.8 + OpenSSL 3.0 组合，TLS 监听
> 对**任何**证书都在握手阶段就失败（`no suitable signature algorithm` / alert 80），证书
> 有没有过期都到不了校验那一步；同一个容器里用 `openssl s_server` 挂同一份证书是好的，
> 说明问题在 Kamailio 的 TLS 模块和这个 OpenSSL 的算法协商上，不是证书本身。
> 所以下面"判定"里的 openssl 判据在这套环境里演示不出来（客户端看到的都是握手失败，
> 区分不了是证书过期还是 TLS 栈坏了）。要用这个实验，得换 Kamailio 镜像/版本，
> 或者把判定动作放到独立的 openssl `s_server` 上演示。fault.sh 的注入/恢复（f8 on/off）本身是完好的。

### 判定

从宿主机验：

```bash
openssl s_client -connect 127.0.0.1:5061 -servername lab.local </dev/null 2>&1 \
  | grep -E "Verify return code|expired|notAfter"
```

判据：

```
verify error:num=10:certificate has expired
Verify return code: 10 (certificate has expired)
notAfter=Feb  ... 2020 GMT
```

Kamailio 日志：

```bash
docker compose logs --tail=100 kamailio | grep -i tls
```

会看到握手失败/证书校验错误。

### 修复

```bash
./faults/fault.sh f8 off
```

### 生产对应

- 证书到期没有监控
- 中间证书链缺失，某些客户端不认
- 服务器时间漂移，证书"未生效"或"已过期"
- SNI / 域名不匹配（用 IP 注册但证书只签了域名）

---

## 组合练习与回归

练熟单个故障后，按生产场景组合：

| 场景 | 组合 | 你要在 10 分钟内回答 |
|---|---|---|
| 高峰接通率骤降 | F5 + F2 | 是容量问题还是信令问题？503 从哪来？ |
| 用户投诉"通话中途没声" | F6 + F1 | 是 NAT 还是单向策略？为什么信令正常？ |
| 新终端上线全部失败 | F3 + F8 | 是编码还是证书？UDP 终端是否正常？ |
| 注册批量掉线 | F7 + F2 | 注册表和呼叫失败的时间关系 |

每次练完做一次回归：

```bash
./faults/fault.sh all off
bash verify.sh
```

## 证据链模板

每做一个故障，把下面几项存进 `data/reports/fN.md`：

```
故障编号：
注入时间：
现象（用户视角）：
Call-ID：
抓包：data/fN.pcap，帧号 ___
判据（一条就够）：
根因：
修复动作：
复测结果：
生产对应场景：
```

这套模板就是你在工单里要写的东西，练的时候顺手养成习惯。
