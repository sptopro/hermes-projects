#!/usr/bin/env bash
set -euo pipefail

VPS_HOST="178.236.253.230"
VPS_USER="root"
SSH_KEY="/home/r3d/.ssh/jarvis"
REMOTE_PORT="19100"

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "== Stop/remove PostgreSQL =="
systemctl stop postgresql postgresql@18-main 2>/dev/null || true
systemctl disable postgresql postgresql@18-main 2>/dev/null || true
apt-get update
apt-get purge -y 'postgresql*' 'libpq-dev' 'libpq5' || true
apt-get autoremove -y --purge
rm -rf /var/lib/postgresql /etc/postgresql /var/log/postgresql /var/lib/postgresql-common /etc/postgresql-common

echo "== Remove openclaw/goclaw leftovers =="
systemctl stop openclaw goclaw 2>/dev/null || true
systemctl disable openclaw goclaw 2>/dev/null || true
rm -f /etc/systemd/system/openclaw.service /etc/systemd/system/goclaw.service \
      /lib/systemd/system/openclaw.service /lib/systemd/system/goclaw.service \
      /usr/lib/systemd/system/openclaw.service /usr/lib/systemd/system/goclaw.service
rm -rf /opt/openclaw /opt/goclaw /srv/openclaw /srv/goclaw /etc/openclaw /etc/goclaw \
       /var/lib/openclaw /var/lib/goclaw /var/log/openclaw /var/log/goclaw
find /home/r3d -maxdepth 4 \( -iname '*openclaw*' -o -iname '*goclaw*' \) -print -exec rm -rf {} + 2>/dev/null || true
systemctl daemon-reload
systemctl reset-failed || true

echo "== Install and lock down node_exporter =="
apt-get install -y prometheus-node-exporter autossh
cat >/etc/default/prometheus-node-exporter <<'EOF'
ARGS="--web.listen-address=127.0.0.1:9100"
EOF
systemctl enable --now prometheus-node-exporter
systemctl restart prometheus-node-exporter

echo "== Create reverse SSH tunnel to VPS for Prometheus scrape =="
install -d -m 0755 /etc/systemd/system
cat >/etc/systemd/system/mini-pc-node-exporter-tunnel.service <<EOF
[Unit]
Description=Reverse SSH tunnel for mini-pc node_exporter to VPS Prometheus
After=network-online.target prometheus-node-exporter.service
Wants=network-online.target

[Service]
User=r3d
Environment="AUTOSSH_GATETIME=0"
ExecStart=/usr/bin/autossh -M 0 -N \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=3 \
  -o ExitOnForwardFailure=yes \
  -o IdentitiesOnly=yes \
  -i ${SSH_KEY} \
  -R 127.0.0.1:${REMOTE_PORT}:127.0.0.1:9100 \
  ${VPS_USER}@${VPS_HOST}
Restart=always
RestartSec=10
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=read-only
ReadOnlyPaths=/home/r3d/.ssh

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now mini-pc-node-exporter-tunnel.service

sleep 2

echo "== Verification =="
systemctl --no-pager --plain status prometheus-node-exporter mini-pc-node-exporter-tunnel.service || true
ss -ltnp | grep -E '(:5432|:9100)' || true
dpkg -l | grep -Ei 'postgres|postgresql|libpq|openclaw|goclaw' || true
systemctl list-units --all --no-pager --plain | grep -Ei 'postgres|openclaw|goclaw|node-exporter|mini-pc-node-exporter-tunnel' || true
