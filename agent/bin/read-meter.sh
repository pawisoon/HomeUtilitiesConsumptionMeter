#!/usr/bin/env bash
# Read one wireless M-Bus meter and send the result to the panel.
#
#   read-meter.sh <utility>      e.g. read-meter.sh water
#
# Settings come from /etc/home-utilities/config.env plus the per-meter file
# /etc/home-utilities/meters.d/<utility>.conf. The daily Telegram summary is
# report-daily.sh's job; this script only messages when reads start failing
# and again when they recover.

set -uo pipefail

UTILITY="${1:-}"
if [ -z "$UTILITY" ]; then
  echo "usage: $(basename "$0") <utility>" >&2
  exit 2
fi

# Overridable so the script can be exercised against a scratch directory.
ETC="${HOME_UTILITIES_ETC:-/etc/home-utilities}"
VAR="${HOME_UTILITIES_VAR:-/var/lib/home-utilities}/$UTILITY"
LOG="${HOME_UTILITIES_LOG:-/var/log/home-utilities.log}"
LOCK="${HOME_UTILITIES_LOCK:-/run/lock/home-utilities-dongle.lock}"
BIN=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# shellcheck source=/dev/null
source "$ETC/config.env"
# shellcheck source=/dev/null
source "$ETC/meters.d/$UTILITY.conf"

: "${METER_ID:?METER_ID missing in $ETC/meters.d/$UTILITY.conf}"
: "${DRIVER:?DRIVER missing in $ETC/meters.d/$UTILITY.conf}"
METER_KEY="${METER_KEY:-NOKEY}"
METER_LABEL="${METER_LABEL:-$UTILITY}"
LINK_MODES="${LINK_MODES:-t1,c1,s1}"
READ_TIMEOUT="${READ_TIMEOUT:-120}"
UNIT="${UNIT:-m³}"
SDR_SHARED_SERVICES="${SDR_SHARED_SERVICES:-}"
ALERT_AFTER_MISSES="${ALERT_AFTER_MISSES:-3}"
RESET_AFTER_FAILURES="${RESET_AFTER_FAILURES:-2}"
TZ_NAME="${TIME_ZONE:-Europe/Warsaw}"

STATE="$VAR/alert.state"     # "ok", or "<reason> <epoch of first failure>"
MISSES="$VAR/misses"         # consecutive reads with no frame from the meter
FAILURES="$VAR/failures"     # consecutive runs without a reading, whatever the cause
ATTEMPTS="${VAR%/*}/dongle/attempts"   # kept by reset-dongle.sh

mkdir -p "$VAR"
log() { echo "$(date -Iseconds) [$UTILITY] $*" >> "$LOG"; }
stamp() { TZ="$TZ_NAME" date '+%d.%m.%Y %H:%M'; }
short() { TZ="$TZ_NAME" date -d "@$1" '+%d.%m %H:%M' 2>/dev/null || TZ="$TZ_NAME" date -r "$1" '+%d.%m %H:%M'; }

telegram() {
  [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ] || return 0
  curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    -d chat_id="${TELEGRAM_CHAT_ID}" --data-urlencode text="$1" >/dev/null
}

# Message once per failure streak. A change of reason (signal lost, then the
# dongle vanishing) is news and gets its own message, but keeps the original
# start time so the recovery note reports the whole outage.
alert() {
  local reason="$1" text="$2" current since
  current=$(cat "$STATE" 2>/dev/null || echo ok)
  [ "${current%% *}" = "$reason" ] && return 0
  since=$(date +%s)
  [ "$current" != "ok" ] && since="${current##* }"
  echo "$reason $since" > "$STATE"
  telegram "⚠️ ${METER_LABEL}
${text}
$(stamp)"
  log "alert sent: $reason"
}

recovered() {
  local total="$1" current
  current=$(cat "$STATE" 2>/dev/null || echo ok)
  echo 0 > "$MISSES"
  echo 0 > "$FAILURES"
  # The radio works, so the next restart need not wait longer than usual.
  [ -f "$ATTEMPTS" ] && echo "$(cut -d' ' -f1 "$ATTEMPTS") 0" > "$ATTEMPTS"
  [ "$current" = "ok" ] && return 0
  echo ok > "$STATE"
  telegram "✅ ${METER_LABEL}
Odczyty wznowione. Stan licznika: ${total/./,} ${UNIT}.
Przerwa od $(short "${current##* }") do $(short "$(date +%s)").
$(stamp)"
  log "recovery sent"
}

