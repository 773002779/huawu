# RTPengine 实验镜像：Debian 12 官方仓库（bookworm 版本 10.5.x）
# 用户态运行：容器里加载不了内核模块，用 --table=-1 关掉内核转发。
# 不要加 --no-fallback：它的意思是"没有内核模块就拒绝启动"。
FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      rtpengine rtpengine-utils tcpdump iproute2 iptables \
 && update-alternatives --set iptables /usr/sbin/iptables-legacy \
 && update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy \
 && rm -rf /var/lib/apt/lists/*

EXPOSE 22222/udp
EXPOSE 30000-30100/udp

CMD ["rtpengine", "--interface=172.20.0.30", "--listen-ng=172.20.0.30:22222", \
     "--port-min=30000", "--port-max=30100", "--log-level=6", "--foreground", "--table=-1"]
