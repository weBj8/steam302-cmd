#!/bin/sh
set -eu

STEAM302_LISTEN_IP="${STEAM302_LISTEN_IP:-0.0.0.0}"
STEAM302_PROXY_PORT="${STEAM302_PROXY_PORT:-8080}"
STEAM302_PROXY_302_INTERCEPT="${STEAM302_PROXY_302_INTERCEPT:-true}"
STEAM302_CERT_DIR="/etc/steam302/certs"
STEAM302_PROXY_ALLOW_FILE="/etc/steam302/proxy-allow.txt"
STEAM302_CADDY_SOCK="/run/steam302-caddy.sock"
CUSTOM_CERTS=0
CERT_RENEWED=0

DEFAULT_DOMAINS="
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
"

log() {
  printf '[steam302-caddy] %s\n' "$*" >&2
}

trim() {
  printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

build_domain_list() {
  printf '%s\n%s\n' "$DEFAULT_DOMAINS" "${STEAM302_EXTRA_DOMAINS:-}" \
    | tr ', \t' '\n\n\n' \
    | awk 'NF && !seen[$0]++'
}

resolve_local_target_ip() {
  case "$STEAM302_LISTEN_IP" in
    ""|0.0.0.0) printf '%s' "127.0.0.1" ;;
    ::|"[::]") printf '%s' "::1" ;;
    *) printf '%s' "$STEAM302_LISTEN_IP" ;;
  esac
}

install_system_ca() {
  ca_file="$1"
  mkdir -p /usr/local/share/ca-certificates
  if ! cmp -s "$ca_file" /usr/local/share/ca-certificates/steam302-ca.crt 2>/dev/null; then
    cp "$ca_file" /usr/local/share/ca-certificates/steam302-ca.crt
    chmod 644 /usr/local/share/ca-certificates/steam302-ca.crt
    update-ca-certificates >/dev/null 2>&1
  fi
}

