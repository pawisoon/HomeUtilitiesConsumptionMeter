#!/usr/bin/env bash
# Restart the USB port the RTL-SDR dongle sits in, without anyone unplugging it.
#
#   reset-dongle.sh manual    always try (the button on the panel, or by hand)
#   reset-dongle.sh auto      skip if the last attempt was too recent
#
# Works through these steps and stops at the first one after which the radio
# delivers samples again:
#
#   usbreset     ask the stick to reset, while it is still visible on USB
#   authorized   detach and reattach it in the kernel, if usbreset is missing
#   uhubctl      switch the port's power off and on, if the hub can do that
#   controller   restart the whole USB controller; only if switched on, because
#                every other device on that controller drops out for a moment
#
# DONGLE_RESET_CMD replaces all of them with a command of your own.
#
# Exit status: 0 the dongle works, 1 it does not, 2 bad usage, 3 skipped.

set -uo pipefail

SOURCE="${1:-}"
case "$SOURCE" in
  manual | auto) ;;
  *)
    echo "usage: $(basename "$0") manual|auto" >&2
    exit 2
    ;;
esac

ETC="${HOME_UTILITIES_ETC:-/etc/home-utilities}"
DIR="${HOME_UTILITIES_VAR:-/var/lib/home-utilities}/dongle"
LOG="${HOME_UTILITIES_LOG:-/var/log/home-utilities.log}"
LOCK="${HOME_UTILITIES_LOCK:-/run/lock/home-utilities-dongle.lock}"
SYSFS="${HOME_UTILITIES_SYSFS:-/sys/bus/usb}"

# shellcheck source=/dev/null
source "$ETC/config.env"

SDR_SHARED_SERVICES="${SDR_SHARED_SERVICES:-}"
RESET_COOLDOWN="${RESET_COOLDOWN:-600}"
DONGLE_RESET_CMD="${DONGLE_RESET_CMD:-}"
DONGLE_RESET_CONTROLLER="${DONGLE_RESET_CONTROLLER:-0}"

ATTEMPTS="$DIR/attempts"     # "<epoch of last restart> <failed restarts in a row>"
LOCATION="$DIR/location"     # sysfs name of the port, e.g. 1-4.2, kept for when the stick is gone

mkdir -p "$DIR"
log() { echo "$(date -Iseconds) [dongle] $*" >> "$LOG"; }

# Whoever listens to the radio holds this lock, so a restart never cuts a
# reading short. read-meter.sh calls in with the lock already in its hands.
if [ -z "${DONGLE_LOCK_HELD:-}" ]; then
  exec 9>"$LOCK"
  if ! flock -w 300 9; then
    log "restart skipped: the radio stayed busy for five minutes"
    exit 3
  fi
fi

last=0
failed=0
[ -f "$ATTEMPTS" ] && read -r last failed < "$ATTEMPTS"
last="${last:-0}"
failed="${failed:-0}"

# Two meters can share a dongle, and one restart serves both. After a restart
# that did not help the wait doubles, up to six hours: a stick that is broken
# or sitting in a drawer should not have its port switched all day.
if [ "$SOURCE" = auto ]; then
  wait_for=$RESET_COOLDOWN
  i=0
  while [ "$i" -lt "$failed" ] && [ "$wait_for" -lt 21600 ]; do
    wait_for=$((wait_for * 2))
    i=$((i + 1))
  done
  [ "$failed" -gt 0 ] && [ "$wait_for" -gt 21600 ] && wait_for=21600
  if [ $(($(date +%s) - last)) -lt "$wait_for" ]; then
    log "automatic restart skipped: the last one was under ${wait_for}s ago"
    exit 3
  fi
fi

# Captured first for the reason given in read-meter.sh.
present() {
  local devices
  devices=$(lsusb 2>/dev/null)
  grep -qiE "0bda:283[28]" <<<"$devices"
}

# Being listed on USB proves little, since a hung stick can stay listed. Ask it
# for a moment of radio samples instead.
RADIO_BYTES=524288
alive() {
  local waited=0 got
  until present; do
    [ "$waited" -ge 15 ] && return 1
    sleep 1
    waited=$((waited + 1))
  done
  command -v rtl_sdr >/dev/null || return 0
  sleep 2
  got=$(timeout -k 2 15 rtl_sdr -f 868950000 -s 1600000 -n $((RADIO_BYTES / 2)) - 2>/dev/null | wc -c)
  [ "$got" -ge "$RADIO_BYTES" ]
}

