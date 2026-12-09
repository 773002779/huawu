# 01 · 实验环境搭建

## 1. 这套环境是干什么的

目标只有一个：**能在 5 分钟内把一类生产故障原样造出来，并且有完整的抓包、日志、指标证据链。**

所以设计上有三个刻意的选择：

| 选择 | 原因 |
|---|---|
| 全部组件跑在 Docker 里 | 不折腾发行版依赖；CentOS 7 已 EOL，`yum` 源基本不可用，Docker 是唯一省事的路径 |
| 所有呼叫都经过 FreeSWITCH（B2BUA） | 一通呼叫 = 两条 leg，ESL 和话单能看到 100% 的流量，指标口径统一，和真实软交换一致 |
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
                       │  exporter .40   prometheus .41   grafana .42   db .43│         │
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
| kamailio | 172.20.0.10 | – | 5060/udp+tcp, 5061/tls, 8080/http | 注册、分发、rtpengine 控制 |
| freeswitch | 172.20.0.20 | – | 5060/udp, 8021/tcp | B2BUA、IVR、话单事件 |
| rtpengine | 172.20.0.30 | – | 22222/udp, 30000-30100/udp | 媒体中继 |
| exporter | 172.20.0.40 | – | 9101/tcp | 指标 + 话单入库 |
| prometheus | 172.20.0.41 | – | 9090（映射到宿主） | 时序库 |
| grafana | 172.20.0.42 | – | 3000（映射到宿主） | 看板 |
| db | 172.20.0.43 | – | 5432 | 话单库 |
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

---

## 3. 前置条件

### 通用

- Docker Engine 20.10+ / Docker Desktop 4.x+
- Compose v2（`docker compose version` 有输出）
- 内存 ≥ 4 GB，磁盘 ≥ 10 GB
- 能访问 Docker Hub（拉 FreeSWITCH / Postgres / Prometheus / Grafana 镜像）和 `deb.kamailio.org`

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
# 3) SELinux 会拦 bind mount，实验环境直接关掉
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
│  ├─ natsim/Dockerfile        iptables NAT 路由器
│  └─ exporter/Dockerfile      Python ESL + RPC 导出器
├─ kamailio/
│  ├─ kamailio.cfg             注册 + 分发 + rtpengine
│  └─ dispatcher.list          指向 FreeSWITCH
├─ freeswitch/
│  ├─ 01_lab.xml               拨号方案（1000-8999 / 6000 IVR）
│  ├─ event_socket.conf.xml    ESL 监听 0.0.0.0:8021
│  └─ acl.conf.xml             实验网段放行
├─ ua/
│  ├─ config                   baresip 无声卡配置（ausine/aufile）
│  ├─ accounts-a               1001
│  └─ accounts-b               1002
├─ exporter/exporter.py
├─ metrics/
│  ├─ schema.sql               话单表 + 视图
│  ├─ prometheus.yml
│  ├─ alerts.yml
│  └─ grafana-datasources.yml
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

预期：10 个服务全部 `running`（`ua-a`/`ua-b` 显示 `Up` 即可，baresip 在前台跑）。

### 首次必做的两个确认

**确认 FreeSWITCH 配置路径**。社区镜像可能是 `/usr/local/freeswitch/conf`，也可能是 `/etc/freeswitch`：

```bash
docker compose exec -T freeswitch sh -c 'ls -d /usr/local/freeswitch/conf 2>/dev/null; ls -d /etc/freeswitch 2>/dev/null'
```

哪个存在就把 `.env` 里的 `FS_CONF` 改成哪个，然后 `docker compose up -d --force-recreate freeswitch`。

**确认 Kamailio 模块齐全**：

```bash
docker compose logs kamailio | grep -iE "error|cannot open"
```

如果报 `xhttp_rpc.so: cannot open shared object file`，按 `kamailio.cfg` 顶部注释把 xhttp 相关段落注释掉再重启；指标改用 `kamcmd` 手工采集（见 `docs/03`）。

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
| `/dtmf 1` | 发送 RFC2833 按键 |
| `/ausrc ausine` | 切到内置 1kHz 音源（默认已配） |
| `/quit` | 退出（容器会自动重启） |

退出 attach 但保留容器：`Ctrl-P` 然后 `Ctrl-Q`。

> 容器里没有声卡，所以 baresip 用 `ausine` 产生 1 kHz 测试音、`aufile` 把收听到的音频写到
> `/tmp/ua-play.wav`。判断"有没有声音"看 RTP 有没有双向包，比"听"更可靠。

---

## 7. 验收

```bash
bash verify.sh
```

它会逐项检查容器、kamcmd、JSON-RPC、注册数、ESL、rtpengine-ctl、一次经 Kamailio 到 FreeSWITCH 的
SIPp 回环呼叫、导出器 `/metrics`。全部 OK 再开始做故障实验。

手工版：

```bash
docker compose exec -T kamailio kamcmd ul.dump | grep -c Contacts     # 期望 >= 2
docker compose exec -T kamailio kamcmd tm.stats
docker compose exec -T freeswitch  sh -c 'fs_cli -x "show calls count"'
docker compose exec -T rtpengine   rtpengine-ctl list numsessions
docker compose exec -T kamailio   sngrep -d eth0          # 实时看呼叫流
```

浏览器：

- Grafana <http://127.0.0.1:3000>（匿名可看，admin/admin 可编辑）
- Prometheus <http://127.0.0.1:9090>

---

## 8. 起不来时按这个表查

| 现象 | 最可能原因 | 处理 |
|---|---|---|
| freeswitch 反复重启 | `FS_CONF` 路径不对，挂载点变成目录 | 按第 5 节确认路径，改 `.env` |
| kamailio 退出，日志 `cannot open ... .so` | 模块包缺失（xhttp_rpc / rtpengine） | 按 cfg 顶部注释禁用对应模块；或 `apt-get install kamailio-extra-modules` |
| kamailio 退出，日志 `bind: Address already in use` | 宿主 5060 被占用 | `ss -lunp \| grep 5060`，停掉占用或改映射端口 |
| `/RPC` 404 | 8080 没监听 / xhttp 未加载 | `docker compose exec kamailio ss -ltnp \| grep 8080` |
| ua-a 起不来 | baresip 音频模块缺失 | `docker compose logs ua-a`，改 `ua/config` 的 `audio_*` |
| ua 注册不上 | 终端网络/NAT/账号 | `docker compose exec ua-b ip route`；`kamcmd ul.dump` |
| 呼叫 404 | 被叫没注册或已过期 | `kamcmd ul.dump`，检查 `regint` |
| 接通但完全没声音 | rtpengine 未启动或端口段被占 | `docker compose logs rtpengine`；`rtpengine-ctl list numsessions` |
| natsim 里 `iptables` 报 `nft` 错误 | 内核 < 4.19 | 镜像已切 legacy；确认 `iptables --version` 显示 `(legacy)` |
| db 没有建表 | 数据卷里已有旧数据，initdb 不会重跑 | `docker compose down -v` 后重来 |
| 脚本报 `$'\r': command not found` | 文件被转成 CRLF | `sed -i 's/\r$//' faults/fault.sh verify.sh` |

---

## 9. 用外部软电话接入（可选）

容器里的 baresip 够用，但如果你想用 Windows 上的 Zoiper / MicroSIP：

1. `docker-compose.yml` 给 kamailio 增加 `"8080:8080/tcp"`，给 rtpengine 增加 `"30000-30100:30000-30100/udp"`。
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

`docker compose down -v` 会删掉 Postgres 数据卷和话单，确认不再需要历史数据再执行。
