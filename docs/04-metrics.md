# 04 · 核心业务指标：采集、监控、告警

排障靠抓包，**发现问题和证明修复靠指标**。这一份讲清楚：哪些指标值得采、口径怎么定、
数据从哪来、怎么写 PromQL、怎么配告警。

---

## 1. 指标字典（先统一口径）

| 指标 | 定义 | 口径陷阱 | 数据源 |
|---|---|---|---|
| 试呼数 Attempts | 用户发起、平台受理的呼叫数 | B2BUA 一通呼叫有两条 leg，只数 `inbound` | FS 事件 / CDR |
| 接通数 Answered | 被叫应答的呼叫数 | `billsec=0` 也可能是接通后立即挂断 | FS 事件 / CDR |
| **ASR** | Answered / Attempts | 分子分母必须同一口径、同一时间窗 | 计算 |
| **ACD** | 接通呼叫的平均通话时长（秒） | 只对 answered 求平均，别把未接算进去 | 计算 |
| **PDD** | 从 INVITE 到被叫振铃/应答的时延 | CDR 里只能算 `answer - start`，是**近似**；精确值要从 180/183 报文取 | FS 事件 / HEP |
| **CPS** | 每秒新建呼叫数 | 重传的 INVITE 不算新呼叫 | FS 事件 |
| 并发 | 当前同时存在的呼叫数 | 瞬时值，不能事后用 CDR 算 | 实时 gauge |
| 注册终端数 | usrloc 里的 contact 数 | 多设备注册会 > 用户数 | Kamailio `ul.dump` |
| SIP 响应码分布 | 1xx–6xx 计数 | 代理侧和 FS 侧都要看 | Kamailio `sl.stats` |
| 失败原因分布 | `hangup_cause` 分组 | 不同版本 cause 名称有差异 | CDR |
| MOS | 语音质量评分 | 只有 FS 处理媒体时才有值 | CDR（`rtp_audio_in_mos`） |
| 媒体超时 | `MEDIA_TIMEOUT` 次数 | 往往滞后于用户投诉 | CDR / 告警 |

三条铁律：

1. **ASR/ACD 用话单算，不要用抓包数**——抓包会把重传、OPTIONS、注册都算进去。
2. **PDD 用 `answer-start` 只能叫"接续时延"**，真正的拨号后时延要抓 180/183 的时间戳。
3. **并发看实时 gauge**，话单是呼叫结束后才有的，事后算不出当前并发。

---

## 2. 采集架构

```
FreeSWITCH ──ESL(8021)──┐
                        ├──▶ exporter ──/metrics(9101)──▶ Prometheus ──▶ Grafana
Kamailio ──JSON-RPC─────┘         │
                                  └──▶ PostgreSQL（话单，Grafana SQL 面板 / 对账）

ua / kamailio / rtpengine / natsim ──tcpdump / sngrep──▶ pcap（按需，不常开）
```

为什么用"导出器"而不是让 Prometheus 直接抓各个组件：

- Kamailio 的指标在 RPC 里，FS 的指标在 ESL 里，Prometheus 都不会说这两种协议；
- 导出器可以顺便把 CDR 落库，实时指标和历史话单用同一份事件源，口径不会打架；
- 生产上换 HOMER/HEP 时，导出器这一层可以保留，Prometheus 侧完全不用动。

`exporter/exporter.py` 做三件事：订阅 ESL、轮询 RPC、按需写 PG。断线自动重连，PG 写失败不影响指标。

---

## 3. 实时指标清单