ensure_certs() {
  CERT_RENEWED=0
  ca_key="${STEAM302_CERT_DIR}/ca.key"
  ca_crt="${STEAM302_CERT_DIR}/ca.crt"
  leaf_key="${STEAM302_CERT_DIR}/steam302.key"
  leaf_crt="${STEAM302_CERT_DIR}/steam302.crt"
  domains_sig_file="${STEAM302_CERT_DIR}/domains.sha256"

  # Preserve user-provided or read-only leaf cert/key when no CA private key is present or dir is read-only
  if [ -f "$leaf_key" ] && [ -f "$leaf_crt" ] && { [ ! -f "$ca_key" ] || [ ! -w "$STEAM302_CERT_DIR" ]; }; then
    CUSTOM_CERTS=1
    if [ -f "$ca_crt" ]; then
      install_system_ca "$ca_crt"
    fi
    log "Using existing TLS certificate in ${STEAM302_CERT_DIR}"
    return 0
  fi

  mkdir -p "$STEAM302_CERT_DIR"
  chmod 755 "$STEAM302_CERT_DIR" 2>/dev/null || true

  domains="$(build_domain_list)"
  current_sig="$(printf '%s\n' "$domains" | sha256sum | awk '{print $1}')"

  # 10-year local Root CA; regenerate if missing or <90 days left
  if [ ! -f "$ca_key" ] || [ ! -f "$ca_crt" ] || ! openssl x509 -checkend 7776000 -noout -in "$ca_crt" >/dev/null 2>&1; then
    log "Generating local Steam302 Root CA..."
    tmp_ca_key="$(mktemp "${STEAM302_CERT_DIR}/.ca.key.XXXXXX")"
    tmp_ca_crt="$(mktemp "${STEAM302_CERT_DIR}/.ca.crt.XXXXXX")"
    (
      umask 077
      openssl genrsa -out "$tmp_ca_key" 2048 2>/dev/null
    )
    openssl req -x509 -new -nodes -key "$tmp_ca_key" -sha256 -days 3650 \
      -subj "/CN=Steam302 Local Root CA/O=Steam302" \
      -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -out "$tmp_ca_crt" 2>/dev/null
    chmod 600 "$tmp_ca_key"
    chmod 644 "$tmp_ca_crt"
    mv "$tmp_ca_key" "$ca_key"
    mv "$tmp_ca_crt" "$ca_crt"
    rm -f "$leaf_crt"
  fi

  install_system_ca "$ca_crt"

  # 397-day RSA-2048 SAN leaf cert; regenerate if missing, SAN changed, or <30 days left
  prev_sig=""
  [ -f "$domains_sig_file" ] && prev_sig="$(cat "$domains_sig_file")"
  if [ ! -f "$leaf_key" ] || [ ! -f "$leaf_crt" ] || [ "$current_sig" != "$prev_sig" ] \
    || ! openssl x509 -checkend 2592000 -noout -in "$leaf_crt" >/dev/null 2>&1; then
    log "Generating SAN leaf certificate (valid 397 days)..."
    san_list="DNS:*.steamcommunity.com,DNS:*.akamai.steamstatic.com"
    for d in $domains; do
      [ -n "$d" ] && san_list="${san_list},DNS:${d}"
    done

    ext_file="$(mktemp)"
    csr_file="$(mktemp)"
    tmp_leaf_key="$(mktemp "${STEAM302_CERT_DIR}/.leaf.key.XXXXXX")"
    tmp_leaf_crt="$(mktemp "${STEAM302_CERT_DIR}/.leaf.crt.XXXXXX")"
    cat > "$ext_file" <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=${san_list}
EOF
    (
      umask 077
      openssl genrsa -out "$tmp_leaf_key" 2048 2>/dev/null
    )
    openssl req -new -key "$tmp_leaf_key" -subj "/CN=steamcommunity.com/O=Steam302" -out "$csr_file" 2>/dev/null
    openssl x509 -req -in "$csr_file" -CA "$ca_crt" -CAkey "$ca_key" -CAcreateserial \
      -out "$tmp_leaf_crt" -days 397 -sha256 -extfile "$ext_file" 2>/dev/null
    chmod 600 "$tmp_leaf_key"
    chmod 644 "$tmp_leaf_crt"
    mv "$tmp_leaf_key" "$leaf_key"
    mv "$tmp_leaf_crt" "$leaf_crt"
    printf '%s\n' "$current_sig" > "$domains_sig_file"
    rm -f "$ext_file" "$csr_file"
    CERT_RENEWED=1
  fi
}

ensure_working_dns() {
  if ! getent ahostsv4 steamcommunity-a.akamaihd.net.edgesuite.net >/dev/null 2>&1; then
    log "System DNS failed to resolve Akamai edge; adding fallback public DNS resolvers..."
    printf '\nnameserver 223.5.5.5\nnameserver 119.29.29.29\nnameserver 1.1.1.1\n' >> /etc/resolv.conf 2>/dev/null || true
  fi
}

configure_forward_proxy_302() {
  mkdir -p "$(dirname "$STEAM302_PROXY_ALLOW_FILE")"
  if [ "$STEAM302_PROXY_302_INTERCEPT" != "true" ]; then
    : > "$STEAM302_PROXY_ALLOW_FILE"
    return 0
  fi

  local_ip="$(resolve_local_target_ip)"
  domains="$(build_domain_list)"

  # Allow only Steam302 domains to resolve to local 302 reverse proxy; keep all other private IPs denied
  {
    printf '%s\n' "*.steamcommunity.com" "*.akamai.steamstatic.com" "*.steamusercontent.com"
    printf '%s\n' "$domains"
  } | awk 'NF && !seen[$0]++' > "$STEAM302_PROXY_ALLOW_FILE"

  base_hosts="$(awk '
    /^# === STEAM302 BEGIN ===$/ { skip=1; next }
    /^# === STEAM302 END ===$/   { skip=0; next }
    !skip { print }
  ' /etc/hosts)"

  block="$(
    printf '# === STEAM302 BEGIN ===\n'
    for d in $domains; do
      [ -n "$d" ] && printf '%s %s\n' "$local_ip" "$d"
    done
    printf '# === STEAM302 END ==='
  )"

  if ! printf '%s\n%s\n' "$base_hosts" "$block" > /etc/hosts 2>/dev/null; then
    log "WARNING: Could not update /etc/hosts; forward proxy 302 interception for Steam hostnames will be inactive."
    : > "$STEAM302_PROXY_ALLOW_FILE"
  fi
}

