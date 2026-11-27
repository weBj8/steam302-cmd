#!/usr/bin/env bash
set -euo pipefail

IMAGE="${1:-steam302-cmd:local}"

if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  docker build -t "$IMAGE" .
fi

docker run --rm -i "$IMAGE" bash -e << 'EOF'
/usr/local/bin/healthcheck.sh
curl -fsS --max-time 10 https://steamcommunity.com/ >/dev/null
curl -fsS --max-time 10 "https://api.steampowered.com/ISteamDirectory/GetCMListForConnect/v1/?cellid=0&maxcount=2" | grep -q "serverlist"
curl -fsS --max-time 10 -X POST -d "itemcount=1&publishedfileids[0]=160250458" "https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/" | grep -q "160250458"
steamcmd +login anonymous +quit | sed 's/\x1b\[[0-9;]*m//g' | tee /tmp/steamcmd.log
grep -q "Connecting anonymously to Steam Public...OK" /tmp/steamcmd.log
grep -q "Waiting for user info...OK" /tmp/steamcmd.log
EOF

echo "Local smoke test passed for ${IMAGE}"
