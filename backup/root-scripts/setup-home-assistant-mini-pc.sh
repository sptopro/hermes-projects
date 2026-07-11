#!/usr/bin/env bash
set -euo pipefail

VPS_HOST="178.236.253.230"
VPS_USER="root"
SSH_KEY="/home/r3d/.ssh/jarvis"
HA_REMOTE_PORT="18123"
HA_LOCAL_PORT="8123"
CONFIG_DIR="/opt/homeassistant/config"
COMPOSE_DIR="/opt/homeassistant"
TUNNEL_SERVICE="mini-pc-node-exporter-tunnel.service"

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "== Install Docker, Compose plugin, BlueZ, Bluetooth tools =="
apt-get update
apt-get install -y docker.io bluez bluetooth rfkill curl jq autossh
systemctl enable --now docker bluetooth

if command -v rfkill >/dev/null 2>&1; then
  rfkill unblock bluetooth || true
fi

if command -v bluetoothctl >/dev/null 2>&1; then
  bluetoothctl power on || true
  bluetoothctl agent NoInputNoOutput || true
  bluetoothctl default-agent || true
fi

echo "== Create Home Assistant config =="
install -d -m 0755 "$CONFIG_DIR"
if [[ ! -f "$CONFIG_DIR/configuration.yaml" ]]; then
  cat >"$CONFIG_DIR/configuration.yaml" <<'EOF'
# Home Assistant minimal config for Docker + Prometheus/Grafana integration.
default_config:

# Needed for BLE integrations/discovery; Xiaomi Mijia sensors flashed with
# BTHome/PVVX/ATC firmware are usually discovered through Bluetooth/BTHome.
bluetooth:

# Prometheus endpoint for VPS Prometheus scrape through localhost reverse tunnel:
# http://127.0.0.1:18123/api/prometheus on the VPS side.
# This endpoint is reachable only through the SSH reverse tunnel on VPS localhost.
prometheus:
  namespace: homeassistant
  requires_auth: "<REDACTED>"
EOF
else
  cp -a "$CONFIG_DIR/configuration.yaml" "$CONFIG_DIR/configuration.yaml.bak-$(date +%Y%m%d-%H%M%S)"
  if ! grep -qE '^default_config:' "$CONFIG_DIR/configuration.yaml"; then
    printf '\ndefault_config:\n' >>"$CONFIG_DIR/configuration.yaml"
  fi
  if ! grep -qE '^bluetooth:' "$CONFIG_DIR/configuration.yaml"; then
    printf '\nbluetooth:\n' >>"$CONFIG_DIR/configuration.yaml"
  fi
  if ! grep -qE '^prometheus:' "$CONFIG_DIR/configuration.yaml"; then
    cat >>"$CONFIG_DIR/configuration.yaml" <<'EOF'

prometheus:
  namespace: homeassistant
  requires_auth: "<REDACTED>"
EOF
  fi
fi

cat >"$COMPOSE_DIR/docker-run.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
docker rm -f homeassistant 2>/dev/null || true
docker pull ghcr.io/home-assistant/home-assistant:stable
docker run -d \
  --name homeassistant \
  --network host \
  --privileged \
  --restart unless-stopped \
  -e TZ=Europe/Moscow \
  -v /opt/homeassistant/config:/config \
  -v /etc/localtime:/etc/localtime:ro \
  -v /run/dbus:/run/dbus:ro \
  ghcr.io/home-assistant/home-assistant:stable
EOF
chmod +x "$COMPOSE_DIR/docker-run.sh"

echo "== Start Home Assistant container =="
"$COMPOSE_DIR/docker-run.sh"

echo "== Extend existing reverse SSH tunnel with Home Assistant port =="
if [[ -f "/etc/systemd/system/${TUNNEL_SERVICE}" ]]; then
  cp -a "/etc/systemd/system/${TUNNEL_SERVICE}" "/etc/systemd/system/${TUNNEL_SERVICE}.bak-$(date +%Y%m%d-%H%M%S)"
  if ! grep -q "127.0.0.1:${HA_REMOTE_PORT}:127.0.0.1:${HA_LOCAL_PORT}" "/etc/systemd/system/${TUNNEL_SERVICE}"; then
    python3 - <<PY
from pathlib import Path
p=Path('/etc/systemd/system/${TUNNEL_SERVICE}')
s=p.read_text()
needle='  -R 127.0.0.1:19100:127.0.0.1:9100 \\\\\n'
insert='  -R 127.0.0.1:${HA_REMOTE_PORT}:127.0.0.1:${HA_LOCAL_PORT} \\\\\n'
if needle in s:
    s=s.replace(needle, needle+insert)
else:
    marker='  ${VPS_USER}@${VPS_HOST}'
    s=s.replace(marker, insert+marker)
p.write_text(s)
PY
    systemctl daemon-reload
    systemctl restart "$TUNNEL_SERVICE"
  fi
else
  cat >"/etc/systemd/system/mini-pc-homeassistant-tunnel.service" <<EOF
[Unit]
Description=Reverse SSH tunnel for Home Assistant to VPS localhost
After=network-online.target docker.service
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
  -R 127.0.0.1:${HA_REMOTE_PORT}:127.0.0.1:${HA_LOCAL_PORT} \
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
  systemctl enable --now mini-pc-homeassistant-tunnel.service
fi

echo "== Wait for Home Assistant HTTP =="
for i in {1..60}; do
  if curl -fsS "http://127.0.0.1:${HA_LOCAL_PORT}/" >/dev/null 2>&1; then
    echo "Home Assistant HTTP is responding on localhost:${HA_LOCAL_PORT}"
    break
  fi
  sleep 5
  if [[ "$i" == "60" ]]; then
    echo "WARN: Home Assistant did not answer within 5 minutes; check docker logs homeassistant" >&2
  fi
done

echo "== BLE scan for Xiaomi/Mijia sensors, 60 seconds =="
SCAN_LOG="/opt/homeassistant/ble-scan-$(date +%Y%m%d-%H%M%S).log"
if command -v timeout >/dev/null 2>&1 && command -v bluetoothctl >/dev/null 2>&1; then
  timeout 60s bluetoothctl --timeout 60 scan le >"$SCAN_LOG" 2>&1 || true
  echo "BLE scan saved to: $SCAN_LOG"
  grep -Ei 'xiaomi|mijia|lywsd|atc|bt|thermo|temp|humidity|sensor|device' "$SCAN_LOG" || true
else
  echo "WARN: bluetoothctl/timeout missing; cannot scan BLE" >&2
fi

echo "== Verification =="
systemctl --no-pager --plain status docker bluetooth "$TUNNEL_SERVICE" 2>/dev/null || true
docker ps --filter name=homeassistant
ss -ltnp | grep -E ':8123|:9100' || true
curl -fsS "http://127.0.0.1:${HA_LOCAL_PORT}/" -o /dev/null && echo "HA local HTTP: OK" || echo "HA local HTTP: FAIL"
echo "Open locally in the apartment network: http://<mini-pc-ip>:8123"
echo "VPS Prometheus will scrape through: 127.0.0.1:${HA_REMOTE_PORT}/api/prometheus"
