# Kamailio 实验镜像：Debian 12 + Kamailio 5.8 官方仓库
# 选择 5.8 而不是 Debian 自带的 5.6，是为了和主流生产版本贴近；
# 仓库可用性已确认（deb.kamailio.org/kamailio58 bookworm）。
FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN printf '%s\n' \
      'wireshark-common wireshark-common/install-setuid boolean false' \
      | debconf-set-selections 2>/dev/null || true

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg openssl faketime iproute2 iptables \
      tcpdump sngrep tshark procps \
 && curl -fsSL https://deb.kamailio.org/kamailiodebkey.gpg \
      | gpg --dearmor -o /usr/share/keyrings/kamailio.gpg \
 && echo 'deb [signed-by=/usr/share/keyrings/kamailio.gpg] http://deb.kamailio.org/kamailio58 bookworm main' \
      > /etc/apt/sources.list.d/kamailio.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      kamailio kamailio-extra-modules kamailio-tls-modules kamailio-utils-modules \
 && update-alternatives --set iptables /usr/sbin/iptables-legacy \
 && update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy \
 && mkdir -p /etc/kamailio/tls \
 && cd /etc/kamailio/tls \
 && openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
      -keyout kamailio.key -out kamailio.crt \
      -subj '/CN=lab.local' \
      -addext 'subjectAltName=IP:172.20.0.10,DNS:lab.local,DNS:kamailio' \
 && rm -rf /var/lib/apt/lists/*

COPY kamailio/kamailio.cfg     /etc/kamailio/kamailio.cfg
COPY kamailio/dispatcher.list  /etc/kamailio/dispatcher.list

EXPOSE 5060/udp 5060/tcp 5061/tcp 8080/tcp

CMD ["kamailio", "-DD", "-E", "-f", "/etc/kamailio/kamailio.cfg"]
