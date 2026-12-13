# 01 · 实验环境搭建

## 1. 这套环境是干什么的

目标只有一个：**能在 5 分钟内把一类生产故障原样造出来，并且有完整的抓包、日志证据链。**

所以设计上有三个刻意的选择：

| 选择 | 原因 |
|---|---|
| 全部组件跑在 Docker 里 | 不折腾发行版依赖；CentOS 7 已 EOL，`yum` 源基本不可用，Docker 是唯一省事的路径 |
| 所有呼叫都经过 FreeSWITCH（B2BUA） | 一通呼叫 = 两条 leg，ESL 能看到 100% 的流量，和真实软交换一致 |
| 用容器做 NAT，而不是 host 网络 | 单通、NAT 老化这类故障必须跨网段才能复现；host 网络下所有容器同 IP，造不出来 |

**这不是生产架构**：Kamailio 关了鉴权，密码是明文，没有 HA，没有 TLS 双向认证。它的用途是练手和复现。

---

## 2. 拓扑与地址

```
                       ┌──────────────────── sig 172.20.0.0/24 ───────────────────┐
                       │                                                          │
  ua-a 172.20.0.101 ──▶│  kamailio .10 ──▶ freeswitch .20 ──▶ kamailio ──┐         │
   (baresip)           │      │                    │                        │         │
                       │      └──▶ rtpengine .30 ◀──┘                        │         │
                       │                                                      │         │
                       │                          natsim .50 ◀───────────────┘         │
                       └──────────────────────────────┬───────────────────────────┘
                                                      │ 172.21.0.2
                       ┌──────────────────────────────┴──── priv 172.21.0.0/24 ────┐
                       │                    ua-b 172.21.0.3 (baresip)             │
                       └───────────────────────────────────────────────────────────┘
```

| 组件 | sig 侧 IP | priv 侧 IP | 端口 | 作用 |
|---|---|---|---|---|
| kamailio | 172.20.0.10 | – | 5060/udp+tcp, 5061/tls | 注册、分发、rtpengine 控制 |
| freeswitch | 172.20.0.20 | – | 5060/udp, 8021/tcp | B2BUA、IVR、ESL 事件 |
| rtpengine | 172.20.0.30 | – | 22222/udp, 30000-30100/udp | 媒体中继 |
| natsim | 172.20.0.50 | 172.21.0.2 | – | NAT 路由器 |
| ua-a | 172.20.0.101 | – | 5060/udp | 终端 A |
| ua-b | – | 172.21.0.3 | 5060/udp | 终端 B（NAT 后） |

### 呼叫路径

```
A 拨 1002:
  A ──INVITE──▶ Kamailio ──dispatcher──▶ FreeSWITCH
                                          │  dialplan: bridge sofia/internal/1002@172.20.0.10
                                          ▼
                                       Kamailio ──usrloc lookup──▶ natsim ──▶ B
媒体：
  A ◀──RTP──▶ RTPengine ◀──RTP──▶ FreeSWITCH ◀──RTP──▶ RTPengine ◀──RTP──▶ natsim ◀──▶ B
```

Kamailio 的 `$si == 172.20.0.20` 分支是防环的关键：来自 FS 的 INVITE 只查注册位置，不再送回 FS。

Kamailio 送进 FS 的呼叫被 `domains` ACL 放行（不做摘要鉴权），落在 `public` context；
`lab/freeswitch/` 下挂载的 5 个文件就是为这条路径服务的。

---

## 3. 前置条件

### 通用

- Docker Engine 20.10+ / Docker Desktop 4.x+
- Compose v2（`docker compose version` 有输出）
- 内存 ≥ 4 GB，磁盘 ≥ 10 GB
- 能访问 Docker Hub（拉 FreeSWITCH 和 Debian 基础镜像）和 `deb.kamailio.org`

### Windows（推荐）

1. Docker Desktop → Settings → General 勾选 **Use the WSL 2 based engine**
2. Resources 给到 4 GB 内存以上
3. 用 **Git Bash** 执行本文脚本（`openssl`、`bash` 都自带）

