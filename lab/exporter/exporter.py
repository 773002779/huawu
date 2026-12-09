#!/usr/bin/env python3
"""
VoIP 指标导出器（实验室版）

数据源：
  1. FreeSWITCH ESL —— 实时通道数、呼叫建立/应答/失败、通话时长、PDD
  2. Kamailio JSON-RPC —— 注册数、SIP 响应码分布、事务超时
  3. PostgreSQL —— 话单落库（可选，失败不影响指标）

输出：
  http://0.0.0.0:9101/metrics   Prometheus 文本格式
  http://0.0.0.0:9101/healthz   健康检查

设计取舍：
  - 只依赖 psycopg，不引入 prometheus_client，方便在受限环境跑。
  - ESL 断线自动重连；RPC 失败只降级，不退出。
  - 一个进程同时提供实时指标和话单入库，避免再维护一套采集链路。
"""

import json
import os
import re
import socket
import threading
import time
import traceback
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FS_HOST = os.getenv("FS_HOST", "freeswitch")
FS_PORT = int(os.getenv("FS_PORT", "8021"))
FS_PASS = os.getenv("FS_PASS", "ClueCon")
KAM_RPC = os.getenv("KAM_RPC", "http://kamailio:8080/RPC")
PG_DSN = os.getenv("PG_DSN", "")
SCRAPE = float(os.getenv("SCRAPE_INTERVAL", "10"))
PORT = int(os.getenv("EXPORTER_PORT", "9101"))
LABEL_RE = re.compile(r"[^a-zA-Z0-9_.:/-]")

lock = threading.Lock()
counters = {}      # (name, ((k, v), ...)) -> float
gauges = {}        # name -> float
hist = {}          # name -> (sum, count)
legs = {}          # uuid -> dict
fs_up = False
kam_up = False


def _san(v):
    return LABEL_RE.sub("_", str(v))[:64]


def add_counter(name, labels=None, value=1.0):
    key = (name, tuple(sorted((labels or {}).items())))
    with lock:
        counters[key] = counters.get(key, 0.0) + value


def set_gauge(name, value):
    with lock:
        gauges[name] = float(value)


def observe(name, value):
    with lock:
        total, count = hist.get(name, (0.0, 0))
        hist[name] = (total + float(value), count + 1)


# --------------------------------------------------------------------------
# FreeSWITCH ESL
# --------------------------------------------------------------------------
def read_frame(fp):
    headers = {}
    while True:
        line = fp.readline()
        if not line:
            raise ConnectionError("esl eof")
        line = line.decode("utf-8", "replace").strip()
        if line == "":
            break
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    length = int(headers.get("content-length") or 0)
    body = fp.read(length) if length else b""
    if body:
        for line in body.decode("utf-8", "replace").splitlines():
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()
    return headers


def fnum(h, key, default=0.0):
    try:
        return float(h.get(key) or default)
    except (TypeError, ValueError):
        return default


def _to_num(v):
    # Kamailio JSON-RPC 不同版本的数值字段可能带字符串形式，统一容错
    try:
        return float(v)
    except (TypeError, ValueError):
        return 0.0


def handle_event(h):
    name = h.get("event-name", "")
    uid = h.get("unique-id", "")
    if not uid:
        return

    if name == "CHANNEL_CREATE":
        direction = h.get("call-direction", "") or ""
        with lock:
            legs[uid] = {
                "direction": direction,
                "caller": h.get("caller-caller-id-number", "") or "",
                "callee": h.get("caller-destination-number", "") or "",
                "start": fnum(h, "variable_start_epoch", time.time()),
                "answer": 0.0,
            }
            gauges["fs_active_legs"] = float(len(legs))
        add_counter("fs_calls_started_total", {"direction": direction})

    elif name == "CHANNEL_ANSWER":
        with lock:
            leg = legs.get(uid)
            if leg is not None:
                leg["answer"] = fnum(h, "variable_answer_epoch", time.time())
                direction = leg["direction"]
            else:
                direction = ""
        add_counter("fs_calls_answered_total", {"direction": direction})

    elif name == "CHANNEL_HANGUP_COMPLETE":
        with lock:
            leg = legs.pop(uid, None)
            gauges["fs_active_legs"] = float(len(legs))
        direction = (leg or {}).get("direction", "")
        start = (leg or {}).get("start") or fnum(h, "variable_start_epoch")
        answer = (leg or {}).get("answer") or fnum(h, "variable_answer_epoch")
        end = fnum(h, "variable_end_epoch", time.time())
        billsec = fnum(h, "variable_billsec", max(0.0, end - (answer or start)))
        cause = h.get("variable_hangup_cause", "") or "UNKNOWN"

        if answer and start:
            observe("fs_call_billsec", billsec)
            observe("fs_call_pdd_seconds", max(0.0, answer - start))
        else:
            add_counter("fs_calls_failed_total", {"cause": cause})

        store_cdr(uid, direction, start, answer, end, billsec, h)