| 指标 | 类型 | 标签 | 含义 |
|---|---|---|---|
| `fs_active_legs` | gauge | – | 当前 leg 数；**一通呼叫 ≈ 2**，并发 ≈ 该值 / 2 |
| `fs_calls_started_total` | counter | `direction` | 新建 leg |
| `fs_calls_answered_total` | counter | `direction` | 应答 leg |
| `fs_calls_failed_total` | counter | `cause` | 未应答就结束的 leg，按 hangup cause 分 |
| `fs_call_billsec_sum/_count` | counter | – | 通话时长，用于 ACD |
| `fs_call_pdd_seconds_sum/_count` | counter | – | 接续时延，用于 PDD |
| `kam_registered_contacts` | gauge | – | 注册 contact 数 |
| `kam_registered_aors` | gauge | – | 注册用户（AoR）数 |
| `kam_sl_replies{code="4xx"}` | gauge | `code` | Kamailio 无状态响应计数（单调递增，重启归零） |
| `kam_tm_timeouts` | gauge | – | 事务超时次数 |
| `fs_esl_up` / `kam_rpc_up` | gauge | – | 采集链路健康度 |

查看：

```bash
docker compose exec -T exporter python - <<'PY'
import urllib.request
print(urllib.request.urlopen("http://127.0.0.1:9101/metrics").read().decode())
PY
```

---

## 4. PromQL 常用查询

```promql
# ASR（5 分钟窗口）
sum(rate(fs_calls_answered_total[5m]))
/
clamp_min(sum(rate(fs_calls_started_total[5m])), 0.0001)

# ACD（秒）
sum(rate(fs_call_billsec_sum[5m]))
/
clamp_min(sum(rate(fs_call_billsec_count[5m])), 0.0001)

# PDD（秒）
sum(rate(fs_call_pdd_seconds_sum[5m]))
/
clamp_min(sum(rate(fs_call_pdd_seconds_count[5m])), 0.0001)

# CPS（每秒新建呼叫）
sum(rate(fs_calls_started_total[1m]))

# 并发（近似）
fs_active_legs / 2

# 失败原因 Top
topk(5, sum by (cause) (rate(fs_calls_failed_total[5m])))

# Kamailio 5xx 增量（5 分钟）
delta(kam_sl_replies{code="5xx"}[5m])

# 注册终端数
kam_registered_contacts
```

`clamp_min` 的作用是避免分母为 0 时出现 `NaN`，看板上不会突然断线。

---

## 5. 话单与历史指标

### 表结构

`metrics/schema.sql` 建了 `call_legs` 和两个视图：

- `v_calls`：统一口径（`answered`、`pdd` 已算好）
- `v_calls_5min`：5 分钟粒度的 attempts / answered / asr / acd / pdd / mos

### 直接查

```bash
docker compose exec -T db psql -U lab -d lab
```

```sql
-- 最近 2 小时的 5 分钟汇总
SELECT * FROM v_calls_5min
WHERE bucket > now() - interval '2 hours'
ORDER BY bucket DESC;

-- 失败原因分布
SELECT hangup_cause, count(*)
FROM call_legs
WHERE start_epoch > extract(epoch FROM now()) - 3600
GROUP BY 1 ORDER BY 2 DESC;

-- 忙时分布
SELECT to_char(to_timestamp(floor(start_epoch / 3600) * 3600), 'HH24:00') AS hour,
       count(*) AS attempts
FROM v_calls
WHERE direction = 'inbound'
GROUP BY 1 ORDER BY 1;
```

### 对账口径

- 业务报表的"呼出量"通常对应 `direction='inbound'` 的 leg 数；
- 外呼系统则看 `direction='outbound'`；
- 两端对不上时，先确认是不是把 B2BUA 的两条 leg 都算进去了。

---

## 6. Grafana 面板建议

数据源已经通过 `metrics/grafana-datasources.yml` 自动注入（Prometheus + Postgres）。

建 6 个面板就够了：

| 面板 | 查询 | 用途 |
|---|---|---|
| 试呼 / 接通 / CPS | `sum(rate(fs_calls_started_total[1m]))`、`sum(rate(fs_calls_answered_total[1m]))` | 看业务量 |
| ASR / ACD / PDD | 上面三条 PromQL，用 Stat 面板 | 一眼看质量 |
| 并发 | `fs_active_legs / 2` | 容量 |
| 失败原因 Top5 | `topk(5, sum by (cause) (rate(fs_calls_failed_total[5m])))` | 定位失败类型 |
| SIP 响应码 | `kam_sl_replies` 按 code 堆叠 | 4xx/5xx 突增 |
| 最近呼叫（表） | `SELECT * FROM v_calls ORDER BY start_epoch DESC LIMIT 50` | 点进单条呼叫 |

