# 终端镜像：baresip（脚本化软电话）+ SIPp（压测/造包）
FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      baresip-core baresip sip-tester tcpdump iproute2 procps \
 && rm -rf /var/lib/apt/lists/*

COPY ua/config /etc/baresip/config

EXPOSE 5060/udp

CMD ["baresip", "-f", "/etc/baresip"]