def esl_worker():
    global fs_up
    while True:
        sock = None
        try:
            sock = socket.create_connection((FS_HOST, FS_PORT), timeout=10)
            sock.settimeout(None)
            fp = sock.makefile("rb")
            read_frame(fp)                                   # auth/request
            sock.sendall(f"auth {FS_PASS}\n\n".encode())
            read_frame(fp)                                   # command/reply
            sock.sendall(b"event plain CHANNEL_CREATE CHANNEL_ANSWER CHANNEL_HANGUP_COMPLETE\n\n")
            read_frame(fp)
            fs_up = True
            set_gauge("fs_esl_up", 1)
            while True:
                handle_event(read_frame(fp))
        except Exception as exc:  # noqa: BLE001
            fs_up = False
            set_gauge("fs_esl_up", 0)
            print(f"[esl] reconnect: {exc}", flush=True)
            time.sleep(5)
        finally:
            try:
                if sock:
                    sock.close()
            except OSError:
                pass


# --------------------------------------------------------------------------
# Kamailio JSON-RPC
# --------------------------------------------------------------------------
def rpc(method, params=None):
    payload = json.dumps(
        {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or []}
    ).encode()
    req = urllib.request.Request(
        KAM_RPC, data=payload, headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(req, timeout=5) as resp:
        data = json.loads(resp.read().decode())
    if "error" in data:
        raise RuntimeError(data["error"])
    return data.get("result")


def count_list_key(obj, key):
    total = 0
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k == key and isinstance(v, list):
                total += len(v)
            else:
                total += count_list_key(v, key)
    elif isinstance(obj, list):
        for item in obj:
            total += count_list_key(item, key)
    return total


def rpc_worker():
    global kam_up
    while True:
        try:
            dump = rpc("ul.dump")
            contacts = count_list_key(dump, "Contacts")
            aors = count_list_key(dump, "AoRs")
            set_gauge("kam_registered_contacts", contacts)
            set_gauge("kam_registered_aors", aors)

            sl = rpc("sl.stats") or {}
            for code in ("1xx", "2xx", "3xx", "4xx", "5xx", "6xx"):
                value = _to_num(sl.get(f"{code}_replies", 0))
                set_gauge(f'kam_sl_replies{{code="{code}"}}', value)

            tm = rpc("tm.stats") or {}
            set_gauge("kam_tm_timeouts", _to_num(tm.get("timeouts", 0)))
            set_gauge("kam_rpc_up", 1)
            kam_up = True
        except Exception as exc:  # noqa: BLE001
            kam_up = False
            set_gauge("kam_rpc_up", 0)
            print(f"[rpc] {exc}", flush=True)
        time.sleep(SCRAPE)


# --------------------------------------------------------------------------
# 话单入库
# --------------------------------------------------------------------------
def store_cdr(uid, direction, start, answer, end, billsec, h):
    if not PG_DSN:
        return
    try:
        import psycopg

        with psycopg.connect(PG_DSN, connect_timeout=3) as conn:
            with conn.cursor() as cur:
                cur.execute(
                    """
                    INSERT INTO call_legs
                      (uuid, direction, caller, callee, start_epoch, answer_epoch,
                       end_epoch, billsec, hangup_cause, sip_term_status,
                       read_codec, write_codec, mos)
                    VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)
                    ON CONFLICT (uuid) DO NOTHING
                    """,
                    (
                        uid,
                        direction,
                        h.get("caller-caller-id-number", ""),
                        h.get("caller-destination-number", ""),
                        start,
                        answer or 0,
                        end, 
                        int(billsec),
                        h.get("variable_hangup_cause", ""),
                        h.get("variable_sip_term_status", ""),
                        h.get("variable_read_codec", ""),
                        h.get("variable_write_codec", ""),
                        fnum(h, "variable_rtp_audio_in_mos", 0) or None,
                    ),
                )
            conn.commit()
    except Exception as exc:  # noqa: BLE001
        print(f"[cdr] {exc}", flush=True)


# --------------------------------------------------------------------------
# HTTP /metrics
# --------------------------------------------------------------------------
def render_metrics():
    lines = []
    with lock:
        counters_snapshot = dict(counters)
        gauges_snapshot = dict(gauges)
        hist_snapshot = dict(hist)

    lines.append("# TYPE exporter_up gauge")
    lines.append("exporter_up 1")

    for (name, labels), value in sorted(counters_snapshot.items()):
        if labels:
            lbl = ",".join(f'{k}="{_san(v)}"' for k, v in labels)
            lines.append(f"{name}{{{lbl}}} {value}")
        else:
            lines.append(f"{name} {value}")

    for name, value in sorted(gauges_snapshot.items()):
        if "{" in name:
            lines.append(f"{name} {value}")
        else:
            lines.append(f"{name} {value}")

    for name, (total, count) in sorted(hist_snapshot.items()):
        lines.append(f"{name}_sum {total}")
        lines.append(f"{name}_count {count}")

    return "\n".join(lines) + "\n"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        if self.path.startswith("/metrics"):
            body = render_metrics().encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path.startswith("/healthz"):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok\n")
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *_args):
        pass


def main():
    threading.Thread(target=esl_worker, daemon=True).start()
    threading.Thread(target=rpc_worker, daemon=True).start()
    print(f"exporter listening on :{PORT}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    try:
        main()
    except Exception:  # noqa: BLE001
        traceback.print_exc()
        raise
