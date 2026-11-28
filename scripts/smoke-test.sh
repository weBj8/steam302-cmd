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

if command -v python3 >/dev/null 2>&1; then
  python3 - "$IMAGE" << 'PYEOF'
import select, socket, subprocess, sys, threading

image = sys.argv[1]
connects = []
stop_flag = False

def relay(a, b):
    try:
        while True:
            r, _, _ = select.select([a, b], [], [], 5.0)
            if not r:
                break
            for s in r:
                data = s.recv(65536)
                if not data:
                    return
                (b if s is a else a).sendall(data)
    except Exception:
        pass
    finally:
        for s in (a, b):
            try:
                s.close()
            except Exception:
                pass

def handle(conn):
    try:
        req = b""
        while b"\r\n\r\n" not in req:
            chunk = conn.recv(4096)
            if not chunk:
                conn.close()
                return
            req += chunk
        line = req.split(b"\r\n", 1)[0].decode(errors="replace")
        connects.append(line)
        parts = line.split()
        if len(parts) >= 2 and parts[0] == "CONNECT":
            host, port = parts[1].rsplit(":", 1)
            if not (host.endswith(".akamaihd.net.edgesuite.net") and port == "443"):
                conn.sendall(b"HTTP/1.1 403 Forbidden\r\n\r\n")
                conn.close()
                return
            up = socket.create_connection((host, int(port)), timeout=5)
            conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            relay(conn, up)
        else:
            conn.sendall(b"HTTP/1.1 405 Method Not Allowed\r\n\r\n")
            conn.close()
    except Exception:
        try:
            conn.close()
        except Exception:
            pass

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("0.0.0.0", 0))
port = srv.getsockname()[1]
srv.listen(32)
srv.settimeout(0.5)

def accept_loop():
    while not stop_flag:
        try:
            c, _ = srv.accept()
            threading.Thread(target=handle, args=(c,), daemon=True).start()
        except socket.timeout:
            pass
        except Exception:
            break

threading.Thread(target=accept_loop, daemon=True).start()
try:
    res = subprocess.run(
        [
            "docker", "run", "--rm",
            "--add-host=host.docker.internal:host-gateway",
            "-e", "STEAM302_PROBE_CN_CDN=false",
            "-e", f"http_proxy=http://host.docker.internal:{port}",
            "-e", f"https_proxy=http://host.docker.internal:{port}",
            image, "bash", "-ec",
            'echo "$no_proxy" | grep -q "api.steampowered.com" && '
            'echo "$no_proxy" | grep -q "steamcontent.com" && '
            'echo "$no_proxy" | grep -q "steampipe.akamaized.net" && '
            '! echo "$no_proxy" | grep -q "steamserver.net" && '
            'test -z "${http_proxy:-}${HTTP_PROXY:-}${all_proxy:-}${ALL_PROXY:-}" && '
            'test -n "${https_proxy:-}" && '
            '/usr/local/bin/healthcheck.sh && '
            'curl -fsS --max-time 10 "https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/" | grep -q "servertime" && '
            'curl -fsS --max-time 10 -o /dev/null -w "%{http_code}" "https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz" --range 0-0 | grep -qE "^(200|206)$" && '
            'steamcmd +login anonymous +workshop_download_item 4000 160250458 +quit | grep -q "Success. Downloaded item 160250458"',
        ],
        capture_output=True, text=True, timeout=60,
    )
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        sys.exit(res.returncode)
    if not connects or not all("akamaihd.net.edgesuite.net:443" in c for c in connects):
        sys.stderr.write(f"Expected Akamai hostname CONNECT via upstream proxy, got: {connects}\n")
        sys.exit(1)

    # Verify CDN/Workshop downloads bypass the upstream proxy even when the proxy is unreachable
    res_cdn = subprocess.run(
        [
            "docker", "run", "--rm",
            "-e", "STEAM302_PROBE_CN_CDN=false",
            "-e", "http_proxy=http://127.0.0.1:1",
            image, "bash", "-ec",
            'curl -fsS --max-time 10 -o /dev/null -w "%{http_code}" "https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz" --range 0-0 | grep -qE "^(200|206)$" && '
            '! curl -fsS --max-time 5 "https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/" >/dev/null 2>&1',
        ],
        capture_output=True, text=True, timeout=30,
    )
    if res_cdn.returncode != 0:
        sys.stderr.write("CDN-bypass / API-via-proxy split check failed:\n" + res_cdn.stdout + res_cdn.stderr)
        sys.exit(res_cdn.returncode)
finally:
    stop_flag = True
    srv.close()
PYEOF
fi

echo "Local smoke test passed for ${IMAGE}"
