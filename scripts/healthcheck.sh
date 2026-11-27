#!/bin/sh
set -eu

if [ "${STEAM302_ENABLE:-true}" != "true" ]; then
  exit 0
fi

listen_ip="${STEAM302_LISTEN_IP:-127.0.0.1}"
case "$listen_ip" in
  ""|0.0.0.0) listen_ip="127.0.0.1" ;;
  ::|"[::]") listen_ip="[::1]" ;;
  *:*)
    case "$listen_ip" in
      \[*\]) ;;
      *) listen_ip="[${listen_ip}]" ;;
    esac
    ;;
esac

curl -fsS --noproxy '*' --max-time 8 \
  --resolve "api.steampowered.com:443:${listen_ip}" \
  "https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/" >/dev/null
