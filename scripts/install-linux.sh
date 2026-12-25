#!/usr/bin/env bash
# LopyMarket installer for Linux (Raspberry Pi OS, Ubuntu, Debian).
# Installs Node.js 22 and Git if needed, downloads the app to /opt/lopymarket and
# registers the worker and the dashboard as services that start on boot.
# Run it again any time to update.
#
#   curl -fsSL https://raw.githubusercontent.com/cosmin483/LopyMarket/main/scripts/install-linux.sh | sudo bash
set -euo pipefail

REPO=https://github.com/cosmin483/LopyMarket.git
DIR=/opt/lopymarket
PORT=3000
step() { printf '\n\033[33m==> %s\033[0m\n' "$1"; }

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo."; exit 1; }

step "Checking Node.js and Git"
need_node=1
if command -v node >/dev/null && [ "$(node -v | sed 's/v\([0-9]*\).*/\1/')" -ge 20 ]; then need_node=0; fi
if [ $need_node -eq 1 ]; then
  apt-get update -qq && apt-get install -y -qq ca-certificates curl gnupg git
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y -qq nodejs
fi
command -v git >/dev/null || apt-get install -y -qq git
echo "Node $(node -v)"

step "Getting the app into $DIR"
id lopymarket >/dev/null 2>&1 || useradd --system --home "$DIR" --shell /usr/sbin/nologin lopymarket
if [ -d "$DIR/.git" ]; then git -C "$DIR" pull --ff-only; else git clone "$REPO" "$DIR"; fi
cd "$DIR"

if [ ! -f .env ]; then
  step "Settings"
  read -r -p "Neon connection string (postgresql://...): " DB </dev/tty
  case "$DB" in postgres*) ;; *) echo "That does not look like a Postgres connection string."; exit 1;; esac
  read -r -p "Dashboard password (leave empty for none): " PW </dev/tty
  { echo "DATABASE_URL=$DB"; [ -n "$PW" ] && echo "DASHBOARD_PASSWORD=$PW"; } > .env
  chmod 600 .env
fi

step "Installing packages and building the dashboard (slow on a Pi, be patient)"
systemctl stop lopymarket-worker lopymarket-dashboard 2>/dev/null || true
chown -R lopymarket:lopymarket "$DIR"
sudo -u lopymarket env NEXT_TELEMETRY_DISABLED=1 npm ci --no-audit --no-fund
sudo -u lopymarket env NEXT_TELEMETRY_DISABLED=1 npm run build

step "Registering services"
NODE=$(command -v node)
cat > /etc/systemd/system/lopymarket-worker.service <<EOF
[Unit]
Description=LopyMarket worker
After=network-online.target
Wants=network-online.target

[Service]
User=lopymarket
WorkingDirectory=$DIR
ExecStart=$NODE --env-file=$DIR/.env $DIR/src/worker/index.js
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/lopymarket-dashboard.service <<EOF
[Unit]
Description=LopyMarket dashboard
After=network-online.target

[Service]
User=lopymarket
WorkingDirectory=$DIR
Environment=NEXT_TELEMETRY_DISABLED=1
ExecStart=$NODE $DIR/node_modules/next/dist/bin/next start -p $PORT
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now lopymarket-worker lopymarket-dashboard

step "Checking"
sleep 15
journalctl -u lopymarket-worker -n 8 --no-pager || true
IP=$(hostname -I 2>/dev/null | awk '{print $1}')
printf '\n\033[32mDone.\033[0m\n'
echo "  Dashboard:   http://${IP:-localhost}:$PORT"
echo "  Worker logs: journalctl -u lopymarket-worker -f"
echo "  Update:      run the same install command again"
