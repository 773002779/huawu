# 指标导出器：FreeSWITCH ESL + Kamailio JSON-RPC + 话单入库 + /metrics
FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1

RUN pip install --no-cache-dir 'psycopg[binary]'

WORKDIR /app
COPY exporter/exporter.py /app/exporter.py

EXPOSE 9101
CMD ["python", "/app/exporter.py"]
