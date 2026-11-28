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

## Configuration (Environment Variables)

| Variable | Default | Description |
| --- | --- | --- |
| `STEAM302_ENABLE` | `true` | Enable local Steam302 reverse proxy and `/etc/hosts` routing |
| `STEAM302_LISTEN_IP` | `127.0.0.1` | Loopback IP to bind (`127.0.0.2` if using `--network host` with `:443` occupied) |
| `STEAM302_PROBE_CN_CDN` | `auto` | `auto` (enabled when `<100ms` to `223.5.5.5`), `true`, or `false` — probes live IPs for domestic Steam CDNs every 30m |
| `STEAM302_UPSTREAM_SNI` | `steamcdn-a.akamaihd.net` | Unblocked Akamai SNI used for upstream TLS connections |
| `STEAM302_EXTRA_DOMAINS` | *(empty)* | Extra space/comma-separated Akamai Steam domains to proxy |
| `STEAM302_IP_VERSIONS` | `ipv4` | IP versions resolved for Akamai edge pools (`ipv4`, `ipv6`, or `ipv4 ipv6`) |
| `PUID` / `PGID` | `1000` / `1000` | UID/GID for the unprivileged `steam` runtime user |
| `RUN_AS_ROOT` | `false` | Keep running command as `root` instead of dropping to `steam` |
| `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` *(or lowercase)* | *(empty)* | Optional upstream forward proxy (`http://`, `https://`, `socks5://`, `socks5h://`) used **after** Caddy with Akamai SNI fronting for Steam API/community traffic, and exported only as `https_proxy`/`HTTPS_PROXY` for child processes so `srcds` Steam CM (`*.steamserver.net`) broadcasts the proxy's public IP while plain-HTTP SteamPipe/Workshop CDN downloads (and their 302 redirects) stay direct. `steamcmd` itself runs without proxy env vars when Caddy is active, and SteamPipe/Workshop/CDN hosts (`*.steamcontent.com`, `*.steamusercontent.com`, `*.steamstatic.com`, `steampipe.akamaized.net`, CN CDNs) are added to `NO_PROXY`/`no_proxy`. |

## Local Smoke Test & Troubleshooting

```bash
./scripts/smoke-test.sh
```

> **Note for Docker Engine 29.4.2 (`CreateBoundSocket: failed to create socket, error (38)`)**: Docker 29.4.2 briefly blocked 32-bit `socketcall` in its default seccomp profile (`moby/moby#52506`). Upgrade Docker Engine or pass `--security-opt seccomp=unconfined` to `docker run`.
