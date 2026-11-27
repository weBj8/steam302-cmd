# steam302-cmd

Docker image integrating **Steamcommunity 302** features with **SteamCMD** and **Source Dedicated Server** (`srcds_run` / Garry's Mod) runtime libraries for reliable Steam connectivity in Mainland China.

## How It Works (Long-Term Reliability)

Instead of relying on static `hosts` IPs or short-lived certificates that break after days, the container runs a transparent local stack at startup:

1. **Dynamic Akamai SNI-Fronting Proxy (`Caddy 2`)**: Redirects blocked/throttled Steam domains (`steamcommunity.com`, `api.steampowered.com`, `store.steampowered.com`, `images.steamusercontent.com`, `*.akamai.steamstatic.com`, `steamcdn-a.akamaihd.net`, `media.steampowered.com`, etc.) to `127.0.0.1:443`. Caddy dynamically resolves 4 unblocked Akamai edge pools every 5 minutes using local geo-DNS (with automatic public DNS fallback if system DNS is broken) and unblocked Akamai TLS SNI—while keeping full upstream TLS certificate verification.
2. **Auto-Renewing Local CA & SAN Certificates**: Generates a unique 10-year Root CA (installed into both system `ca-certificates` and NSS DBs) and a 397-day RSA-2048 SAN leaf certificate at container startup, automatically renewing and hot-reloading Caddy in the background if a server runs continuously for months or years.
3. **Live Domestic Steam CDN Probing**: Queries clean DNS and TCP-probes domestic Steam download CDNs (`dl.steam.clngaa.com`, `st.dl.eccdnx.com`, `xz.pphimalayanrt.com`, `gstore.val.manlaxy.com`, etc.) at startup and every 30 minutes to avoid dead ISP/campus DNS cache entries.
4. **Source Dedicated Server Ready**: Ships on `debian:trixie-slim` with 32-bit/64-bit `steamclient.so` SDK symlinks and `srcds` libraries (`libtinfo6:i386`, `libcurl4t64:i386`, `libcurl3t64-gnutls:i386`, `libsdl2-2.0-0:i386`, `lib32stdc++6`) preconfigured.

## Usage

### 1. Run SteamCMD directly

```bash
docker run --rm -v ./gmod-server:/data ghcr.io/webj8/steam302-cmd:latest \
  +force_install_dir /data \
  +login anonymous \
  +app_update 4020 validate \
  +quit
```

### 2. Run a Garry's Mod Dedicated Server (with Workshop Collection)

```bash
docker run -d --name gmod \
  -p 27015:27015/tcp \
  -p 27015:27015/udp \
  -v ./gmod-server:/data \
  ghcr.io/webj8/steam302-cmd:latest \
  bash -ec '
    steamcmd +force_install_dir /data +login anonymous +app_update 4020 validate +quit
    cd /data
    exec ./srcds_run -game garrysmod -norestart -port 27015 \
      +maxplayers 16 +gamemode sandbox +map gm_construct \
      +host_workshop_collection YOUR_COLLECTION_ID \
      +sv_setsteamaccount YOUR_GSLT_TOKEN
  '
```

### 3. Run Standalone Caddy-Only 302 Proxy (Forward + Reverse)

Use the lightweight `:caddy` image (`Dockerfile.caddy`, built with `caddyserver/forwardproxy` on `caddy:2-alpine`) to host the Steamcommunity 302 proxy as an `HTTP_PROXY`/`HTTPS_PROXY` upstream for the full image (or as a standalone `:80`/`:443` reverse proxy):

```bash
docker run -d --name steam302-caddy \
  -p 8080:8080 \
  -p 80:80 \
  -p 443:443 \
  -v ./certs:/etc/steam302/certs \
  ghcr.io/webj8/steam302-cmd:caddy
```

Or start it with the included sample Compose file (`docker compose -f docker-compose.caddy.yml up -d`).

Point the full `steam302-cmd:latest` image at it via `http_proxy`/`https_proxy`:

```bash
docker run --rm \
  --add-host=host.docker.internal:host-gateway \
  -e http_proxy=http://host.docker.internal:8080 \
  -e https_proxy=http://host.docker.internal:8080 \
  ghcr.io/webj8/steam302-cmd:latest +login anonymous +quit
```

- **With `STEAM302_ENABLE=true` (default on `:latest`)**: the full image's local Caddy tunnels Steam API/community traffic through `:8080` (`CONNECT *.akamaihd.net.edgesuite.net:443` with SNI fronting) without needing CA cert sharing, while bulk CDN/Workshop downloads stay direct.
- **With `STEAM302_ENABLE=false` (or any generic `HTTP_PROXY`/`HTTPS_PROXY` client)**: `:8080` intercepts Steam domains via `/etc/hosts` and routes them through `:caddy`'s own 302 SNI-fronting reverse proxy (`:443`/`:80`). Trust `./certs/ca.crt` on the client (or set `STEAM302_PROXY_302_INTERCEPT=false` for transparent passthrough on unblocked hosts).
- **Authentication**: set both `STEAM302_PROXY_USER` and `STEAM302_PROXY_PASS` when exposing `:8080` outside a private network (`http://user:pass@host:8080`).
- **Custom TLS certs**: mount `steam302.crt` and `steam302.key` (without `ca.key`) into `/etc/steam302/certs` (read-only `:ro` mounts are supported).

## Configuration (Environment Variables)

| Variable | Default | Description |
| --- | --- | --- |
| `STEAM302_ENABLE` | `true` | Enable local Steam302 reverse proxy and `/etc/hosts` routing (`:latest` only) |
| `STEAM302_LISTEN_IP` | `127.0.0.1` (`0.0.0.0` in `:caddy`) | IP to bind (`127.0.0.2` if using `--network host` with `:443` occupied) |
| `STEAM302_PROXY_PORT` | `8080` | Forward proxy (`HTTP_PROXY`/`HTTPS_PROXY`) listen port (`:caddy` only) |
| `STEAM302_PROXY_302_INTERCEPT` | `true` | Route Steam domains hitting the `:caddy` forward proxy through its local 302 reverse proxy (`:caddy` only) |
| `STEAM302_PROXY_USER` / `STEAM302_PROXY_PASS` | *(empty)* | Optional Basic auth credentials for the `:caddy` forward proxy (set both together) |
| `STEAM302_PROBE_CN_CDN` | `auto` | `auto` (enabled when `<100ms` to `223.5.5.5`), `true`, or `false` — probes live IPs for domestic Steam CDNs every 30m (`:latest` only) |
| `STEAM302_UPSTREAM_SNI` | `steamcdn-a.akamaihd.net` | Unblocked Akamai SNI used for upstream TLS connections |
| `STEAM302_EXTRA_DOMAINS` | *(empty)* | Extra space/comma-separated Akamai Steam domains to include in SAN cert, `/etc/hosts`, and forward-proxy 302 ACL |
| `STEAM302_IP_VERSIONS` | `ipv4` | IP versions resolved for Akamai edge pools (`ipv4`, `ipv6`, or `ipv4 ipv6`) |
| `PUID` / `PGID` | `1000` / `1000` | UID/GID for the unprivileged `steam` runtime user (`:latest` only) |
| `RUN_AS_ROOT` | `false` | Keep running command as `root` instead of dropping to `steam` (`:latest` only) |
| `HTTP_PROXY` / `HTTPS_PROXY` *(or lowercase)* | *(empty)* | Optional upstream forward proxy (`http://`, `https://`, `socks5://`, `socks5h://`) used **after** Caddy with Akamai SNI fronting for Steam API/community traffic. Workshop/CDN hosts (`steamcdn-a.akamaihd.net`, `*.steamusercontent.com`, `*.steamcontent.com`, `*.akamai.steamstatic.com`, CN CDNs) stay direct, and Steam302 + CDN domains are added to `NO_PROXY`/`no_proxy` in `:latest` so container apps hit Caddy first while non-Steam traffic keeps using the proxy. |

## Local Smoke Test & Troubleshooting

```bash
./scripts/smoke-test.sh
./scripts/smoke-test-caddy.sh
```

> **Note for Docker Engine 29.4.2 (`CreateBoundSocket: failed to create socket, error (38)`)**: Docker 29.4.2 briefly blocked 32-bit `socketcall` in its default seccomp profile (`moby/moby#52506`). Upgrade Docker Engine or pass `--security-opt seccomp=unconfined` to `docker run`.
