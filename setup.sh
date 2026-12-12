#!/usr/bin/env bash

set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
APPDATA=$HOME/AppData

# deploy <app> [extra files...]: copy yaml/<app>.yaml (+ extras) to ~/AppData/<app> and (re)create it.
# Relative volume paths in the yaml (./data etc.) therefore land in ~/AppData/<app>/.
# Pull first, then down/up so network and port changes always apply.
deploy() {
  local app=$1; shift
  local dir=$APPDATA/$app
  mkdir -p "$dir"
  cp "$SRC/yaml/$app.yaml" "$dir/"
  for f in "$@"; do cp "$SRC/yaml/$f" "$dir/"; done
  (cd "$dir" &&
    podman-compose -f "$app.yaml" pull &&
    podman-compose -f "$app.yaml" down &&
    podman-compose -f "$app.yaml" up -d)
}

sudo apt-get update
sudo apt-get install -y curl nano tmux openssl git jq podman podman-compose netavark aardvark-dns

# keep your containers running after you log out
sudo loginctl enable-linger "$USER"

# start containers with a restart policy again on boot, but only once the host has a
# default route. The user unit's After=network-online.target is the *user* manager's
# target, which doesn't wait for wifi: containers came up before wlan0, and pasta
# (rootless networking) copied a route-less host, so every bridge-network container
# had no internet until all were restarted (qBittorrent stalled, no DNS).
mkdir -p ~/.config/systemd/user/podman-restart.service.d
cat > ~/.config/systemd/user/podman-restart.service.d/wait-network.conf <<'EOF'
[Service]
ExecStartPre=/bin/sh -c 'for i in $(seq 120); do ip -4 route show default | grep -q . && exit 0; sleep 1; done; exit 0'
TimeoutStartSec=infinity
EOF
systemctl --user daemon-reload
systemctl --user enable --now podman-restart.service

# allow rootless podman to bind dns (53) for pi-hole, and to bind the tailscale/LAN IP
# at boot before the interface has it (pi-hole may start before tailscaled)
printf 'net.ipv4.ip_unprivileged_port_start=53\nnet.ipv4.ip_nonlocal_bind=1\n' |
  sudo tee /etc/sysctl.d/99-podman-ports.conf
sudo sysctl --system

# inotify watches for Plex's automatic library scan (one watch per media folder)
printf 'fs.inotify.max_user_watches=524288\nfs.inotify.max_user_instances=512\n' |
  sudo tee /etc/sysctl.d/99-inotify.conf
sudo sysctl -p /etc/sysctl.d/99-inotify.conf

# tailscale
command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh

echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/99-tailscale.conf
echo 'net.ipv6.conf.all.forwarding = 1' | sudo tee -a /etc/sysctl.d/99-tailscale.conf
sudo sysctl -p /etc/sysctl.d/99-tailscale.conf

# log in only if not already connected; 'tailscale up' errors on re-runs with changed flags
tailscale status >/dev/null 2>&1 || sudo tailscale up
# 'set' is idempotent, safe on every run.
# accept-dns=false: the Pi keeps the router's DNS instead of tailnet DNS (pi-hole on itself),
# so pulls/apt/linkwarden still resolve while pi-hole is down or restarting.
sudo tailscale set --ssh --advertise-exit-node --accept-dns=false

TS_NAME=$(tailscale status --json | jq -r '.Self.DNSName | rtrimstr(".")')
TS_IP=$(tailscale ip -4)
LAN_IP=$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')

# tailscale serve terminates HTTPS on the MagicDNS name and forwards to caddy (localhost only).
# Same port outside and inside: https://<name>:800N -> caddy :800N. Add new apps here and in the Caddyfile.
sudo tailscale serve reset
for port in 8001 8002 8003 8004 8005 8006 8007; do
  sudo tailscale serve --bg --https=$port http://127.0.0.1:$port
done

mkdir -p "$APPDATA"

# shared network: caddy + every app's web container; DBs stay on per-app networks
podman network exists proxy || podman network create proxy

# pi-hole .env: random web UI password on first run only; IPs refreshed every run
PIHOLE_ENV=$APPDATA/pihole/.env
mkdir -p "$APPDATA/pihole"
touch "$PIHOLE_ENV" && chmod 600 "$PIHOLE_ENV"
grep -q '^FTLCONF_webserver_api_password=' "$PIHOLE_ENV" ||
  echo "FTLCONF_webserver_api_password=$(openssl rand -hex 16)" >> "$PIHOLE_ENV"
sed -i '/^\(LAN_IP\|TS_IP\)=/d' "$PIHOLE_ENV"
printf 'LAN_IP=%s\nTS_IP=%s\n' "$LAN_IP" "$TS_IP" >> "$PIHOLE_ENV"
deploy pihole

# linkwarden: create .env with random secrets on first run only
mkdir -p "$APPDATA/linkwarden"
if [[ ! -f $APPDATA/linkwarden/.env ]]; then
  cat > "$APPDATA/linkwarden/.env" <<EOF
NEXTAUTH_URL=https://$TS_NAME:8001/api/v1/auth
NEXTAUTH_SECRET=$(openssl rand -hex 32)
POSTGRES_PASSWORD=$(openssl rand -hex 24)
MEILI_MASTER_KEY=$(openssl rand -hex 32)
EOF
  chmod 600 "$APPDATA/linkwarden/.env"
fi
deploy linkwarden

# freshrss: create .env with base URL and random admin passwords on first run only
FRESHRSS_ENV=$APPDATA/freshrss/.env
mkdir -p "$APPDATA/freshrss"
if [[ ! -f $FRESHRSS_ENV ]]; then
  cat > "$FRESHRSS_ENV" <<EOF