> 不要用 `network_mode: host`：Windows 上不生效，而且会让所有容器共用一个 IP，
> NAT 类故障直接失去意义。

### CentOS 7 虚拟机

CentOS 7 已 EOL，不再建议在其上装业务软件，但作为 Docker 宿主可用：

```bash
# 1) 装 docker-ce（若 yum 源失效，先切 vault 源）
# 2) 装 compose v2 独立二进制
sudo curl -L https://github.com/docker/compose/releases/download/v2.24.6/docker-compose-linux-x86_64 \
  -o /usr/local/bin/docker-compose && sudo chmod +x /usr/local/bin/docker-compose
docker-compose version
# 3) SELinux 开着时容器读不到宿主机文件；compose 里的挂载已带 :z，一般不用关。
#    容器日志里真出现 Permission denied 再执行
sudo setenforce 0
```

内核 3.10 没有 nftables，所以所有镜像里都把 iptables 切到了 `iptables-legacy`（Dockerfile 已处理）。

---

## 4. 目录结构

```
lab/
├─ docker-compose.yml
├─ .env.example
├─ images/
│  ├─ kamailio/Dockerfile      Debian 12 + Kamailio 5.8 官方仓库
│  ├─ rtpengine/Dockerfile     Debian 12 官方 rtpengine
│  ├─ ua/Dockerfile            baresip + SIPp
│  └─ natsim/Dockerfile        iptables NAT 路由器
├─ kamailio/
│  ├─ kamailio.cfg             注册 + 分发 + rtpengine
│  └─ dispatcher.list          指向 FreeSWITCH
├─ freeswitch/                 覆盖挂载到 /etc/freeswitch（只读），其余配置用镜像自带的
│  ├─ event_socket.conf.xml    ESL 监听 0.0.0.0:8021（镜像默认是 ::，容器里没有 IPv6 会绑不上）
│  ├─ acl.conf.xml             domains 列表放行实验网段：Kamailio 的 INVITE 免鉴权
│  ├─ vars.xml                 覆盖域名等全局变量（默认的域是机器名，Kamailio 的 INVITE 会落到别处）
│  ├─ public.xml               接管 public context（去掉 vanilla 对 1000-1019 的截流）
│  └─ 01_lab.xml               拨号方案（9196 echo / 6000 IVR / 1000-8999 回呼 Kamailio，业务号必须排在前面）
├─ ua/
│  ├─ config                   baresip 无声卡配置（ausine 音源 + ALSA null 播放端；module 行不能少）
│  ├─ accounts-a               1001
│  └─ accounts-b               1002
├─ sipp/
│  └─ uac_rr.xml               SIPp 场景：ACK/BYE 按 Record-Route 和 Contact 发（挂进 ua 容器的 /sipp）
├─ faults/fault.sh
└─ verify.sh
```

---

## 5. 启动

```bash
cd lab
cp .env.example .env

docker compose build          # 首次 5-10 分钟
docker compose up -d
docker compose ps
```

预期：6 个服务全部 `running`，`freeswitch` 启动后 1 分钟内变成 `(healthy)`。

### 首次必做的两个确认

**确认 FreeSWITCH 是 healthy**。镜像的健康检查是在容器里跑 `fs_cli -x status`，它只依赖一件事：
ESL（8021）在监听，也就是我们挂载的 `event_socket.conf.xml` 被读到了。

```bash
docker compose logs freeswitch | grep -E "event_socket|can't create"
docker compose exec -T freeswitch fs_cli -x status        # 期望以 UP 开头
```

- 日志里有 `Cannot get information about IP address ::`：读到的是镜像自带的
  `event_socket.conf.xml`（listen-ip 是 `::`，容器里没有 IPv6）。说明挂载没生效：
  `.env` 里的 `FS_CONF` 不是 `/etc/freeswitch`，或者文件没同步到虚拟机。
- 新建容器时日志里有 4 行 `cp: can't create '/etc/freeswitch/...': Read-only file system`：正常。
  入口脚本每次新建容器都会把 vanilla 配置 `cp -f` 到 `/etc/freeswitch`，
  我们只读挂载的 5 个文件它覆盖不动（`docker restart` 不重新复制，就没有这几行）。
  另外还有一行 `sed: can't move '/etc/freeswitch/vars.xmlXXXXXX' ... Device or resource busy`：
  脚本想 sed 的 vars.xml 正是我们挂载的文件（挂载文件不能重命名替换），同样不影响启动。

