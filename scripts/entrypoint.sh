#!/usr/bin/env bash
set -euo pipefail

STEAM302_ENABLE="${STEAM302_ENABLE:-true}"
STEAM302_LISTEN_IP="${STEAM302_LISTEN_IP:-127.0.0.1}"
STEAM302_PROBE_CN_CDN="${STEAM302_PROBE_CN_CDN:-auto}"
STEAM302_CERT_DIR="/etc/steam302/certs"
STEAM302_CADDY_SOCK="/run/steam302-caddy.sock"

DEFAULT_DOMAINS=(
  steamcommunity.com
  www.steamcommunity.com
  api.steampowered.com
  store.steampowered.com
  login.steampowered.com
  help.steampowered.com
  checkout.steampowered.com
  partner.steamgames.com
  steam-chat.com
  images.steamusercontent.com
  steamuserimages-a.akamaihd.net
  steamcdn-a.akamaihd.net
  media.steampowered.com
  store.akamai.steamstatic.com
  community.akamai.steamstatic.com
  shared.akamai.steamstatic.com
  clan.akamai.steamstatic.com
  avatars.akamai.steamstatic.com
  cdn.akamai.steamstatic.com
)

CN_CDN_DOMAINS=(
  dl.steam.clngaa.com
  dl1.steam.clngaa.com
  st.dl.eccdnx.com
  xz.pphimalayanrt.com
  gstore.val.manlaxy.com
  gstore.val.smogfly.com
)

log() {
  printf '[steam302] %s\n' "$*" >&2
}

build_domain_list() {
  local extra="${STEAM302_EXTRA_DOMAINS:-}"
  extra="${extra//,/ }"
  printf '%s\n' "${DEFAULT_DOMAINS[@]}" ${extra} | awk 'NF && !seen[$0]++'
}

import_nss_ca() {
  local nss_dir="$1"
  local ca_file="$2"
  local owner="$3"
  mkdir -p "$nss_dir"
  if [[ ! -f "${nss_dir}/cert9.db" ]]; then
    certutil -d "sql:${nss_dir}" -N --empty-password >/dev/null 2>&1 || true
  fi
  certutil -d "sql:${nss_dir}" -D -n "Steam302 Root CA" >/dev/null 2>&1 || true
  certutil -d "sql:${nss_dir}" -A -t "C,," -n "Steam302 Root CA" -i "$ca_file" >/dev/null 2>&1 || true
  if [[ -n "$owner" ]]; then
    chown -R "$owner" "$(dirname "$nss_dir")" 2>/dev/null || true
  fi
}

ensure_certs() {
  CERT_RENEWED=0
  mkdir -p "$STEAM302_CERT_DIR"
  chmod 700 "$STEAM302_CERT_DIR"
  local ca_key="${STEAM302_CERT_DIR}/ca.key"
  local ca_crt="${STEAM302_CERT_DIR}/ca.crt"
  local leaf_key="${STEAM302_CERT_DIR}/steam302.key"
  local leaf_crt="${STEAM302_CERT_DIR}/steam302.crt"
  local domains_sig_file="${STEAM302_CERT_DIR}/domains.sha256"

  local domains
  domains="$(build_domain_list)"
  local current_sig
  current_sig="$(printf '%s\n' "$domains" | sha256sum | awk '{print $1}')"

  # 10-year local Root CA; regenerate if missing or <90 days left
  if [[ ! -f "$ca_key" || ! -f "$ca_crt" ]] || ! openssl x509 -checkend 7776000 -noout -in "$ca_crt" >/dev/null 2>&1; then
    log "Generating local Steam302 Root CA..."
    openssl genrsa -out "$ca_key" 2048 2>/dev/null
    openssl req -x509 -new -nodes -key "$ca_key" -sha256 -days 3650 \
      -subj "/CN=Steam302 Local Root CA/O=Steam302" \
      -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -out "$ca_crt" 2>/dev/null
    rm -f "$leaf_crt"
  fi

  # Install Root CA into system OpenSSL/GnuTLS store and NSS stores
  if ! cmp -s "$ca_crt" /usr/local/share/ca-certificates/steam302-ca.crt 2>/dev/null; then
    cp "$ca_crt" /usr/local/share/ca-certificates/steam302-ca.crt
    chmod 644 /usr/local/share/ca-certificates/steam302-ca.crt
    update-ca-certificates >/dev/null 2>&1
    import_nss_ca "/etc/pki/nssdb" "$ca_crt" ""
    import_nss_ca "/home/steam/.pki/nssdb" "$ca_crt" "steam:steam"
  fi

  # 397-day RSA-2048 SAN leaf cert; regenerate if missing, SAN changed, or <30 days left
  local prev_sig=""
  [[ -f "$domains_sig_file" ]] && prev_sig="$(cat "$domains_sig_file")"
  if [[ ! -f "$leaf_key" || ! -f "$leaf_crt" || "$current_sig" != "$prev_sig" ]] \
    || ! openssl x509 -checkend 2592000 -noout -in "$leaf_crt" >/dev/null 2>&1; then
    log "Generating SAN leaf certificate (valid 397 days)..."
    local san_list="DNS:*.steamcommunity.com,DNS:*.akamai.steamstatic.com"
    while IFS= read -r d; do
      [[ -n "$d" ]] && san_list="${san_list},DNS:${d}"
    done <<< "$domains"

    local ext_file csr_file
    ext_file="$(mktemp)"
    csr_file="$(mktemp)"
    cat > "$ext_file" <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=${san_list}
EOF
    openssl genrsa -out "$leaf_key" 2048 2>/dev/null
    openssl req -new -key "$leaf_key" -subj "/CN=steamcommunity.com/O=Steam302" -out "$csr_file" 2>/dev/null
    openssl x509 -req -in "$csr_file" -CA "$ca_crt" -CAkey "$ca_key" -CAcreateserial \
      -out "$leaf_crt" -days 397 -sha256 -extfile "$ext_file" 2>/dev/null
    chmod 600 "$leaf_key"
    chmod 644 "$leaf_crt"
    printf '%s\n' "$current_sig" > "$domains_sig_file"
    rm -f "$ext_file" "$csr_file"
    CERT_RENEWED=1
  fi
}

