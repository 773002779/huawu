# 04 · 全链路拓扑与 F1 排障实战

前 3 份文档讲了怎么搭、怎么注入、用什么工具。这份做两件事：

1. 给出**一通电话从拨号到挂断的完整网络流转图**——包到底走哪条线、谁改什么。
2. 以 F1（单通）为例，把"故障生成 → 现象触发 → 排查思路 → 定位 → 修复 → 复测"完整走一遍。

---

## 1. 整体网络流转拓扑

### 1.1 三层视图：网段 / 组件 / 一通呼叫

```
                    ┌──────────────────── sig 172.20.0.0/24 ────────────────┐
                    │  (信令网，"公网"侧)                                     │
  ua-a .101 ────┐   │   kamailio .10        freeswitch .20     rtpengine .30│
  (baresip,1001)│   │      ▲  │  INVITE          ▲  │             ▲  ▲      │
                │   └──────┼──┼─────────────────┼──┼─────────────┼──┼──────┘
                │          │  └──(RTP)──────────┼──┼─────────────┘  │
                │          │      A 腿媒体       │  └──(RTP)─────────┘
                │          │                    │      B 腿媒体
                │      (1) INVITE               │ (3) FS 回呼 INVITE
                │          │                    │
                └──────────┼────────────────────┘
                           │
                    natsim .50（NAT 路由器，sig 侧 172.20.0.50 / priv 侧 172.21.0.2）
                           │
                    ┌──────┴─── priv 172.21.0.0/24 ───┐
                    │  ua-b .3 (baresip,1002)          │
                    └──────────────────────────────────┘
```

| 组件 | 角色 | 关键动作 |
|---|---|---|
| ua-a / ua-b | 软终端 | 发/收 RTP、发 DTMF（RFC2833）、注册 |
| kamailio | 注册 + 分发 + 媒体控制点 | usrloc 存注册、dispatcher 选 FS、rtpengine_manage 改写 SDP |
| freeswitch | B2BUA + IVR | 每通呼叫拆成两条 leg；dialplan 决定落地 |
| rtpengine | 媒体中继 | 真正转 RTP 包；SDP 里的媒体地址都指向它 |
| natsim | NAT 路由器 | B 与 A 之间唯一的跨网段路径；**F1/F6 的注入点** |

### 1.2 一通 A→B 呼叫的完整流转（时序 + 包路径）

```
 A(.101)      Kamailio(.10)     FS(.20)       Kamailio      NAT       B(.3)
   │  REGISTER    │               │              │           │          │
   ├─────────────▶│ (周期 15s)    │              │           │          │
   │              │ usrloc 记录    │              │           │          │
   │  INVITE+SDP  │               │              │           │          │
   ├─────────────▶│ ds_select_dst ─┤              │           │          │
   │              │ rtpengine_offer(改 SDP: c= 指向 .30)      │          │
   │              ├───────────────▶ INVITE+SDP'  │           │          │
   │              │               │ dialplan: 1000-8999     │          │
   │              │               │ bridge sofia/internal/1002@.10     │
   │              │               ├─────────────▶ INVITE+SDP''          │
   │              │               │              │ rtpengine_offer       │
   │              │               │              │ lookup("location")   │
   │              │               │              ├─────────▶ ───────▶ 180 │
   │  180 ◀───────┼───────────────┼──────────────┼───────────┴──────────┤
   │  200+SDP     │               │              │           │          │
   │  ◀───────────┼───────────────┼──────────────┼───────────┴──────────┤
   │              │ rtpengine_answer: 建立两条腿  │           │          │
   │  ACK         │               │              │           │          │
   ├─────────────▶├──────────────▶├─────────────▶├──────────▶─────────▶│
   │  RTP ─────────────────▶ rtpengine(.30) ──────────────────▶ B       │
   │  RTP ◀───────────────── rtpengine(.30) ◀────────────────── B       │
   │  (媒体路径：A ↔ rtpengine，rtpengine ↔ NAT ↔ B；FS 的腿也一样)      │
   │  BYE/200     │               │              │           │          │
   ├─────────────▶├──────────────▶├─────────────▶├──────────▶─────────▶│
```

几个**看图就能记住的要点**：