**确认 Kamailio 模块齐全**：

```bash
docker compose logs kamailio | grep -iE "error|cannot open"
```

---

## 6. 两个终端

```bash
# 终端 1
docker attach $(docker compose ps -q ua-a)
# baresip 提示符下：
/dial 1002

# 终端 2
docker attach $(docker compose ps -q ua-b)
# 听到振铃后：
/accept
```

常用 baresip 命令：

| 命令 | 作用 |
|---|---|
| `/dial 1002` | 呼叫 |
| `/accept` | 接听 |
| `/hangup` | 挂断 |
| 数字键、`*`、`#` | 通话中直接按键发 DTMF（1.0.0 没有 `/dtmf` 命令；`/sndcode 12` 可连发） |
| `/ausrc ausine` | 切到内置 1kHz 音源（默认已配） |
| `/reginfo` | 看注册状态 |
| `/quit` | 退出（容器会自动重启） |

退出 attach 但保留容器：`Ctrl-P` 然后 `Ctrl-Q`。

> 容器里没有声卡：baresip 用 `ausine` 产生 1 kHz 测试音当音源，播放端用 ALSA 的 `null` 设备把收到的
> 音频直接丢掉。判断"有没有声音"看 RTP 有没有双向包，比"听"更可靠。
> 账号是 `account.so` 模块读进来的，所以 `ua/config` 里的 `module` 行不能删——少了它 baresip 照样
> 起来，但一个 REGISTER 都不会发。模块目录由 `module_path` 指定，少了它所有 `module` 行都加载失败。

---

## 7. 验收

```bash
bash verify.sh
```

它会逐项检查容器、kamcmd、注册数、dispatcher 里 FS 的可用状态、ESL、rtpengine-ctl、一次经
Kamailio 到 FreeSWITCH 的 SIPp 回环呼叫（场景是 `sipp/uac_rr.xml`，不是 SIPp 内置的 uac）。
全部 OK 再开始做故障实验。

注册数和 dispatcher 状态两项脚本里带等待：Kamailio 的注册表是纯内存的，重启后是空的，
终端要到一个 `regint`（15 秒）内才重新注册；dispatcher 也只把 FS 标成 Active 的瞬间才会分发
（刚重启要等第一次 OPTIONS 探测，最长 `ds_ping_interval` = 10 秒）。所以重启 Kamailio 后立刻
拨号收到 404/503 是正常的，等十几秒再试。fault.sh 的 on/off 也内置了同样的等待。

手工版：

```bash
docker compose exec -T kamailio kamcmd ul.dump | grep -c Contacts     # 期望 >= 2
docker compose exec -T kamailio kamcmd tm.stats
docker compose exec -T freeswitch  sh -c 'fs_cli -x "show calls count"'
docker compose exec -T rtpengine   rtpengine-ctl list numsessions
docker compose exec -T kamailio   sngrep -d eth0          # 实时看呼叫流
```

---

## 8. 起不来时按这个表查