probe_single_cdn() {
  local domain="$1"
  local out_file="$2"
  local ips
  ips="$(
    {
      dig +short +time=1 +tries=1 @223.5.5.5 "$domain" A 2>/dev/null || true
      dig +short +time=1 +tries=1 @119.29.29.29 "$domain" A 2>/dev/null || true
    } | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -vE '^(0\.|127\.)' | awk '!seen[$0]++' | head -n 4
  )"
  [[ -z "$ips" ]] && return 0

  local best_ip="" best_ms=999999
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    local t
    if t="$(curl -s --noproxy '*' -o /dev/null --connect-timeout 1 --max-time 2 -w '%{time_connect}' "http://${ip}/" 2>/dev/null)"; then
      local ms
      ms="$(awk -v s="$t" 'BEGIN { printf "%d", s * 1000 }')"
      if (( ms >= 0 && ms < best_ms )); then
        best_ms="$ms"
        best_ip="$ip"
      fi
    fi
  done <<< "$ips"

  if [[ -n "$best_ip" ]]; then
    printf '%s %s # S302-CDN (%dms)\n' "$best_ip" "$domain" "$best_ms" > "$out_file"
  fi
}

should_probe_cn_cdn() {
  case "$STEAM302_PROBE_CN_CDN" in
    true|1|yes) return 0 ;;
    false|0|no) return 1 ;;
    auto)
      local t ms
      if t="$(curl -s --noproxy '*' -o /dev/null --connect-timeout 1 --max-time 1 -w '%{time_connect}' "http://223.5.5.5/" 2>/dev/null)"; then
        ms="$(awk -v s="$t" 'BEGIN { printf "%d", s * 1000 }')"
        (( ms > 0 && ms < 100 )) && return 0
      fi
      return 1
      ;;
    *) return 1 ;;
  esac
}

ensure_working_dns() {
  # If system DNS fails to resolve unblocked Akamai CNAMEs (e.g. broken campus DNS), append public resolvers
  if ! getent ahostsv4 steamcommunity-a.akamaihd.net.edgesuite.net >/dev/null 2>&1; then
    log "System DNS failed to resolve Akamai edge; adding fallback public DNS resolvers..."
    printf '\nnameserver 223.5.5.5\nnameserver 119.29.29.29\nnameserver 1.1.1.1\n' >> /etc/resolv.conf || true
  fi
}