建议把 ASR、ACD、PDD 放在最上面一行——**排障时先看这三个，再看日志**。

---

## 7. 告警规则

`metrics/alerts.yml` 里已经给了 6 条，阈值按实验室规模设的：

| 告警 | 条件 | 生产调整建议 |
|---|---|---|
| ExporterDown | 采集器掉线 1 分钟 | 不变，这是元告警 |
| NoRegisteredEndpoints | 注册数 < 1 持续 2 分钟 | 按业务低谷调整，或改成"环比掉 50%" |
| Sip5xxSpike | 5 分钟 5xx 增量 > 5 | 按 CPS 放大，例如 CPS 的 1% |
| CallSetupFailureHigh | 有流量且 ASR < 30% | 按线路基线调，通常 40–60% |
| PddHigh | 平均 PDD > 3 秒 | 国内通常 < 1 秒，跨境可放宽 |
| MediaTimeoutSpike | 5 分钟媒体超时 > 3 | 按并发比例设 |

生产上还建议加：

- 证书到期（`probe_ssl_earliest_cert_expiry < 30 天`）
- 中继并发占用率 > 80%
- 单条线路 ASR 环比下跌 30%
- CDR 入库延迟（`now() - max(inserted_at)`）

---

## 8. 指标 → 故障的映射

| 指标现象 | 先怀疑 | 下一步 |
|---|---|---|
| ASR 骤降 + 5xx 上升 | 上游中继/后端容量 | 抓 503 来源，看 `Server` 头 |
| ASR 骤降 + 4xx 上升 | 鉴权、号码格式、编码（488） | 抓 401/403/488，看 SDP 编码 |
| PDD 上升但 ASR 正常 | DNS、鉴权往返、上游慢 | 看 INVITE 到 100/180 的间隔 |
| ACD 骤降 | 早挂、媒体不通、ACK 丢失 | 抓 BYE 方向，看是否 32 秒 |
| ACD 骤升 | 挂断信令丢失、leg 泄漏 | 看 `fs_active_legs` 是否只增不减 |
| 并发高 + 503 | 容量打满 | 看 `max-sessions`、中继并发 |
| 注册数骤降 | 注册过期、NAT、鉴权失败 | `ul.dump`，抓 REGISTER 往返 |
| MOS 下降 | 丢包、抖动、转码 | `tshark -z rtp,streams` 看丢包 |
| 媒体超时增多 | NAT/RTPengine/端口段 | 对照 F1/F6 的现象 |
| CPS 正常但并发不降 | 呼叫不释放 | 查 BYE 是否透传、FS leg 是否泄漏 |

---

## 9. 从实验室到生产

这套采集链路可以原样搬到生产，但要做四件事：

1. **开鉴权**：`auth_db` + `subscriber` 表，`REGISTER` 和 `INVITE` 都走 `auth_check`；
   否则任何人都能注册、打免费电话。
2. **换共享存储**：`usrloc` 改 `db_mode=2`，多节点共享注册；导出器改成查 DB 或走 RPC 聚合。
3. **上 HEP/HOMER**：每台节点跑 `heplify`，把信令送到 HOMER，按 Call-ID 全链路检索。
   这是生产排障和实验室最大的差别——你不可能在现网每台机器上 `tcpdump`。
4. **定保留期**：Prometheus 原始指标 15–30 天，CDR 至少 6 个月（合规要求可能更久），
   pcap 只在故障工单里短期保留并脱敏。

指标口径一旦定了，就不要在报表、监控、对账三处各算一套——**以 CDR 为准，抓包只用来核对**。
