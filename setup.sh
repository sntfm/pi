#!/usr/bin/env bash

set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
APPDATA=$HOME/AppData
IP=$(hostname -I | awk '{print $1}')

# deploy <app> [extra files...]: copy yaml/<app>.yaml (+ extras) to ~/AppData/<app> and start it.
# Relative volume paths in the yaml (./data etc.) therefore land in ~/AppData/<app>/.
deploy() {
  local app=$1; shift
  local dir=$APPDATA/$app
  mkdir -p "$dir"
  cp "$SRC/yaml/$app.yaml" "$dir/"
  for f in "$@"; do cp "$SRC/yaml/$f" "$dir/"; done
  (cd "$dir" && podman-compose -f "$app.yaml" pull && podman-compose -f "$app.yaml" up -d)
}

sudo apt-get update
sudo apt-get install -y curl nano tmux openssl git podman podman-compose netavark aardvark-dns

# keep your containers running after you log out
sudo loginctl enable-linger "$USER"

# start containers with a restart policy again on boot
systemctl --user enable --now podman-restart.service

# allow rootless podman to bind dns (53) and http (80/443)
echo 'net.ipv4.ip_unprivileged_port_start=53' | sudo tee /etc/sysctl.d/99-podman-ports.conf
sudo sysctl --system

# tailscale
command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh

echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/99-tailscale.conf
echo 'net.ipv6.conf.all.forwarding = 1' | sudo tee -a /etc/sysctl.d/99-tailscale.conf
sudo sysctl -p /etc/sysctl.d/99-tailscale.conf

# log in only if not already connected; 'tailscale up' errors on re-runs with changed flags
tailscale status >/dev/null 2>&1 || sudo tailscale up
# 'set' is idempotent, safe on every run
sudo tailscale set --ssh --advertise-exit-node

sudo tailscale serve --bg 3000

mkdir -p "$APPDATA"

# pi-hole: create .env with a random web UI password on first run only
mkdir -p "$APPDATA/pihole"
if [[ ! -f $APPDATA/pihole/.env ]]; then
  echo "FTLCONF_webserver_api_password=$(openssl rand -hex 16)" > "$APPDATA/pihole/.env"
  chmod 600 "$APPDATA/pihole/.env"
fi
deploy pihole

# linkwarden: create .env with random secrets on first run only
mkdir -p "$APPDATA/linkwarden"
if [[ ! -f $APPDATA/linkwarden/.env ]]; then
  cat > "$APPDATA/linkwarden/.env" <<EOF
NEXTAUTH_URL=http://$IP:3000/api/v1/auth
NEXTAUTH_SECRET=$(openssl rand -hex 32)
POSTGRES_PASSWORD=$(openssl rand -hex 24)
MEILI_MASTER_KEY=$(openssl rand -hex 32)
EOF
  chmod 600 "$APPDATA/linkwarden/.env"
fi
deploy linkwarden

# caddy: reload so a changed Caddyfile is picked up on re-runs
deploy caddy Caddyfile
podman exec caddy caddy reload --config /etc/caddy/Caddyfile

echo
echo "App data:   $APPDATA/<app>"
echo "Pi-hole:    http://$IP:8080/admin   (http://pihole.lan)"
echo "            password: $(cut -d= -f2- "$APPDATA/pihole/.env")"
echo "Linkwarden: http://$IP:3000         (http://links.lan)"
echo "Add pihole.lan and links.lan as Local DNS Records in Pi-hole pointing to $IP"
echo "Logs: cd $APPDATA/<app> && podman-compose -f <app>.yaml logs -f"
