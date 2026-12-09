-- 话单表：一条 leg 一行。B2BUA 场景下一通呼叫通常有两行（inbound + outbound）。
-- 业务上"试呼数"取 direction='inbound' 的行数。

CREATE TABLE IF NOT EXISTS call_legs (
  uuid            TEXT PRIMARY KEY,
  direction       TEXT        NOT NULL DEFAULT '',
  caller          TEXT,
  callee          TEXT,
  start_epoch     DOUBLE PRECISION,
  answer_epoch    DOUBLE PRECISION DEFAULT 0,
  end_epoch       DOUBLE PRECISION,
  billsec         INTEGER     DEFAULT 0,
  hangup_cause    TEXT,
  sip_term_status TEXT,
  read_codec      TEXT,
  write_codec     TEXT,
  mos             DOUBLE PRECISION,
  inserted_at     TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_call_legs_start ON call_legs (start_epoch);
CREATE INDEX IF NOT EXISTS idx_call_legs_dir   ON call_legs (direction, start_epoch);

-- 统一口径的呼叫视图
CREATE OR REPLACE VIEW v_calls AS
SELECT
  uuid,
  direction,
  caller,
  callee,
  start_epoch,
  NULLIF(answer_epoch, 0)                                AS answer_epoch,
  end_epoch,
  billsec,
  (COALESCE(answer_epoch, 0) > 0)                        AS answered,
  CASE WHEN COALESCE(answer_epoch, 0) > 0
       THEN answer_epoch - start_epoch END               AS pdd,
  hangup_cause,
  sip_term_status,
  read_codec,
  write_codec,
  mos
FROM call_legs;

-- 5 分钟粒度汇总，给 Grafana 的 SQL 面板用
CREATE OR REPLACE VIEW v_calls_5min AS
SELECT
  to_timestamp(floor(start_epoch / 300) * 300)           AS bucket,
  count(*)                                               AS attempts,
  count(*) FILTER (WHERE answered)                        AS answered,
  round((count(*) FILTER (WHERE answered))::numeric
        / NULLIF(count(*), 0), 4)                        AS asr,
  round(avg(billsec) FILTER (WHERE answered)::numeric, 1) AS acd_sec,
  round(avg(pdd) FILTER (WHERE answered)::numeric, 3)     AS pdd_sec,
  round(avg(mos) FILTER (WHERE mos IS NOT NULL)::numeric, 2) AS mos
FROM v_calls
WHERE direction = 'inbound'
GROUP BY 1
ORDER BY 1;
