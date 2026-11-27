#!/usr/bin/env bash
set -euo pipefail

if [[ "${STEAM302_ENABLE:-true}" != "true" ]]; then
  exit 0
fi

listen_ip="${STEAM302_LISTEN_IP:-127.0.0.1}"
curl -fsS --max-time 5 \
  --resolve "api.steampowered.com:443:${listen_ip}" \
  "https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/" >/dev/null