resolve_upstream_proxy() {
  np="$(trim "${no_proxy:-${NO_PROXY:-}}")"
  if [ "$np" = "*" ]; then
    return 0
  fi

  raw=""
  for candidate in "${https_proxy:-}" "${HTTPS_PROXY:-}" "${http_proxy:-}" "${HTTP_PROXY:-}"; do
    candidate="$(trim "$candidate")"
    if [ -n "$candidate" ]; then
      raw="$candidate"
      break
    fi
  done

  case "$raw" in
    ""|*://*) ;;
    *) raw="http://${raw}" ;;
  esac
  printf '%s' "$raw"
}

redact_proxy_url() {
  printf '%s' "$1" | sed -E 's#(://)[^/@]+@#\1***@#'
}

start_cert_renewal_loop() {
  if [ "$CUSTOM_CERTS" = "1" ]; then
    return 0
  fi
  (
    while sleep 43200; do
      if ensure_certs && [ "$CERT_RENEWED" = "1" ]; then
        log "Reloading Caddy with renewed certificate..."
        caddy reload --config /etc/steam302/Caddyfile --adapter caddyfile \
          --address "unix/${STEAM302_CADDY_SOCK}" >/dev/null 2>&1 || true
      fi
    done
  ) &
}

if [ "${1:-}" = "caddy" ] && [ "${2:-}" = "run" ]; then
  ensure_working_dns
  ensure_certs
  configure_forward_proxy_302

  if [ -n "${STEAM302_PROXY_USER:-}" ] || [ -n "${STEAM302_PROXY_PASS:-}" ]; then
    if [ -z "${STEAM302_PROXY_USER:-}" ] || [ -z "${STEAM302_PROXY_PASS:-}" ]; then
      log "ERROR: Both STEAM302_PROXY_USER and STEAM302_PROXY_PASS must be set to enable forward proxy basic auth."
      exit 1
    fi
    export STEAM302_FORWARD_PROXY_SNIPPET="forward_proxy_auth"
  else
    export STEAM302_FORWARD_PROXY_SNIPPET="forward_proxy_open"
  fi

  upstream_proxy="$(resolve_upstream_proxy)"
  if [ -n "$upstream_proxy" ]; then
    export STEAM302_PROXY_SNIPPET="steam_proxy_upstream"
    export STEAM302_UPSTREAM_PROXY="$upstream_proxy"
    log "Starting Caddy 302 proxy (forward: ${STEAM302_LISTEN_IP}:${STEAM302_PROXY_PORT}, reverse: ${STEAM302_LISTEN_IP}:443, upstream: $(redact_proxy_url "$upstream_proxy"))"
  else
    export STEAM302_PROXY_SNIPPET="steam_proxy_direct"
    export STEAM302_UPSTREAM_PROXY=""
    log "Starting Caddy 302 proxy (forward: ${STEAM302_LISTEN_IP}:${STEAM302_PROXY_PORT}, reverse: ${STEAM302_LISTEN_IP}:443, 302-intercept: ${STEAM302_PROXY_302_INTERCEPT})"
  fi

  export STEAM302_LISTEN_IP STEAM302_PROXY_PORT
  rm -f "$STEAM302_CADDY_SOCK"
  start_cert_renewal_loop
fi

exec "$@"