port_of_dongle() {
  local dev
  for dev in "$SYSFS"/devices/*; do
    [ "$(cat "$dev/idVendor" 2>/dev/null)" = 0bda ] || continue
    case "$(cat "$dev/idProduct" 2>/dev/null)" in
      2832 | 2838) basename "$dev"; return 0 ;;
    esac
  done
  return 1
}

try_usbreset() {
  [ -n "$PORT" ] && present && command -v usbreset >/dev/null || return 1
  local bus dev
  bus=$(cat "$SYSFS/devices/$PORT/busnum" 2>/dev/null) || return 1
  dev=$(cat "$SYSFS/devices/$PORT/devnum" 2>/dev/null) || return 1
  timeout 20 usbreset "$(printf '%03d/%03d' "$bus" "$dev")" >/dev/null 2>&1
}

try_authorized() {
  local switch="$SYSFS/devices/$PORT/authorized"
  [ -n "$PORT" ] && present && [ -w "$switch" ] || return 1
  echo 0 > "$switch" || return 1
  sleep 2
  echo 1 > "$switch"
}

try_uhubctl() {
  command -v uhubctl >/dev/null || return 1
  local hub="${DONGLE_HUB:-}" port="${DONGLE_PORT:-}"
  if [ -z "$hub" ] || [ -z "$port" ]; then
    [ -n "$PORT" ] || return 1
    # 1-4.2 is port 2 of hub 1-4, and 1-4 is port 4 of root hub 1.
    case "$PORT" in
      *.*) hub="${PORT%.*}"; port="${PORT##*.}" ;;
      *)   hub="${PORT%%-*}"; port="${PORT##*-}" ;;
    esac
  fi
  timeout 60 uhubctl -l "$hub" -p "$port" -a cycle -d 5 >/dev/null 2>&1
}

try_controller() {
  [ "$DONGLE_RESET_CONTROLLER" = 1 ] && [ -n "$PORT" ] || return 1
  local controller name driver
  controller=$(dirname "$(readlink -f "$SYSFS/devices/usb${PORT%%-*}")")
  name=$(basename "$controller")
  driver=$(readlink -f "$controller/driver") || return 1
  [ -w "$driver/unbind" ] || return 1
  echo "$name" > "$driver/unbind" || return 1
  sleep 3
  echo "$name" > "$driver/bind"
}

try_custom() { timeout 120 bash -c "$DONGLE_RESET_CMD" >/dev/null 2>&1; }

PORT=$(port_of_dongle || cat "$LOCATION" 2>/dev/null || true)

if [ -n "$SDR_SHARED_SERVICES" ] && [ -z "${DONGLE_SERVICES_HELD:-}" ]; then
  log "stopping $SDR_SHARED_SERVICES"
  # The lock must not travel into anything that outlives this script.
  # shellcheck disable=SC2086
  systemctl stop $SDR_SHARED_SERVICES 9>&- || true
  # shellcheck disable=SC2064
  trap "log 'starting $SDR_SHARED_SERVICES'; systemctl start $SDR_SHARED_SERVICES 9>&- || true" EXIT
  sleep 2
fi

log "restarting the dongle ($SOURCE), port ${PORT:-unknown}"

if [ -n "$DONGLE_RESET_CMD" ]; then
  steps="custom"
else
  steps="usbreset authorized uhubctl controller"
fi

ok=false
method=none
tried=""
for step in $steps; do
  # Both reset the stick the same way, so the second is only a stand-in.
  [ "$step" = authorized ] && [[ "$tried" == *usbreset* ]] && continue
  "try_$step" || continue
  method=$step
  tried="${tried:+$tried, }$step"
  if alive; then
    ok=true
    break
  fi
  log "$step did not bring the radio back"
done

now=$(date +%s)
if [ "$ok" = true ]; then
  echo "$now 0" > "$ATTEMPTS"
  log "dongle works again after $method"
else
  echo "$now $((failed + 1))" > "$ATTEMPTS"
  log "dongle still not working, tried: ${tried:-nothing, no step was possible}"
fi

# Every value here comes from this script, so nothing needs escaping.
printf '{"at":"%s","source":"%s","method":"%s","ok":%s,"detail":"%s"}\n' \
  "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$SOURCE" "$method" "$ok" "$tried" > "$DIR/last-reset.json"

[ "$ok" = true ]