# Every exit without a reading goes through here.
failed() {
  echo "$FAILED_RUNS" > "$FAILURES"
  exit 1
}
FAILED_RUNS=$(( $(cat "$FAILURES" 2>/dev/null || echo 0) + 1 ))   # if this one fails too

# One radio: other meters and dongle restarts wait their turn. A lock that is
# still taken after ten minutes belongs to something stuck, and reading anyway
# beats going silent because of it.
exec 9>"$LOCK"
flock -w 600 9 || log "the radio lock is stuck, reading anyway"

# Capture first: "lsusb | grep -q" under pipefail fails at random, because grep
# exits on the first match and lsusb dies writing the rest of its output.
dongle_present() {
  local devices
  devices=$(lsusb 2>/dev/null)
  grep -qiE "0bda:283[28]" <<<"$devices"
}

SERVICES_HELD=""
RESET_TRIED=""

# True when the dongle was restarted and works, so listening again makes sense.
restart_dongle() {
  [ "$RESET_AFTER_FAILURES" -gt 0 ] && [ -z "$RESET_TRIED" ] || return 1
  RESET_TRIED=1
  log "restarting the dongle: $1"
  DONGLE_LOCK_HELD=1 DONGLE_SERVICES_HELD="$SERVICES_HELD" "$BIN/reset-dongle.sh" auto
}

# An RTL2832U stick that hangs drops off the bus entirely. Checking first gives
# a precise alert, and avoids stopping the shared services for a radio that is
# not there to take over from them. There is no doubt about the cause here, so
# the restart does not wait for a second failure.
if ! dongle_present; then
  log "dongle not detected on USB"
  if ! restart_dongle "not on USB"; then
    alert usb "Odbiornik radiowy (dongle RTL-SDR) nie jest widoczny na USB, więc odczyty są wstrzymane.
Wyjmij dongle z portu, odczekaj 5 sekund i włóż go z powrotem."
    failed
  fi
fi

OUT=$(mktemp -t wmbus.XXXXXX)
ERR=$(mktemp -t wmbus-err.XXXXXX)
LISTENER=""

stop_listener() {
  # Kill the whole listener process group: wmbusmeters plus the rtl_sdr and
  # rtl_wmbus processes it spawned through a shell.
  if [ -n "$LISTENER" ]; then
    disown "$LISTENER" 2>/dev/null   # or bash reports the kill in the journal
    kill -TERM -- "-$LISTENER" 2>/dev/null
    sleep 1
    kill -KILL -- "-$LISTENER" 2>/dev/null
    LISTENER=""
  fi
  pkill -f rtl_sdr 2>/dev/null
  pkill -f rtl_wmbus 2>/dev/null
  pkill -x wmbusmeters 2>/dev/null
}

cleanup() {
  stop_listener
  rm -f "$OUT" "$ERR"

  if [ -n "$SDR_SHARED_SERVICES" ]; then
    log "starting $SDR_SHARED_SERVICES"
    # shellcheck disable=SC2086
    systemctl start $SDR_SHARED_SERVICES 9>&- || true
  fi
}
trap cleanup EXIT

# One radio, possibly several users. Anything else holding the dongle has to let
# go first, and gets restarted on the way out.
if [ -n "$SDR_SHARED_SERVICES" ]; then
  log "stopping $SDR_SHARED_SERVICES"
  # shellcheck disable=SC2086
  systemctl stop $SDR_SHARED_SERVICES || true
  sleep 2
fi
SERVICES_HELD=1

