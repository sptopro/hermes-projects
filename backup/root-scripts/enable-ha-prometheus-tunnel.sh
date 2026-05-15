#!/usr/bin/env bash
set -euo pipefail

SERVER="178.236.253.230"
SSH_KEY="/home/r3d/.ssh/jarvis"
HA_CONFIG_DIR="/opt/homeassistant/config"
HA_CONFIG="$HA_CONFIG_DIR/configuration.yaml"
TUNNEL_SERVICE="/etc/systemd/system/ha-prometheus-tunnel.service"

if [[ $EUID -ne 0 ]]; then
  echo "Run as root: sudo bash $0" >&2
  exit 1
fi

mkdir -p "$HA_CONFIG_DIR"
touch "$HA_CONFIG"
cp -a "$HA_CONFIG" "$HA_CONFIG.bak-$(date +%Y%m%d-%H%M%S)"

ensure_block() {
  local key="$1"
  local block="$2"
  if ! grep -Eq "^${key}:" "$HA_CONFIG"; then
    printf '\n%s\n' "$block" >> "$HA_CONFIG"
  fi
}

ensure_block "default_config" "default_config:"
ensure_block "bluetooth" "bluetooth:"

if ! grep -Eq '^prometheus:' "$HA_CONFIG"; then
  cat >> "$HA_CONFIG" <<'YAML'

prometheus:
  namespace: homeassistant
  requires_auth: "<REDACTED>"
YAML
else
  echo "prometheus: already present in $HA_CONFIG; leaving existing settings unchanged"
fi

if [[ ! -f "$SSH_KEY" ]]; then
  echo "SSH key not found: $SSH_KEY" >&2
  echo "Edit SSH_KEY in this script or create/copy the key first." >&2
  exit 1
fi

cat > "$TUNNEL_SERVICE" <<EOF
[Unit]
Description=Reverse SSH tunnel for Home Assistant Prometheus metrics
After=network-online.target homeassistant-docker.service
Wants=network-online.target

[Service]
Type=simple
User=r3d
ExecStart=/usr/bin/ssh -NT \
  -o ExitOnForwardFailure=yes \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=3 \
  -o IdentitiesOnly=yes \
  -i $SSH_KEY \
  -R 127.0.0.1:18123:127.0.0.1:8123 \
  root@$SERVER
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now ha-prometheus-tunnel.service
systemctl restart homeassistant-docker.service

echo "Done. Check:"
echo "  systemctl status ha-prometheus-tunnel.service --no-pager"
echo "  curl -fsS http://127.0.0.1:8123/api/prometheus | head"
