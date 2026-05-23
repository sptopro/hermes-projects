#!/usr/bin/env bash
set -euo pipefail

# Install Home Assistant custom integrations for Yandex Station / Alice.
# Target: Home Assistant Container on mini PC with config at /opt/homeassistant/config.
# Installs:
#   - HACS
#   - AlexxIT/YandexStation
#   - dext0r/yandex_smart_home
#
# Usage:
#   sudo bash install-ha-yandex-integrations.sh
# Optional:
#   HA_CONFIG_DIR=/path/to/config sudo -E bash install-ha-yandex-integrations.sh
#   RESTART_HA=1 sudo -E bash install-ha-yandex-integrations.sh

HA_CONFIG_DIR="${HA_CONFIG_DIR:-/opt/homeassistant/config}"
CUSTOM_DIR="$HA_CONFIG_DIR/custom_components"
BACKUP_ROOT="$HA_CONFIG_DIR/backups/custom_components_$(date +%Y%m%d-%H%M%S)"
TMP_DIR="$(mktemp -d)"
RESTART_HA="${RESTART_HA:-ask}"

cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

log() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
fail() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

need_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    fail "Run as root: sudo bash $0"
  fi
}

install_packages() {
  local missing=()
  for bin in curl python3 tar; do
    command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
  done
  if (( ${#missing[@]} )); then
    log "Installing required packages: ${missing[*]}"
    apt-get update
    apt-get install -y curl python3 tar ca-certificates
  fi
}

latest_release_json() {
  local repo="$1"
  curl -fsSL "https://api.github.com/repos/${repo}/releases/latest"
}

json_field() {
  python3 -c 'import json,sys; data=json.load(sys.stdin); print(data.get(sys.argv[1], ""))' "$1"
}

asset_url_by_name() {
  local name="$1"
  python3 -c 'import json,sys; data=json.load(sys.stdin); name=sys.argv[1]
for a in data.get("assets", []):
    if a.get("name") == name:
        print(a.get("browser_download_url", "")); break
' "$name"
}

backup_existing() {
  mkdir -p "$CUSTOM_DIR" "$BACKUP_ROOT"
  local names=(hacs yandex_station yandex_smart_home)
  local copied=0
  for name in "${names[@]}"; do
    if [[ -e "$CUSTOM_DIR/$name" ]]; then
      log "Backing up existing $name to $BACKUP_ROOT/$name"
      cp -a "$CUSTOM_DIR/$name" "$BACKUP_ROOT/$name"
      copied=1
    fi
  done
  if [[ "$copied" == 0 ]]; then
    rmdir "$BACKUP_ROOT" 2>/dev/null || true
    log "No existing custom components to back up"
  else
    log "Backup created: $BACKUP_ROOT"
  fi
}

extract_zip() {
  local zip="$1"
  local out="$2"
  python3 - "$zip" "$out" <<'PY'
import sys, zipfile
zip_path, out_dir = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(zip_path) as z:
    z.extractall(out_dir)
PY
}

copy_component_from_tree() {
  local tree="$1"
  local component_dir="$2"
  local manifest src

  # Common layouts:
  #   custom_components/<component>/manifest.json
  #   <component>/manifest.json
  #   manifest.json + component files directly at archive root (HACS zip)
  if [[ -f "$tree/custom_components/$component_dir/manifest.json" ]]; then
    src="$tree/custom_components/$component_dir"
  elif [[ -f "$tree/$component_dir/manifest.json" ]]; then
    src="$tree/$component_dir"
  elif [[ -f "$tree/manifest.json" ]]; then
    src="$tree"
  else
    manifest="$(find "$tree" -type f -name manifest.json -path "*/${component_dir}/manifest.json" -print -quit || true)"
    if [[ -n "$manifest" ]]; then
      src="$(dirname "$manifest")"
    else
      # Last resort: if exactly one manifest exists, use it. This handles flat release zips.
      local count
      count="$(find "$tree" -type f -name manifest.json | wc -l)"
      if [[ "$count" == "1" ]]; then
        src="$(dirname "$(find "$tree" -type f -name manifest.json -print -quit)")"
      else
        warn "Archive tree for $component_dir:"
        find "$tree" -maxdepth 3 -type f | sed 's#^#  #' | head -80 >&2 || true
        fail "Could not locate $component_dir manifest.json inside archive"
      fi
    fi
  fi

  rm -rf "$CUSTOM_DIR/$component_dir"
  mkdir -p "$CUSTOM_DIR/$component_dir"
  cp -a "$src/." "$CUSTOM_DIR/$component_dir/"
  [[ -f "$CUSTOM_DIR/$component_dir/manifest.json" ]] || fail "Install failed: $CUSTOM_DIR/$component_dir/manifest.json missing"
}

install_zip_component() {
  local repo="$1" asset="$2" component_dir="$3"
  local json url version zip out

  log "Resolving latest release for $repo"
  json="$(latest_release_json "$repo")"
  version="$(printf '%s' "$json" | json_field tag_name)"
  url="$(printf '%s' "$json" | asset_url_by_name "$asset")"
  [[ -n "$url" ]] || fail "Asset $asset not found in $repo release $version"

  log "Downloading $repo $version ($asset)"
  zip="$TMP_DIR/${asset}"
  curl -fL --retry 3 --retry-delay 2 -o "$zip" "$url"

  out="$TMP_DIR/${component_dir}_zip"
  mkdir -p "$out"
  extract_zip "$zip" "$out"

  log "Installing $component_dir"
  copy_component_from_tree "$out" "$component_dir"
  log "Installed $component_dir from $repo $version"
}

install_tar_component() {
  local repo="$1" component_dir="$2"
  local json url version tarball out rootdir src

  log "Resolving latest release for $repo"
  json="$(latest_release_json "$repo")"
  version="$(printf '%s' "$json" | json_field tag_name)"
  url="$(printf '%s' "$json" | json_field tarball_url)"
  [[ -n "$url" ]] || fail "tarball_url not found for $repo release $version"

  log "Downloading $repo $version"
  tarball="$TMP_DIR/${component_dir}.tgz"
  curl -fL --retry 3 --retry-delay 2 -o "$tarball" "$url"

  out="$TMP_DIR/${component_dir}_tar"
  mkdir -p "$out"
  tar -xzf "$tarball" -C "$out"
  rootdir="$(find "$out" -mindepth 1 -maxdepth 1 -type d -print -quit)"
  [[ -n "$rootdir" ]] || fail "Could not unpack $repo $version"

  log "Installing $component_dir"
  copy_component_from_tree "$rootdir" "$component_dir"
  log "Installed $component_dir from $repo $version"
}

fix_permissions() {
  log "Fixing permissions"
  chown -R root:root "$CUSTOM_DIR/hacs" "$CUSTOM_DIR/yandex_station" "$CUSTOM_DIR/yandex_smart_home" 2>/dev/null || true
  find "$CUSTOM_DIR/hacs" "$CUSTOM_DIR/yandex_station" "$CUSTOM_DIR/yandex_smart_home" -type d -exec chmod 755 {} +
  find "$CUSTOM_DIR/hacs" "$CUSTOM_DIR/yandex_station" "$CUSTOM_DIR/yandex_smart_home" -type f -exec chmod 644 {} +
}

show_next_steps() {
  cat <<EOF

Installed components:
  $CUSTOM_DIR/hacs
  $CUSTOM_DIR/yandex_station
  $CUSTOM_DIR/yandex_smart_home

Next in Home Assistant UI:
  1. Settings -> Devices & services -> Add integration -> HACS
  2. Restart Home Assistant if UI asks.
  3. Settings -> Devices & services -> Add integration -> Yandex Station
     Login with the Yandex account that owns Station Midi.
  4. Optional for Alice -> HA devices:
     Settings -> Devices & services -> Add integration -> Yandex Smart Home

Notes:
  - Yandex Station local mode works best when HA and Station Midi are on the same LAN.
  - For Yandex Smart Home, easiest path is usually Yaha Cloud from the integration docs.
EOF
}

restart_ha_if_requested() {
  local do_restart="$RESTART_HA"
  if [[ "$do_restart" == "ask" ]]; then
    if [[ -t 0 ]]; then
      read -r -p "Restart homeassistant-docker.service now? [y/N] " ans
      case "$ans" in y|Y|yes|YES) do_restart=1 ;; *) do_restart=0 ;; esac
    else
      do_restart=0
    fi
  fi

  if [[ "$do_restart" == "1" || "$do_restart" == "true" || "$do_restart" == "yes" ]]; then
    log "Restarting Home Assistant"
    if systemctl list-unit-files | grep -q '^homeassistant-docker.service'; then
      systemctl restart homeassistant-docker.service
      systemctl status homeassistant-docker.service --no-pager -l || true
    elif docker ps --format '{{.Names}}' | grep -qx 'homeassistant'; then
      docker restart homeassistant
    else
      warn "Could not find homeassistant-docker.service or homeassistant container. Restart HA manually."
    fi
  else
    warn "Home Assistant not restarted. Restart when ready: sudo systemctl restart homeassistant-docker.service"
  fi
}

main() {
  need_root
  [[ -d "$HA_CONFIG_DIR" ]] || fail "Home Assistant config dir not found: $HA_CONFIG_DIR"
  install_packages
  backup_existing

  install_zip_component "hacs/integration" "hacs.zip" "hacs"
  install_tar_component "AlexxIT/YandexStation" "yandex_station"
  install_zip_component "dext0r/yandex_smart_home" "yandex_smart_home.zip" "yandex_smart_home"

  fix_permissions
  show_next_steps
  restart_ha_if_requested
  log "Done"
}

main "$@"