1. **信令是双程折返**：A→Kamailio→FS→Kamailio→NAT→B。所有 INVITE 都进 FS（dispatcher 分发），FS 的落地 INVITE 再回到 Kamailio 查注册表。Kamailio 靠 `$si == 172.20.0.20` 分支防环。
2. **媒体走的是梯形**：A ↔ rtpengine、rtpengine ↔ (NAT) ↔ B、FS ↔ rtpengine 两条 leg 各一段。**没有任何 RTP 包直接 A→B**——这是靠 SDP 改写（`c=` 行被 rtpengine_manage 换成 .30）实现的。
3. **NAT 是单点**：B 收发的所有流量（信令 + RTP）都过 natsim，所以丢包类故障（F1/F6）注入在 natsim 的 FORWARD 链上。
4. **对话内请求靠 Route**：接通后的 ACK/BYE 带 Record-Route 留下的 Route 集，严格按路由集逐跳走；Kamailio 的 loose_route 分支处理它们，BYE 上还要 rtpengine_manage 拆媒体。

### 1.3 每个组件在哪个网段能看到什么（排障分段依据）

| 抓包点 | 能看到的信令 | 能看到的媒体 |
|---|---|---|
| ua-a 容器 | A 侧全部（对 .10） | A ↔ rtpengine（A 腿） |
| kamailio 容器 | **全量信令**（两程都在） | 无（RTP 不经过它） |
| freeswitch 容器 | 与 Kamailio 的两程信令 | FS ↔ rtpengine（B leg 的 FS 段） |
| rtpengine 容器 | 无 | **全部媒体**（A 腿 + B 腿） |
| natsim 容器 | B 的信令 | B 的 RTP（过了 NAT 的部分） |
| ua-b 容器 | B 侧信令 | B ↔ rtpengine（经 NAT 后） |

> 这就是"能在容器里抓就在容器里抓"的原因：每个容器天然是一段。**信令问题在 kamailio 抓，媒体问题在 rtpengine 抓**，这两条是铁律。

---

## 2. F1 单通：完整排障演练

### 2.1 故障是怎么被"生成"的

```bash
./faults/fault.sh f1 on
```

实际执行的是 natsim 里一条 iptables 规则：

```
iptables -I FORWARD 1 -s 172.20.0.30 -d 172.21.0.3 -p udp ! --dport 5060 -j DROP
```

对照 1.3 的表：它丢的是 **rtpengine → B** 的全部 UDP（5060 信令除外）。

回到媒体路径：B 收到的 RTP 来自 rtpengine（.30），B 发出的 RTP 也回给 rtpengine。
所以这条规则的后果是：

- **B → rtpengine 方向照常**（规则只匹配 `-s .30`，B 的源地址是 .21 网段）
- **rtpengine → B 方向全丢**（B 一个包都收不到）

即：A 说话 → A 的 RTP 经 rtpengine 转给 B 的那一半被 NAT 丢掉 → **B 听不到 A**；
而 B 说话 → rtpengine 收到 → 转给 A → **A 能听到 B**。单向静音，信令完全正常（5060 放行了）。

> 生产对应：防火墙/安全组只放行了一个方向、NAT 半开、SDP 私网地址媒体没进中继——本质都是"一个方向的 RTP 路径断了，信令路径没断"。

### 2.2 触发现象

```bash
# 终端 1
docker attach $(docker compose ps -q ua-a)
/dial 1002

# 终端 2
docker attach $(docker compose ps -q ua-b)
/accept
```

用户视角的现象：**电话正常接通、能挂断，A 说 B 听不见，B 说 A 听得见**（或反过来，取决于丢哪个方向）。业务侧报障口径一般是"通了但没声音"或"我只能听到对方"。

> 容器里没有声卡，"听不听得到"的可靠判据是 RTP 双向包数，不是真去听（baresip 播放端是 ALSA null，本来就听不见）。练习时全程用包数说话。

### 2.3 排查思路（先分层，再分段，再定向）

