#!/usr/bin/env bash
set -euo pipefail

IMAGE="${1:-steam302-cmd:caddy-local}"

if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  docker build -f Dockerfile.caddy -t "$IMAGE" .
fi

tmp_dir="$(mktemp -d)"
cid=""
cid_ro=""
cid_auth=""
cleanup() {
  [[ -n "$cid" ]] && docker rm -f "$cid" >/dev/null 2>&1 || true
  [[ -n "$cid_ro" ]] && docker rm -f "$cid_ro" >/dev/null 2>&1 || true
  [[ -n "$cid_auth" ]] && docker rm -f "$cid_auth" >/dev/null 2>&1 || true
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

cert_dir="${tmp_dir}/certs"
mkdir -p "$cert_dir"

cid="$(docker run -d \
  -p 127.0.0.1::80 \
  -p 127.0.0.1::443 \
  -p 127.0.0.1::8080 \
  -v "${cert_dir}:/etc/steam302/certs" \
  "$IMAGE")"

http_port="$(docker port "$cid" 80/tcp | awk -F: 'NR==1 {print $NF}')"
https_port="$(docker port "$cid" 443/tcp | awk -F: 'NR==1 {print $NF}')"
proxy_port="$(docker port "$cid" 8080/tcp | awk -F: 'NR==1 {print $NF}')"

# Wait for certs + Caddy readiness
ready=0
for _ in $(seq 1 40); do
  if [[ -f "${cert_dir}/ca.crt" ]] && docker exec "$cid" /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.25
done
if (( ready == 0 )); then
  docker logs "$cid" >&2 || true
  exit 1
fi

# Verify exported CA is world-readable and private keys are 600
[[ "$(stat -c '%a' "${cert_dir}/ca.crt")" == "644" ]]
[[ "$(stat -c '%a' "${cert_dir}/ca.key")" == "600" ]]
[[ "$(stat -c '%a' "${cert_dir}/steam302.key")" == "600" ]]

# 1. Verify direct reverse proxy on published :443 and :80
curl -fsS --noproxy '*' --max-time 10 \
  --cacert "${cert_dir}/ca.crt" \
  --resolve "steamcommunity.com:${https_port}:127.0.0.1" \
  "https://steamcommunity.com:${https_port}/" >/dev/null

body="$(curl -fsS --noproxy '*' --max-time 10 \
  --cacert "${cert_dir}/ca.crt" \
  --resolve "api.steampowered.com:${https_port}:127.0.0.1" \
  "https://api.steampowered.com:${https_port}/ISteamWebAPIUtil/GetServerInfo/v1/")"
grep -q "servertime" <<< "$body"

code="$(curl -fsS --noproxy '*' --max-time 10 -o /dev/null -w '%{http_code}' \
  --resolve "steamcdn-a.akamaihd.net:${http_port}:127.0.0.1" \
  --range 0-0 \
  "http://steamcdn-a.akamaihd.net:${http_port}/client/installer/steamcmd_linux.tar.gz")"
grep -qE '^(200|206)$' <<< "$code"

code="$(curl -sS --noproxy '*' --max-time 10 -o /dev/null -w '%{http_code}' \
  --resolve "steamcommunity.com:${http_port}:127.0.0.1" \
  "http://steamcommunity.com:${http_port}/")"
[[ "$code" == "308" ]]

# 2. Verify forward proxy (:8080) captures HTTPS/HTTP proxy traffic and performs 302 redirection
#    (matches client / full-image STEAM302_ENABLE=false using http_proxy/https_proxy)
body="$(curl -fsS --max-time 10 \
  -x "http://127.0.0.1:${proxy_port}" \
  --cacert "${cert_dir}/ca.crt" \
  "https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/")"
grep -q "servertime" <<< "$body"

curl -fsS --max-time 10 \
  -x "http://127.0.0.1:${proxy_port}" \
  --cacert "${cert_dir}/ca.crt" \
  "https://steamcommunity.com/" >/dev/null