| 现象 | 最可能原因 | 处理 |
|---|---|---|
| freeswitch 显示 unhealthy | ESL 没监听：`FS_CONF` 不是 `/etc/freeswitch`，挂载的配置没被读到 | 按第 5 节「确认 FreeSWITCH 是 healthy」排查，改完 `docker compose up -d --force-recreate freeswitch` |
| Kamailio 转给 FreeSWITCH 的呼叫收到 407 | `acl.conf.xml` 没生效，`domains` 列表不存在，FS 回退到摘要鉴权 | `docker compose exec -T freeswitch fs_cli -x "acl 172.20.0.10 domains"` 应返回 `true`；`docker compose logs freeswitch \| grep "Rejected by acl"` |
| `verify.sh` 的 9196 echo 呼叫失败 | 看脚本打印的意外报文，先看是哪条请求被拒（`CSeq: 1 INVITE` 是去程，`CSeq: 2 BYE` 是回程）：`407` 是 `acl.conf.xml` 没生效，`404` 是 `01_lab.xml` 没进 public context，`503` 是 Kamailio 分发不到 FS，`404 Not here` 是 ACK/BYE 没带 Route（用了内置的 `sipp -sn uac`，应该用 `-sf /sipp/uac_rr.xml`） | `docker compose exec -T freeswitch fs_cli -x "acl 172.20.0.10 domains"` 应返回 `true`；`docker compose exec -T kamailio kamcmd dispatcher.list` 里 FS 应为 `AP` |
| 注册数为 0 | baresip 没加载到模块：日志有 `./account.so: cannot open shared object file` 是 `ua/config` 缺 `module_path`；一条 `module` 都没有则不报错、但也不发 REGISTER；改了配置但镜像没重建（config 是打进镜像的） | `docker compose logs ua-a \| grep -i populated` 应有 `Populated 1 account`；改完配置执行 `docker compose build ua-a ua-b && docker compose up -d --force-recreate ua-a ua-b` |
| kamailio 退出，日志 `cannot open ... .so` | 模块包缺失（rtpengine） | 确认镜像按当前 Dockerfile 重新构建；或 `apt-get install kamailio-extra-modules` |
| kamailio 退出，日志 `bind: Address already in use` | 宿主 5060 被占用 | `ss -lunp \| grep 5060`，停掉占用或改映射端口 |
| ua-a 起不来 | baresip 音频模块缺失 | `docker compose logs ua-a`，改 `ua/config` 的 `audio_*` |
| ua 注册不上 | 终端网络/NAT/账号 | `docker compose exec ua-b ip route`；`kamcmd ul.dump` |
| 呼叫 404 | 被叫没注册或已过期；拨 6000 得 404 是 `01_lab.xml` 里的 extension 顺序不对（6000 落在 1000-8999 回呼段里被回呼给 Kamailio） | `kamcmd ul.dump`，检查 `regint`；确认 9196/6000 排在 1000-8999 之前 |
| 刚重启 Kamailio 就呼叫失败（404 / 503 No FreeSWITCH Available） | 注册表是内存模式重启即清空；dispatcher 第一次探测成功前不认为 FS 可用 | 等 10~15 秒再试；`kamcmd ul.dump` 应有 2 个 Contact、`kamcmd dispatcher.list` 里 FS 应为 `FLAGS: AP` |
| 接通但完全没声音 | rtpengine 未启动或端口段被占 | `docker compose logs rtpengine`；`rtpengine-ctl list numsessions` |
| 呼叫通了但 FS 的 `docker logs` 里什么都没有 | 这个镜像只把 WARNING 及以上写进 docker logs，INFO/NOTICE/DEBUG 要走 fs_cli 的 ESL 会话（`/log 7`）才能看到 | 见 docs/03 第 8 节 |
| natsim 里 `iptables` 报 `nft` 错误 | 内核 < 4.19 | 镜像已切 legacy；确认 `iptables --version` 显示 `(legacy)` |
| 脚本报 `$'\r': command not found` | 文件被转成 CRLF | `sed -i 's/\r$//' faults/fault.sh verify.sh` |

---

## 9. 用外部软电话接入（可选）

容器里的 baresip 够用，但如果你想用 Windows 上的 Zoiper / MicroSIP：

1. `docker-compose.yml` 给 rtpengine 增加 `"30000-30100:30000-30100/udp"`。
2. rtpengine 的 `--interface` 要带外部通告地址：
   `--interface=172.20.0.30!<你宿主机的局域网 IP>`。
3. 软电话注册到 `<宿主机 IP>:5060`。

Docker Desktop 下大量 UDP 端口映射性能一般，只建议做单路验证，压测和故障实验仍用 ua 容器。

---

## 10. 重置

```bash
cd lab
docker compose down -v --remove-orphans
rm -rf data
docker compose build --no-cache     # 需要彻底重来时
docker compose up -d
```

`--remove-orphans` 会顺带清掉已经从 `docker-compose.yml` 里移除的旧容器。