```
第 0 步：信令正常吗？ ── sngrep 看呼叫状态码序列
   │ 正常（100→180→200→ACK）→ 问题不在信令，转媒体
   ▼
第 1 步：媒体是双向断还是单向断？ ── rtpengine 容器抓包，rtp,streams 看包数
   │ 只有一路缺包 → 单向 → 第 2 步
   ▼
第 2 步：断的是哪一段？ ── 两端各抓一次，对比"谁收到了谁没收到"
   │ rtpengine 发了，B 没收到 → 断点在 rtpengine→B 之间（NAT）
   ▼
第 3 步：NAT 上有没有丢包证据？ ── natsim 计数器对比 FORWARD 两方向
   ▼
第 4 步：确认是设备丢包还是地址不对 ── 看 B 的 ARP/收包，确认 c= 地址正常、
   只是包没到 → iptables 规则/安全组 → 找到那条 DROP
```

**核心心法：单通问题永远问三个"哪"——哪个方向、哪一段、哪一跳。**
每个问题的答案都靠"在 1.3 表里选对的容器抓一次包"拿到。

### 2.4 逐条命令与判读

**第 0 步：信令**

```bash
docker compose exec -it kamailio sngrep -d eth0 -c
```

打开这条呼叫，状态码序列 `100 → 180 → 200 → ACK`，SDP 正常，最终正常 BYE。
信令全程健康 → **排除信令层，锁定媒体**。（如果在这里就看到 488/404/503，那不是 F1，先去查别的故障。）

**第 1 步：在 rtpengine 抓全部媒体（媒体问题的第一抓包点）**

```bash
docker compose exec -T rtpengine \
  tcpdump -i any -s0 -w /tmp/f1.pcap 'udp portrange 30000-30100' -c 400 &
# 保持通话 30 秒后
docker compose cp rtpengine:/tmp/f1.pcap ./data/f1.pcap
tshark -r data/f1.pcap -q -o "rtp.heuristic_rtp:TRUE" -z rtp,streams
```

> 纯媒体 pcap（没抓 5060）里没有 SDP 上下文，RTP 不会自动解码（显示为 `data`），
> 不加 `-o "rtp.heuristic_rtp:TRUE"` 时 `rtp,streams` 输出为空——**不是没抓到包**。

判读 `rtp,streams` 输出，一通 A→B 呼叫应看到 **4 条流**（两条腿 × 两个方向）：

```
SSRC      方向                     包数
  A → rtpengine  (A 腿正向)         ~2500   ✓
  rtpengine → A  (A 腿反向)         ~2500   ✓
  B → rtpengine (B 腿正向)         ~2500   ✓
  rtpengine → B  (B 腿反向)         ~2500   ← F1 下降到接近 0 或干脆没有
```

注意 rtpengine 是中继：它**照常转发** A 的声音（A 腿两个方向都好），也照常把 B 的声音转给 A。
所以在 rtpengine 上抓包看到的"rtpengine → B"流：包数正常（它发了！），
甚至 A 腿完美无缺。**关键证据要换到 B 侧拿**——这正是单通的迷惑性所在。

> 这也是为什么"rtpengine 发了"不等于"B 收到了"。发包方永远觉得自己发出去了，
> 断点在中间设备上，只有收包方的计数器不撒谎。

**第 2 步：两端对比，把断点夹到一段**

```bash
# rtpengine 上：它往 B 发了多少
docker compose exec -T rtpengine iptables -vnL OUTPUT 2>/dev/null || \
docker compose exec -T rtpengine sh -c 'cat /proc/net/snmp | grep -A1 Udp:'

# B 上：实际收到了多少（ua-b 上抓媒体）
docker compose exec -T ua-b \
  tcpdump -i any -s0 -c 200 'udp and not port 5060' &
```

对比结果：rtpengine → B 方向在 rtpengine 侧有出包，B 侧收包数为 0；
B → rtpengine 方向在 rtpengine 侧正常收到（B 的 `ausine` 1 kHz 音源一直在发）。

夹逼结论：**断点在 rtpengine(.30) → B(.3) 之间，唯一设备是 natsim**。

（更直接的等价做法：在 natsim 的两个网卡各抓一次同一个流，看包在哪块网卡进、没从哪块出。）

**第 3 步：在 NAT 上拿丢包证据**

```bash
docker compose exec -T natsim iptables -vnL FORWARD
```

