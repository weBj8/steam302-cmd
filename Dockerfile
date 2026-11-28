# syntax=docker/dockerfile:1

FROM docker.io/library/caddy:2-alpine AS caddy

FROM docker.io/library/debian:trixie-slim

ARG PUID=1000
ARG PGID=1000
ARG DEBIAN_FRONTEND=noninteractive

LABEL org.opencontainers.image.title="steam302-cmd" \
      org.opencontainers.image.description="SteamCMD + Source Dedicated Server runtime with built-in Steamcommunity 302 SNI-fronting proxy and CN CDN optimizer" \
      org.opencontainers.image.source="https://github.com/weBj8/steam302-cmd" \
      org.opencontainers.image.licenses="MIT"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Install latest Steam302 proxy tools + 32/64-bit SteamCMD & Source DS (Garry's Mod, etc.) runtime deps
RUN dpkg --add-architecture i386 \
 && apt-get update \
 && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      bind9-dnsutils \
      bzip2 \
      ca-certificates \
      curl \
      gosu \
      gzip \
      lib32gcc-s1 \
      lib32stdc++6 \
      lib32z1 \
      libc6:i386 \
      libcurl3t64-gnutls:i386 \
      libcurl4t64:i386 \
      libfontconfig1 \
      libfontconfig1:i386 \
      libncurses6:i386 \
      libnss3-tools \
      libsdl2-2.0-0:i386 \
      libtinfo6:i386 \
      locales \
      openssl \
      procps \
      tar \
      tini \
      xz-utils \
 && sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen \
 && locale-gen \
 && groupadd -g "${PGID}" steam \
 && useradd -u "${PUID}" -g "${PGID}" -m -s /bin/bash steam \
 && rm -rf /var/lib/apt/lists/*

COPY --from=caddy /usr/bin/caddy /usr/local/bin/caddy

ENV LANG=en_US.UTF-8 \
    LANGUAGE=en_US:en \
    LC_ALL=en_US.UTF-8 \
    USER=steam \
    HOME=/home/steam \
    STEAMCMDDIR=/opt/steamcmd \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt

# Bust cache here when requested so monthly builds always fetch latest SteamCMD & steamclient.so
ARG CACHEBUST=1

RUN mkdir -p /opt/steamcmd \
 && curl -fsSL "https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz" \
    | tar -xzf - -C /opt/steamcmd \
 && chown -R steam:steam /opt/steamcmd \
 && gosu steam /opt/steamcmd/steamcmd.sh +quit \
 && printf '#!/usr/bin/env bash\nif [[ -S /run/steam302-caddy.sock ]]; then\n  unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY\nfi\nexec /opt/steamcmd/steamcmd.sh "$@"\n' > /usr/local/bin/steamcmd \
 && chmod +x /usr/local/bin/steamcmd \
 && ln -s /opt/steamcmd /home/steam/steamcmd \
 && mkdir -p /home/steam/.steam/sdk32 /home/steam/.steam/sdk64 /root/.steam/sdk32 /root/.steam/sdk64 \
 && ln -s /opt/steamcmd/linux32/steamclient.so /home/steam/.steam/sdk32/steamclient.so \
 && ln -s /opt/steamcmd/linux32/steamclient.so /home/steam/.steam/sdk32/steamservice.so \
 && ln -s /opt/steamcmd/linux64/steamclient.so /home/steam/.steam/sdk64/steamclient.so \
 && ln -s /opt/steamcmd/linux64/steamclient.so /home/steam/.steam/sdk64/steamservice.so \
 && ln -s /opt/steamcmd/linux32/steamclient.so /root/.steam/sdk32/steamclient.so \
 && ln -s /opt/steamcmd/linux64/steamclient.so /root/.steam/sdk64/steamclient.so \
 && ln -s /opt/steamcmd/linux32/steamclient.so /usr/lib/i386-linux-gnu/steamclient.so \
 && ln -s /opt/steamcmd/linux64/steamclient.so /usr/lib/x86_64-linux-gnu/steamclient.so \
 && chown -R steam:steam /home/steam

COPY caddy/Caddyfile /etc/steam302/Caddyfile
COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY scripts/healthcheck.sh /usr/local/bin/healthcheck.sh
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh

WORKDIR /home/steam

HEALTHCHECK --interval=60s --timeout=10s --start-period=15s --retries=3 \
  CMD ["/usr/local/bin/healthcheck.sh"]

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint.sh"]
CMD ["+help", "+quit"]