# Sets JSON when the meter was heard. Otherwise QUIT holds the exit status of a
# listener that stopped by itself, or stays empty if it ran and heard nothing.
JSON=""
WAITED=0
QUIT=""
listen() {
  local crashed=""
  JSON=""
  WAITED=0
  QUIT=""

  log "listening for $METER_ID, up to ${READ_TIMEOUT}s"
  # Without the lock (9>&-), or a listener that outlives us would keep it.
  setsid wmbusmeters --format=json --listento="$LINK_MODES" rtlwmbus \
    "$UTILITY" "$DRIVER" "$METER_ID" "$METER_KEY" >"$OUT" 2>"$ERR" 9>&- &
  LISTENER=$!

  # Poll rather than wait: the listener would otherwise keep the radio, and the
  # feed it displaced, busy for the full timeout after the frame arrived.
  while [ "$WAITED" -lt "$READ_TIMEOUT" ]; do
    # Look at the process before the output, so a frame written just before it
    # quit still counts.
    kill -0 "$LISTENER" 2>/dev/null || crashed=1
    JSON=$(grep -m1 "\"id\":\"$METER_ID\"" "$OUT" 2>/dev/null)
    [ -n "$JSON" ] && return 0
    [ -n "$crashed" ] && break
    sleep 1
    WAITED=$((WAITED + 1))
  done

  # The listener runs until it is killed. If it quit by itself the software is
  # broken, typically by a system upgrade that removed a library it was built
  # against, and advice about antennas would send someone the wrong way.
  # Status 143 is different: something stopped it, so that counts as an
  # ordinary missed read.
  if [ -n "$crashed" ]; then
    wait "$LISTENER"
    QUIT=$?
    if [ "$QUIT" -eq 143 ]; then
      log "wmbusmeters was stopped by another process"
      QUIT=""
    fi
  fi
  return 1
}

# 126 and 127 mean the program could not start at all, which no USB restart
# cures. Any other failure may be a dongle that is listed on USB but hung.
if ! listen && [ "$FAILED_RUNS" -ge "$RESET_AFTER_FAILURES" ] &&
  [ "$QUIT" != 126 ] && [ "$QUIT" != 127 ]; then
  stop_listener
  restart_dongle "$FAILED_RUNS failed reads in a row" && listen
fi

if [ -z "$JSON" ] && [ -n "$QUIT" ]; then
  reason=$(grep -v '^[[:space:]]*$' "$ERR" | tail -n 1 | cut -c1-300)
  log "wmbusmeters quit with status $QUIT: ${reason:-no error message}"
  alert reader "Program odczytujący liczniki (wmbusmeters) przestał działać, więc odczyty są wstrzymane. To błąd oprogramowania, a nie anteny ani dongle'a.
Błąd: ${reason:-brak komunikatu, kod $QUIT}"
  failed
fi

# A single silent hour happens. Several in a row mean the antenna, the dongle
# or the meter has a problem worth telling someone about.
if [ -z "$JSON" ]; then
  n=$(( $(cat "$MISSES" 2>/dev/null || echo 0) + 1 ))
  echo "$n" > "$MISSES"
  log "no telegram received (miss $n)"
  # Whatever the radio tools complained about, for example a wrong key.
  tail -n 5 "$ERR" | while IFS= read -r line; do log "  wmbusmeters: $line"; done
  if [ "$n" -ge "$ALERT_AFTER_MISSES" ]; then
    alert signal "Brak sygnału z licznika od ${n} odczytów z rzędu. Dongle jest podłączony, ale nic nie odbiera.
Sprawdź, czy antena jest wpięta, i czy dongle nie jest gorący."
  fi
  failed
fi

log "reading after ${WAITED}s: $JSON"
echo "$JSON" > "$VAR/last.json"
echo "$JSON" >> "$VAR/history.jsonl"

TOTAL=$(python3 - "$VAR/last.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(next((d[k] for k in ("total_m3", "total_kwh", "total_energy_consumption_kwh", "total") if k in d), ""))
PY
)
recovered "$TOTAL"

if [ -n "${PANEL_URL:-}" ] && [ -n "${PANEL_TOKEN:-}" ]; then
  BODY=$(UTILITY="$UTILITY" python3 - "$VAR/last.json" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1]))
# wmbusmeters names the counter after its unit; the panel wants "total".
total = next((d[k] for k in ("total_m3", "total_kwh", "total_energy_consumption_kwh", "total") if k in d), None)
out = {"utility": os.environ["UTILITY"], "timestamp": d["timestamp"], "total": total}
for src, dst in (("target_m3", "target"), ("target_date", "target_date"),
                 ("battery_y", "battery_y"), ("rssi_dbm", "rssi_dbm")):
    if src in d:
        out[dst] = d[src]
print(json.dumps(out))
PY
)
  if curl -fsS --max-time 20 -X POST "$PANEL_URL/api/ingest" \
      -H "Authorization: Bearer $PANEL_TOKEN" \
      -H 'Content-Type: application/json' \
      --data "$BODY" >/dev/null; then
    log "sent to panel"
  else
    log "panel rejected the reading or was unreachable"
  fi
fi
