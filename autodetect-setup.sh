#!/usr/bin/env bash
set -euo pipefail

PRODUCT="OpenLinkHub"
SERVICE_NAME="OpenLinkHub.service"
DRY_RUN=false
APP_DIR=""

usage() {
  cat <<EOF
Usage: sudo ./autodetect-setup.sh [options]

Detects Corsair memory and configures OpenLinkHub to control it.
Run as your desktop user with sudo, or as root.

Options:
  --dry-run          Show what would change without writing anything
  --app-dir DIR      OpenLinkHub install directory (default: auto-detect)
  -h, --help         Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --app-dir)
      APP_DIR="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ $EUID -eq 0 ]]; then
  TARGET_USER="${SUDO_USER:-root}"
else
  TARGET_USER="$USER"
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"

section() {
  printf '\n== %s ==\n' "$1"
}

info() {
  printf '[INFO] %s\n' "$1"
}

warn() {
  printf '[WARN] %s\n' "$1" >&2
}

as_root() {
  if [[ $EUID -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

find_app_dir() {
  local candidate
  for candidate in \
    "${APP_DIR:-}" \
    "$TARGET_HOME/.local/opt/$PRODUCT" \
    "$TARGET_HOME/$PRODUCT" \
    "/opt/$PRODUCT" \
    "$PWD"; do
    if [[ -n "$candidate" && -f "$candidate/config.json" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

detect_smbus() {
  local name bus best="" best_count=0
  local -A counts=()

  for name in /sys/bus/i2c/devices/*-005[0-7]; do
    [[ -e "$name/name" ]] || continue
    case "$(cat "$name/name" 2>/dev/null)" in
      spd5118|ee1004)
        bus="i2c-$(basename "$name" | cut -d- -f1)"
        counts["$bus"]=$(( ${counts["$bus"]:-0} + 1 ))
        ;;
    esac
  done

  if (( ${#counts[@]} == 0 )); then
    return 0
  fi

  for bus in "${!counts[@]}"; do
    if (( counts["$bus"] > best_count )) || { (( counts["$bus"] == best_count )) && [[ "$bus" < "$best" ]]; }; then
      best="$bus"
      best_count="${counts["$bus"]}"
    fi
  done

  [[ -n "$best" ]] && printf '%s\n' "$best"
}

restart_service() {
  if [[ "$DRY_RUN" == true ]]; then
    info "Would restart $SERVICE_NAME"
    return
  fi

  if [[ -f "/etc/systemd/system/$SERVICE_NAME" || -f "/usr/lib/systemd/system/$SERVICE_NAME" ]]; then
    as_root systemctl restart "$SERVICE_NAME"
    return
  fi

  if [[ $EUID -eq 0 ]]; then
    local uid
    uid="$(id -u "$TARGET_USER")"
    runuser -u "$TARGET_USER" -- env \
      XDG_RUNTIME_DIR="/run/user/$uid" \
      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
      systemctl --user restart "$SERVICE_NAME"
  else
    systemctl --user restart "$SERVICE_NAME"
  fi
}

if ! APP_DIR="$(find_app_dir)"; then
  echo "Could not find $PRODUCT/config.json. Pass --app-dir." >&2
  exit 1
fi
CONFIG="$APP_DIR/config.json"

section "OpenLinkHub"
info "Install directory: $APP_DIR"
info "User: $TARGET_USER"

section "Corsair devices"
if command -v lsusb >/dev/null 2>&1; then
  CORSAIR_USB="$(lsusb | awk '/1b1c:/{print}')" || true
  if [[ -n "$CORSAIR_USB" ]]; then
    printf '%s\n' "$CORSAIR_USB"
  else
    warn "No Corsair USB devices found"
  fi
else
  warn "lsusb not installed; skipping USB summary"
fi

section "Fan note"
info "Commander Core/XT fans and AIO channels are detected automatically."
info "Lighting Node CORE LED type and fan count cannot be detected by the hub."
info "Choose them once at http://127.0.0.1:27003/ (Lighting Node CORE page)."

section "Memory detection"
if ! command -v dmidecode >/dev/null 2>&1; then
  warn "dmidecode not installed; cannot read the memory part number"
  exit 0
fi

DMI="$(as_root dmidecode -t memory 2>/dev/null || true)"
MEM_TYPE="$(awk -F: '/Type: DDR[45]/{gsub(/[[:space:]]/, "", $2); print $2; exit}' <<<"$DMI")"
MEM_SKU="$(awk -F: '
  /Part Number:/ {
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
    if ($2 != "" && $2 != "Unknown" && $2 != "Not Specified") { print $2; exit }
  }' <<<"$DMI")"

if [[ -z "$MEM_TYPE" || -z "$MEM_SKU" ]]; then
  warn "Could not read DDR type or part number; leaving memory settings unchanged"
  exit 0
fi

if [[ "$MEM_SKU" != CM* ]]; then
  warn "Memory SKU '$MEM_SKU' is not Corsair; OpenLinkHub memory control supports Corsair modules"
  exit 0
fi

MEM_BUS="$(detect_smbus || true)"
if [[ -z "$MEM_BUS" ]]; then
  warn "Could not find an SPD EEPROM on any i2c bus; leaving memory settings unchanged"
  exit 0
fi

MEM_TYPE_ID=4
[[ "$MEM_TYPE" == "DDR5" ]] && MEM_TYPE_ID=5

info "Type: $MEM_TYPE"
info "SKU:  $MEM_SKU"
info "SMBus: $MEM_BUS"

if [[ "$DRY_RUN" == true ]]; then
  info "Would set memory=true, memorySmBus=$MEM_BUS, memoryType=$MEM_TYPE_ID, memorySku=$MEM_SKU"
else
  if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 is required to update config.json" >&2
    exit 1
  fi

  python3 - "$CONFIG" "$MEM_BUS" "$MEM_TYPE_ID" "$MEM_SKU" <<'PY'
import json
import sys

path, bus, memory_type, sku = sys.argv[1:]
with open(path, encoding="utf-8") as handle:
    config = json.load(handle)

config["memory"] = True
config["memorySmBus"] = bus
config["memoryType"] = int(memory_type)
config["memorySku"] = sku

with open(path, "w", encoding="utf-8") as handle:
    json.dump(config, handle, indent=2)
    handle.write("\n")
PY
  info "Updated $CONFIG"
fi

if [[ -f "/etc/systemd/system/$SERVICE_NAME" || -f "/usr/lib/systemd/system/$SERVICE_NAME" ]]; then
  MEM_OWNER="openlinkhub"
else
  MEM_OWNER="$TARGET_USER"
fi
RULE="KERNEL==\"$MEM_BUS\", MODE=\"0600\", OWNER=\"$MEM_OWNER\""

if [[ "$DRY_RUN" == true ]]; then
  info "Would install /etc/udev/rules.d/98-corsair-memory.rules:"
  printf '  %s\n' "$RULE"
else
  printf '%s\n' "$RULE" | as_root tee /etc/udev/rules.d/98-corsair-memory.rules >/dev/null
  as_root udevadm control --reload-rules
  as_root udevadm trigger --subsystem-match=i2c-dev
  as_root udevadm settle --timeout=15
  info "Installed udev rule for /dev/$MEM_BUS"
fi

restart_service

printf '\nDone.\n'