code="$(curl -fsS --max-time 10 -o /dev/null -w '%{http_code}' \
  -x "http://127.0.0.1:${proxy_port}" \
  --range 0-0 \
  "http://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz")"
grep -qE '^(200|206)$' <<< "$code"

# 3. Verify forward proxy (:8080) handles Akamai CONNECT with SNI fronting
#    (exact traffic sent by full steam302-cmd image with STEAM302_ENABLE=true + https_proxy)
code="$(curl -fsS --max-time 10 -o /dev/null -w '%{http_code}' \
  -x "http://127.0.0.1:${proxy_port}" \
  --connect-to "steamcdn-a.akamaihd.net:443:steamcommunity-a.akamaihd.net.edgesuite.net:443" \
  -H "Host: api.steampowered.com" \
  "https://steamcdn-a.akamaihd.net/ISteamWebAPIUtil/GetServerInfo/v1/")"
[[ "$code" == "200" ]]

# 4. Verify SSRF protection: direct loopback CONNECT must be forbidden (403)
if curl -fsS --max-time 5 -x "http://127.0.0.1:${proxy_port}" "https://127.0.0.1:443/" >/dev/null 2>&1; then
  echo "ERROR: Expected forward proxy to block CONNECT to 127.0.0.1" >&2
  exit 1
fi

docker stop -t 5 "$cid" >/dev/null
docker rm -f "$cid" >/dev/null
cid=""

# 5. Verify basic auth on forward proxy (:8080)
cid_auth="$(docker run -d \
  -p 127.0.0.1::8080 \
  -e STEAM302_PROXY_USER=s302 \
  -e STEAM302_PROXY_PASS=secret123 \
  -v "${cert_dir}:/etc/steam302/certs:ro" \
  "$IMAGE")"
auth_port="$(docker port "$cid_auth" 8080/tcp | awk -F: 'NR==1 {print $NF}')"

ready_auth=0
for _ in $(seq 1 40); do
  if docker exec "$cid_auth" /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
    ready_auth=1
    break
  fi
  sleep 0.25
done
if (( ready_auth == 0 )); then
  docker logs "$cid_auth" >&2 || true
  exit 1
fi

# Unauthenticated CONNECT should be rejected (407)
if curl -fsS --max-time 5 \
  -x "http://127.0.0.1:${auth_port}" \
  --cacert "${cert_dir}/ca.crt" \
  "https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/" >/dev/null 2>&1; then
  echo "ERROR: Expected unauthenticated forward proxy request to fail" >&2
  exit 1
fi

# Authenticated CONNECT should succeed
body="$(curl -fsS --max-time 10 \
  -x "http://s302:secret123@127.0.0.1:${auth_port}" \
  --cacert "${cert_dir}/ca.crt" \
  "https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/")"
grep -q "servertime" <<< "$body"

docker rm -f "$cid_auth" >/dev/null
cid_auth=""

# 6. Verify bring-your-own read-only cert mount (no ca.key)
ro_dir="${tmp_dir}/ro-certs"
mkdir -p "$ro_dir"
cp "${cert_dir}/ca.crt" "${cert_dir}/steam302.crt" "${cert_dir}/steam302.key" "$ro_dir/"

cid_ro="$(docker run -d \
  -v "${ro_dir}:/etc/steam302/certs:ro" \
  "$IMAGE")"

ready_ro=0
for _ in $(seq 1 40); do
  if docker exec "$cid_ro" /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
    ready_ro=1
    break
  fi
  sleep 0.25
done
if (( ready_ro == 0 )); then
  docker logs "$cid_ro" >&2 || true
  exit 1
fi
ro_logs="$(docker logs "$cid_ro" 2>&1)"
grep -q "Using existing TLS certificate" <<< "$ro_logs"
docker rm -f "$cid_ro" >/dev/null
cid_ro=""

echo "Local Caddy-only smoke test passed for ${IMAGE}"
