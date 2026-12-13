# SIP / 话务系统排障实验室

一套可以在单台 Docker 主机（Windows Docker Desktop 或 CentOS 7 虚拟机）上跑起来的
Kamailio + FreeSWITCH + RTPengine 实验环境，目标是**复现生产故障、练熟排障动作**，
而不是搭一套能上线的东西。

## 三份文档

| 文档 | 内容 | 什么时候看 |
|---|---|---|
| [docs/01-lab-setup.md](docs/01-lab-setup.md) | 拓扑、地址规划、启动、验收、首次排错 | 第一次搭环境 |
| [docs/02-fault-injection.md](docs/02-fault-injection.md) | 8 类高频故障的构造方法、抓包判据、修复配置 | 每周练 2 个 |
| [docs/03-toolchain.md](docs/03-toolchain.md) | sngrep / tcpdump / tshark / SIPp / fs_cli / kamcmd 用法 | 排障前扫一遍 |
| [docs/04-f1-walkthrough.md](docs/04-f1-walkthrough.md) | 整体网络流转拓扑 + F1 单通全流程排障演练 | 想练完整排障动作时 |

## 5 分钟起步

```bash
cd lab
cp .env.example .env          # 一般不用改；换 FreeSWITCH 镜像时才动 FS_IMAGE / FS_CONF
docker compose build
docker compose up -d
docker compose ps
./verify.sh
```

验收通过后，两个终端分别进入两个终端容器：

```bash
docker attach $(docker compose ps -q ua-a)
# baresip 里执行： /dial 1002
```

另开一个终端：

```bash
docker attach $(docker compose ps -q ua-b)
# 听到振铃后接听： /accept
```

> 退出 attach 但**不要**停掉容器：按 `Ctrl-P` `Ctrl-Q`。
> 如果在 baresip 里输入 `/quit`，容器会退出并被自动重启。

## 目录

```
docs/                 三份文档
lab/
  docker-compose.yml  全栈编排
  kamailio/           Kamailio 配置（打进镜像）
  freeswitch/         覆盖挂载进 FS 的 5 个配置文件
  ua/                 baresip 客户端配置
  sipp/               SIPp 场景文件（挂进 ua 容器）
  faults/fault.sh     8 类故障一键开关
  verify.sh           环境验收脚本
```

## 三条重要声明

1. **这是实验环境**：Kamailio 关闭了鉴权，目的是让故障构造简单、报文干净。
   生产必须开鉴权：`auth_db` + `subscriber` 表，`REGISTER` 和 `INVITE` 都走 `auth_check`。
2. **镜像和版本会漂移**：FreeSWITCH 用的是社区镜像（safarov/freeswitch:1.10.12），只读覆盖挂载 5 个配置文件来适配；
   其余组件都来自 Debian 12 官方仓库，版本可复现。这个 FS 镜像往 `docker logs` 只输出 WARNING 及以上，
   看 INFO/DEBUG 日志要走 fs_cli 的 ESL 会话（docs/03 第 8 节）。
3. **抓包含个人信息**：号码、IP、SDP 都算个人数据。实验 pcap 不要外发，生产抓包要先审批、脱敏、限期删除。