BASE_URL=https://$TS_NAME:8003
ADMIN_PASSWORD=$(openssl rand -hex 16)
ADMIN_API_PASSWORD=$(openssl rand -hex 16)
EOF
  chmod 600 "$FRESHRSS_ENV"
fi
deploy freshrss

# obsidian-livesync (couchdb): create .env with random admin password on first run only.
# The plugin creates the vault database itself on first connect.
LIVESYNC_ENV=$APPDATA/livesync/.env
mkdir -p "$APPDATA/livesync/data" "$APPDATA/livesync/etc"
if [[ ! -f $LIVESYNC_ENV ]]; then
  cat > "$LIVESYNC_ENV" <<EOF
COUCHDB_USER=admin
COUCHDB_PASSWORD=$(openssl rand -hex 16)
EOF
  chmod 600 "$LIVESYNC_ENV"
fi
deploy livesync livesync.ini

# plex: host network, not behind caddy (clients connect to :32400 directly).
# Media goes in ~/Media (movies/, tv/, ...). Optional first-start claim:
#   PLEX_CLAIM=claim-xxxx ./setup.sh   (token from https://plex.tv/claim)
mkdir -p "$APPDATA/plex/config" "$APPDATA/plex/transcode" "$HOME/Media/movies" "$HOME/Media/tv"
deploy plex

# plex: rescan libraries by itself when files appear in ~/Media (inotify), instead of
# waiting for "Scan Library Files" in a client app. Partial scan = only the changed folder.
# Hourly scheduled scan as a fallback for changes inotify misses.
# Needs the server claimed (token in Preferences.xml); re-run setup.sh after claiming.
PLEX_PREFS="$APPDATA/plex/config/Library/Application Support/Plex Media Server/Preferences.xml"
for _ in $(seq 30); do curl -fs http://127.0.0.1:32400/identity >/dev/null && break; sleep 2; done
PLEX_TOKEN=$(sed -n 's/.*PlexOnlineToken="\([^"]*\)".*/\1/p' "$PLEX_PREFS" 2>/dev/null || true)
if [[ -n $PLEX_TOKEN ]]; then
  curl -fsS -X PUT -H "X-Plex-Token: $PLEX_TOKEN" "http://127.0.0.1:32400/:/prefs?\
FSEventLibraryUpdatesEnabled=1&FSEventLibraryPartialScanEnabled=1&\
ScheduledLibraryUpdatesEnabled=1&ScheduledLibraryUpdateInterval=3600" &&
    echo "plex: automatic library scan enabled"
else
  echo "plex: not claimed yet; claim it, then re-run setup.sh to enable automatic library scan"
fi

# qbittorrent: web UI behind caddy, downloads in ~/Media/downloads (visible to Plex).
# User is admin; a temporary password is printed in its log on first start,
# change it in the web UI (Tools > Options > Web UI).
mkdir -p "$APPDATA/qbittorrent/config" "$HOME/Media/downloads"
deploy qbittorrent

# code-server: create .env with random login password on first run only
CODE_ENV=$APPDATA/code-server/.env
mkdir -p "$APPDATA/code-server/config"
if [[ ! -f $CODE_ENV ]]; then
  echo "PASSWORD=$(openssl rand -hex 16)" > "$CODE_ENV"
  chmod 600 "$CODE_ENV"
fi
deploy code-server

# guacamole: .env with random DB password and the DB schema, both on first run only.
# Postgres loads initdb.sql only when its data dir is empty.
GUAC_DIR=$APPDATA/guacamole
mkdir -p "$GUAC_DIR"
if [[ ! -f $GUAC_DIR/.env ]]; then
  echo "POSTGRES_PASSWORD=$(openssl rand -hex 24)" > "$GUAC_DIR/.env"
  chmod 600 "$GUAC_DIR/.env"
fi
if [[ ! -s $GUAC_DIR/initdb.sql ]]; then
  podman run --rm docker.io/guacamole/guacamole:1.6.0 \
    /opt/guacamole/bin/initdb.sh --postgresql > "$GUAC_DIR/initdb.sql.tmp"
  mv "$GUAC_DIR/initdb.sql.tmp" "$GUAC_DIR/initdb.sql"
fi
deploy guacamole

# caddy last, once the apps it proxies exist
deploy caddy Caddyfile

echo
echo "App data:   $APPDATA/<app>"
echo "Linkwarden: https://$TS_NAME:8001"
echo "Pi-hole:    https://$TS_NAME:8002/admin"
echo "            password: $(sed -n 's/^FTLCONF_webserver_api_password=//p' "$PIHOLE_ENV")"
echo "FreshRSS:   https://$TS_NAME:8003  (user: admin)"
echo "            password: $(sed -n 's/^ADMIN_PASSWORD=//p' "$FRESHRSS_ENV")"
echo "            API password: $(sed -n 's/^ADMIN_API_PASSWORD=//p' "$FRESHRSS_ENV")"
echo "LiveSync:   https://$TS_NAME:8004  (CouchDB user: admin)"
echo "            password: $(sed -n 's/^COUCHDB_PASSWORD=//p' "$LIVESYNC_ENV")"
echo "Plex:       http://$LAN_IP:32400/web  (claim it from a LAN device; media in ~/Media)"
echo "qBittorrent: https://$TS_NAME:8005  (user: admin)"
echo "            first-start password: podman logs qbittorrent 2>&1 | grep -i password"
echo "code-server: https://$TS_NAME:8006"
echo "            password: $(sed -n 's/^PASSWORD=//p' "$CODE_ENV")"
echo "Guacamole: https://$TS_NAME:8007  (first login: guacadmin / guacadmin, change it!)"
echo "DNS:       $LAN_IP (LAN), $TS_IP (tailnet)"
echo "Logs: cd $APPDATA/<app> && podman-compose -f <app>.yaml logs -f"
