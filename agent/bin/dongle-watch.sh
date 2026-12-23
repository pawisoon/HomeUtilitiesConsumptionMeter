#!/usr/bin/env bash
# Runs every minute. Tells the panel how the dongle is doing, restarts it when
# somebody pressed the button there, and restarts it unasked when it has
# dropped off USB.
#
# The panel lives in the cloud and cannot reach this machine, so this script
# asks it for work. The only thing it can be asked for is a restart; nothing
# the panel sends is ever run as a command.

set -uo pipefail

ETC="${HOME_UTILITIES_ETC:-/etc/home-utilities}"
VAR="${HOME_UTILITIES_VAR:-/var/lib/home-utilities}"
LOG="${HOME_UTILITIES_LOG:-/var/log/home-utilities.log}"
LOCK="${HOME_UTILITIES_LOCK:-/run/lock/home-utilities-dongle.lock}"
SYSFS="${HOME_UTILITIES_SYSFS:-/sys/bus/usb}"
BIN=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# shellcheck source=/dev/null
source "$ETC/config.env"

RESET_AFTER_FAILURES="${RESET_AFTER_FAILURES:-2}"

DIR="$VAR/dongle"
LOCATION="$DIR/location"     # where the stick was last seen, for reset-dongle.sh
ABSENT="$DIR/absent"         # checks in a row without the stick on USB
ACK="$DIR/ack.json"          # result of a requested restart, until the panel has it

mkdir -p "$DIR"
log() { echo "$(date -Iseconds) [dongle] $*" >> "$LOG"; }

USB=false
check_usb() {
  local devices dev
  devices=$(lsusb 2>/dev/null)
  USB=false
  grep -qiE "0bda:283[28]" <<<"$devices" || return 0
  USB=true
  for dev in "$SYSFS"/devices/*; do
    [ "$(cat "$dev/idVendor" 2>/dev/null)" = 0bda ] || continue
    case "$(cat "$dev/idProduct" 2>/dev/null)" in
      2832 | 2838) basename "$dev" > "$LOCATION"; return 0 ;;
    esac
  done
}

status_json() {
  USB="$USB" python3 - "$ETC" "$VAR" "$ACK" <<'PY'
import glob, json, os, sys

etc, var, ack_file = sys.argv[1:4]

def text(path):
    try:
        with open(path) as fh:
            return fh.read().strip()
    except OSError:
        return ""

def data(path):
    try:
        return json.loads(text(path))
    except ValueError:
        return None

meters = {}
for conf in sorted(glob.glob(f"{etc}/meters.d/*.conf")):
    name = os.path.basename(conf)[:-len(".conf")]
    failures = text(f"{var}/{name}/failures")
    # "ok", or "<reason> <epoch>" while an alert is open.
    problem = text(f"{var}/{name}/alert.state").split(" ")[0]
    meters[name] = {
        "failures": int(failures) if failures.isdigit() else 0,
        "last": (data(f"{var}/{name}/last.json") or {}).get("timestamp"),
        "problem": None if problem in ("", "ok") else problem,
    }

out = {"usb_present": os.environ["USB"] == "true", "meters": meters}
last_reset = data(f"{var}/dongle/last-reset.json")
if last_reset:
    out["last_reset"] = last_reset
ack = data(ack_file)
if ack:
    out["ack"] = ack
print(json.dumps(out))
PY
}

# Prints the id of a requested restart, or nothing.
heartbeat() {
  [ -n "${PANEL_URL:-}" ] && [ -n "${PANEL_TOKEN:-}" ] || return 0
  local reply
  reply=$(curl -fsS --max-time 20 -X POST "$PANEL_URL/api/agent/heartbeat" \
    -H "Authorization: Bearer $PANEL_TOKEN" \
    -H 'Content-Type: application/json' \
    --data "$(status_json)" 2>/dev/null) || return 0
  rm -f "$ACK"
  python3 -c '
import json, sys
try:
    command = json.load(sys.stdin).get("command") or {}
except (ValueError, AttributeError):
    command = {}
if command.get("action") == "restart" and type(command.get("id")) is int:
    print(command["id"])
' <<<"$reply"
}

# Kept on disk until a heartbeat delivers it, so a network blip right after a
# restart does not lose the answer.
save_ack() {
  local id="$1" status="$2"
  python3 - "$id" "$status" "$DIR/last-reset.json" > "$ACK" <<'PY'
import json, sys
ident, status, path = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
result = {}
if status in (0, 1):
    try:
        with open(path) as fh:
            result = json.load(fh)
    except (OSError, ValueError):
        pass
print(json.dumps({
    "id": ident,
    "ok": status == 0,
    "method": result.get("method", "none"),
    "detail": result.get("detail", "") if status != 3 else "busy",
}))
PY
}

# A restart that worked is only half the answer. Meters that were failing get
# read now, rather than leaving the panel to say so until the next hour.
read_failing_meters() {
  local file
  for file in "$VAR"/*/failures; do
    [ "$(cat "$file" 2>/dev/null || echo 0)" -gt 0 ] || continue
    systemctl start --no-block "home-utilities-read@$(basename "$(dirname "$file")").service"
  done
}

check_usb
ID=$(heartbeat)

if [ -n "$ID" ]; then
  log "restart requested from the panel (request $ID)"
  "$BIN/reset-dongle.sh" manual
  status=$?
  save_ack "$ID" "$status"
  check_usb
  heartbeat >/dev/null
  [ "$status" -eq 0 ] && read_failing_meters
  exit 0
fi

if [ "$USB" = true ]; then
  echo 0 > "$ABSENT"
  exit 0
fi

# Off the bus. A reading or a restart in progress may be the reason, so only
# count the minutes when nobody holds the radio, and wait for a second one:
# someone moving the stick to another port takes a moment too.
[ "$RESET_AFTER_FAILURES" -gt 0 ] || exit 0
( flock -n 9 ) 9>"$LOCK" || exit 0
n=$(( $(cat "$ABSENT" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$ABSENT"
[ "$n" -ge 2 ] || exit 0

# A machine that never had a dongle has nothing to restart.
[ -f "$LOCATION" ] || [ -n "${DONGLE_HUB:-}" ] || [ -n "${DONGLE_RESET_CMD:-}" ] || exit 0

"$BIN/reset-dongle.sh" auto
status=$?
if [ "$status" -ne 3 ]; then
  check_usb
  heartbeat >/dev/null
fi
[ "$status" -eq 0 ] && read_failing_meters
exit 0