F1 注入后能看到一条规则，`pkts` 计数在涨：

```
Chain FORWARD (policy ACCEPT)
num  pkts bytes target  prot opt in   out  source          destination
1    9xx  295K DROP    udp  --  any  any  172.20.0.30    172.21.0.3   !dport:5060
```

计数器在涨 = NAT 正在丢 rtpengine→B 的包。**这一行就是根因证据**，帧号/规则号/包数都抄进报告。

反方向对照（可选）：`iptables -vnL FORWARD` 里没有任何匹配 `-d 172.20.0.30` 的 DROP，
或者临时 `conntrack -L -p udp | grep 3000`，都证实 B→rtpengine 的映射和放行是好的。

**第 4 步：区分"丢包"与"地址不对"（最容易混的两种单通）**

单通有两个大家族，判据只有一条：**SDP 的 `c=` 地址对不对**。

```bash
tshark -r data/f1.pcap -Y 'sdp.media' 2>/dev/null || \
docker compose exec -T kamailio sngrep -d eth0 -c   # 打开呼叫看 200 OK 的 SDP
```

- `c=IN IP4 172.20.0.30`，端口在 30000-30100 → 地址被 rtpengine 正确改写过，
  B "该往哪发/该从哪收"都正确，收不到纯属路径丢包 → **F1（本例）**，去查 iptables
- `c=IN IP4 172.21.0.3`（B 的私网地址原样透传）→ SDP 根本没进中继，rtpengine 没参与，
  这层的单通/双不通是**配置错误**，和 F1 完全两回事（对应故障表里 rtpengine 故障/`docker compose stop rtpengine` 变体）

### 2.5 修复与复测

```bash
./faults/fault.sh f1 off     # 删掉那条 DROP
```

复测不是"感觉有声音了"就完事，用同一套判据闭环：

1. `tshark -z rtp,streams`：4 条流包数全部均衡（不再有数量级差异）
2. B 侧 `tcpdump` 收包恢复正常速率（~50 包/秒每流）
3. 挂断后 `rtpengine-ctl list numsessions` 归零，呼叫正常 BYE

### 2.6 报告（证据链模板填好的样子）

```
故障编号：F1
注入时间：2026-xx-xx 14:05
现象（用户视角）：接通正常，A 说话 B 听不见，B 说话 A 听得见；信令全程正常
Call-ID：xxxxxxxx@172.20.0.101
抓包：data/f1.pcap，rtp,streams 显示 rtpengine→B 流包数 0（其余 3 条各 ~2500）
判据（一条就够）：natsim FORWARD 链 DROP 规则 pkts 计数持续增长，
                  匹配 -s 172.20.0.30 -d 172.21.0.3 ! --dport 5060
根因：NAT 上只放行了出向方向（等价生产：安全组单向放行 / NAT 半开）
修复动作：删除该 DROP 规则（fault.sh f1 off）
复测结果：4 条 RTP 流包数均衡，通话双向正常
生产对应场景：云安全组只放行了 B→A 方向的 UDP 媒体端口段
```

### 2.7 这个排障流程的通用骨架

F1 的 2.3~2.4 步骤去掉细节后是一张**所有媒体类故障通用的流程**：

```
信令正常吗（sngrep）→ 不正常 → 去 docs/02 查对应信令故障
  │正常
媒体断的是双向还是单向（rtpengine 上 rtp,streams）
  │双向断 → SDP 地址对吗？rtpengine 活着吗？（配置类）
  │单向断
断在哪一段（两端抓包夹逼：rtpengine 侧 vs B 侧收包计数）
  │
哪一跳丢的（natsim iptables 计数器 / conntrack）
  │
丢包还是没路（c= 地址正不正常）→ 定性：路径丢包(F1/F6) vs 配置错误(地址透传)
```

F6（NAT 老化）与 F1 的唯一区别是"时间"维度：开局正常、15 秒后才单通，
把 2.4 的动作按时间轴重复即可（`tcpdump` 期间盯 B 侧收包何时停）。配合时间维度的还有
"重拨就好"这个特征——F1 是规则持续丢，F6 是表项到期，重拨触发新的 re-INVITE/协商。