update_hosts() {
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  local cdn_entries=""

  if should_probe_cn_cdn; then
    local idx=0
    for d in "${CN_CDN_DOMAINS[@]}"; do
      probe_single_cdn "$d" "${tmp_dir}/${idx}.txt" &
      idx=$((idx + 1))
    done
    wait || true
    for f in "${tmp_dir}"/*.txt; do
      [[ -f "$f" ]] && cdn_entries+="$(cat "$f")"$'\n'
    done
  fi
  rm -rf "$tmp_dir"

  local base_hosts
  base_hosts="$(awk '
    /^# === STEAM302 BEGIN ===$/ { skip=1; next }
    /^# === STEAM302 END ===$/   { skip=0; next }
    !skip { print }
  ' /etc/hosts)"

  local block="# === STEAM302 BEGIN ==="$'\n'
  while IFS= read -r d; do
    [[ -n "$d" ]] && block+="${STEAM302_LISTEN_IP} ${d}"$'\n'
  done < <(build_domain_list)
  if [[ -n "$cdn_entries" ]]; then
    block+="$cdn_entries"
  fi
  block+="# === STEAM302 END ==="

  # Overwrite in-place because /etc/hosts is a bind-mounted file in Docker
  printf '%s\n%s\n' "$base_hosts" "$block" > /etc/hosts
}

resolve_upstream_proxy() {
  local np="${no_proxy:-${NO_PROXY:-}}"
  np="${np#"${np%%[![:space:]]*}"}"
  np="${np%"${np##*[![:space:]]}"}"
  if [[ "$np" == "*" ]]; then
    return 0
  fi

  local candidate raw=""
  for candidate in "${https_proxy:-}" "${HTTPS_PROXY:-}" "${http_proxy:-}" "${HTTP_PROXY:-}" "${all_proxy:-}" "${ALL_PROXY:-}"; do
    candidate="${candidate#"${candidate%%[![:space:]]*}"}"
    candidate="${candidate%"${candidate##*[![:space:]]}"}"
    if [[ -n "$candidate" ]]; then
      raw="$candidate"
      break
    fi
  done

  if [[ -n "$raw" && "$raw" != *"://"* ]]; then
    raw="http://${raw}"
  fi
  printf '%s' "$raw"
}

redact_proxy_url() {
  printf '%s' "$1" | sed -E 's#(://)[^/@]+@#\1***@#'
}

append_no_proxy() {
  local existing="${no_proxy:-}"
  if [[ -n "${NO_PROXY:-}" ]]; then
    existing="${existing:+${existing},}${NO_PROXY}"
  fi

  local joined
  joined="$(
    {
      printf '%s\n' "$existing" | tr ',' '\n'
      printf '%s\n' "127.0.0.1" "localhost" "$STEAM302_LISTEN_IP" \
        ".steamusercontent.com" "steamusercontent.com" \
        ".steamcontent.com" "steamcontent.com" \
        ".steamstatic.com" "steamstatic.com" \
        ".steampipe.akamaized.net" "steampipe.akamaized.net" \
        ".cs.steampowered.com" ".cdn.steampowered.com" \
        "steamconnecttest.com" \
        ".steamchina.com" \
        ".clngaa.com" ".eccdnx.com" ".pphimalayanrt.com" \
        ".manlaxy.com" ".smogfly.com" \
        ".pinyuncloud.com" ".bscstorage.net" ".ksyna.com" ".baishancdnx.cn"
      printf '%s\n' "${CN_CDN_DOMAINS[@]}"
      build_domain_list
    } | awk '{ gsub(/^[[:space:]]+|[[:space:]]+$/, "") } NF && !seen[$0]++' | paste -sd, -
  )"

  export no_proxy="$joined"
  export NO_PROXY="$joined"
}

start_maintenance_loop() {
  local caddy_snippet="$1"
  local upstream_proxy="$2"
  (
    local ticks=0
    while sleep 1800; do
      ticks=$((ticks + 1))
      # Refresh domestic Steam download CDN IPs every 30 minutes when active
      if should_probe_cn_cdn; then
        update_hosts || true
      fi
      # Check certificate renewal every 12 hours (24 * 30m)
      if (( ticks % 24 == 0 )); then
        if ensure_certs && (( CERT_RENEWED == 1 )); then
          log "Reloading Caddy with renewed certificate..."
          STEAM302_PROXY_SNIPPET="$caddy_snippet" \
          STEAM302_UPSTREAM_PROXY="$upstream_proxy" \
            caddy reload --config /etc/steam302/Caddyfile --adapter caddyfile --address "unix/${STEAM302_CADDY_SOCK}" >/dev/null 2>&1 || true
        fi
      fi
    done
  ) &
}

start_steam302() {
  ensure_working_dns
  ensure_certs
  update_hosts

  local upstream_proxy
  upstream_proxy="$(resolve_upstream_proxy)"
  local caddy_snippet="steam_proxy_direct"
  if [[ -n "$upstream_proxy" ]]; then
    caddy_snippet="steam_proxy_upstream"
  fi

  rm -f "$STEAM302_CADDY_SOCK"
  STEAM302_PROXY_SNIPPET="$caddy_snippet" \
  STEAM302_UPSTREAM_PROXY="$upstream_proxy" \
    caddy run --config /etc/steam302/Caddyfile --adapter caddyfile >/var/log/steam302-caddy.log 2>&1 &
  local caddy_pid=$!

  local ready=0
  for _ in {1..25}; do
    if ! kill -0 "$caddy_pid" 2>/dev/null; then
      log "ERROR: Caddy exited unexpectedly:"
      cat /var/log/steam302-caddy.log >&2 || true
      exit 1
    fi
    if [[ -S "$STEAM302_CADDY_SOCK" ]]; then
      ready=1
      break
    fi
    sleep 0.2
  done

  if (( ready == 0 )); then
    log "ERROR: Timed out waiting for Caddy to start."
    cat /var/log/steam302-caddy.log >&2 || true
    exit 1
  fi

  start_maintenance_loop "$caddy_snippet" "$upstream_proxy"

  if [[ -n "$upstream_proxy" ]]; then
    # Keep https_proxy for Steam CM (*.steamserver.net -> proxy Public IP) and HTTPS traffic;
    # unset http_proxy/all_proxy so plain-HTTP SteamPipe/Workshop CDN 302 redirects stay direct.
    unset http_proxy HTTP_PROXY all_proxy ALL_PROXY
    export https_proxy="$upstream_proxy"
    export HTTPS_PROXY="$upstream_proxy"
    append_no_proxy
    log "Reverse proxy ready on ${STEAM302_LISTEN_IP}:443 (SNI fronting via upstream proxy $(redact_proxy_url "$upstream_proxy"))"
  else
    log "Reverse proxy ready on ${STEAM302_LISTEN_IP}:443 (SNI fronting + dynamic Akamai pools active)"
  fi
}

ensure_steam_sdk() {
  local target_home="$1"
  local owner="$2"
  mkdir -p "${target_home}/.steam/sdk32" "${target_home}/.steam/sdk64"
  ln -sfn /opt/steamcmd/linux32/steamclient.so "${target_home}/.steam/sdk32/steamclient.so"
  ln -sfn /opt/steamcmd/linux32/steamclient.so "${target_home}/.steam/sdk32/steamservice.so"
  ln -sfn /opt/steamcmd/linux64/steamclient.so "${target_home}/.steam/sdk64/steamclient.so"
  ln -sfn /opt/steamcmd/linux64/steamclient.so "${target_home}/.steam/sdk64/steamservice.so"
  if [[ ! -e "${target_home}/steamcmd" ]]; then
    ln -s /opt/steamcmd "${target_home}/steamcmd" 2>/dev/null || true
  fi
  if [[ -n "$owner" ]]; then
    chown -h "$owner" "${target_home}/.steam" "${target_home}/.steam/sdk32" "${target_home}/.steam/sdk64" \
      "${target_home}/.steam/sdk32/steamclient.so" "${target_home}/.steam/sdk32/steamservice.so" \
      "${target_home}/.steam/sdk64/steamclient.so" "${target_home}/.steam/sdk64/steamservice.so" 2>/dev/null || true
  fi
}

if [[ "$(id -u)" == "0" ]]; then
  if [[ "$STEAM302_ENABLE" == "true" ]]; then
    start_steam302
  else
    log "STEAM302_ENABLE=${STEAM302_ENABLE}, skipping local reverse proxy."
  fi
else
  log "WARNING: Container not started as root; cannot modify /etc/hosts or bind :443."
fi

# Default or +arg invocation runs steamcmd directly
if [[ $# -eq 0 ]]; then
  set -- steamcmd +help +quit
elif [[ "${1:0:1}" == "+" ]]; then
  set -- steamcmd "$@"
fi

if [[ "$(id -u)" == "0" && "${RUN_AS_ROOT:-false}" != "true" ]]; then
  PUID="${PUID:-1000}"
  PGID="${PGID:-1000}"
  if [[ "$(id -g steam)" != "$PGID" ]]; then
    groupmod -o -g "$PGID" steam
  fi
  if [[ "$(id -u steam)" != "$PUID" ]]; then
    usermod -o -u "$PUID" steam
  fi
  ensure_steam_sdk "/home/steam" "steam:steam"
  chown -R steam:steam /opt/steamcmd 2>/dev/null || true
  export HOME=/home/steam USER=steam
  exec gosu steam "$@"
fi

ensure_steam_sdk "${HOME:-/root}" ""
exec "$@"
