#!/usr/bin/env bash
# =============================================================================
# Steam Frame charging notifier - installer / uninstaller
#
# Installs a small systemd *user* service that watches the battery and sends a
# push notification to a private ntfy topic as the device charges: every 10%
# (with an estimate of when the fast-charge phase ends) and when charging
# finishes.
#
# Each install normally generates its own random topic (StmFrmChrg_<random>) so
# multiple users never collide. Reinstalls reuse an existing saved topic.
# The URL to subscribe to is printed at install time and saved to
# subscribe-url.txt (in the install dir and next to this script).
#
# Everything lives in your home directory, so it works on SteamOS's read-only
# root filesystem and needs no sudo.
#
# Usage:
#   ./steamframe-charge-notify.sh install     Install and start the service
#   ./steamframe-charge-notify.sh uninstall   Stop and remove everything
#   ./steamframe-charge-notify.sh status      Show service state + battery info
#   ./steamframe-charge-notify.sh test        Send a test notification
#   ./steamframe-charge-notify.sh help
# =============================================================================
set -euo pipefail

APP="steamframe-charge-notify"
SERVICE="${APP}.service"

BIN_DIR="${HOME}/.local/share/${APP}"
BIN_FILE="${BIN_DIR}/monitor.sh"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/${APP}"
CONF_FILE="${CONF_DIR}/config"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
UNIT_FILE="${UNIT_DIR}/${SERVICE}"

NTFY_BASE="https://ntfy.sh"
TOPIC_FILE="${BIN_DIR}/subscribe-url.txt"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_COPY="${SCRIPT_DIR}/StmFrmChrg_subscribe_url.txt"

# ---------------------------------------------------------------- helpers ----
say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

preflight() {
  [ "$(id -u)" -ne 0 ] || die "Run this as your normal user (not root / sudo)."
  command -v systemctl >/dev/null || die "systemctl not found; this needs a systemd-based OS."
  if ! command -v curl >/dev/null && ! command -v wget >/dev/null; then
    die "Neither curl nor wget is installed."
  fi
  # Make the user bus reachable when running over SSH / from a console.
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "${XDG_RUNTIME_DIR}/bus" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
  fi
}

have_battery() {
  local d
  for d in /sys/class/power_supply/*; do
    [ -r "$d/type" ] && [ "$(cat "$d/type")" = "Battery" ] && [ -r "$d/capacity" ] && return 0
  done
  return 1
}

# ---------------------------------------------------- embedded monitor ------
write_monitor() {
  mkdir -p "$BIN_DIR"
  cat > "$BIN_FILE" <<'MONITOR_EOF'
#!/usr/bin/env bash
# Steam Frame charge monitor - sends an ntfy notification every 10% while
# charging, with an estimate of when the fast-charge phase ends.
#
# How the estimate works: the Frame charges at a roughly constant current
# (~1.3 A) up to a "knee" (~85%), then the current tapers off and the charger
# eventually stops. The fuel gauge's own time_to_full_now is not reliable, so we
# estimate: (charge needed to reach the knee) / (current charge current).
# The knee is learned from your own charges (where the current first drops
# below 90% of its plateau) and remembered between runs.
set -u

export TZ=:/etc/localtime

CONF="${XDG_CONFIG_HOME:-$HOME/.config}/steamframe-charge-notify/config"
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"

NTFY_URL="${NTFY_URL:-}"
if [ -z "$NTFY_URL" ]; then
  echo "NTFY_URL is not set in $CONF; reinstall to generate one." >&2
  exit 1
fi
POLL_INTERVAL="${POLL_INTERVAL:-30}"   # seconds between checks
RESET_BELOW="${RESET_BELOW:-85}"       # re-arm once charge drops under this %
KNEE_PCT="${KNEE_PCT:-85}"             # default end-of-fast-charge level (%)
KNEE_MIN_PCT="${KNEE_MIN_PCT:-70}"     # never decide fast charge ended below this %
FAST_DROP_PCT="${FAST_DROP_PCT:-90}"   # fast phase over when current < this % of peak
DONE_MIN_PCT="${DONE_MIN_PCT:-90}"     # "Not charging" at/above this % means finished
POWER_SUPPLY_DIR="${POWER_SUPPLY_DIR:-/sys/class/power_supply}"   # (override for testing)

KNEE_FILE="$(dirname "$(readlink -f "$0")")/learned_knee_pct"

log() { printf '%s\n' "$*"; }

# Print an integer read from a sysfs file, or fail if it isn't one.
read_int() {
  local v
  v="$(cat "$1" 2>/dev/null)" || return 1
  [[ "$v" =~ ^-?[0-9]+$ ]] || return 1
  printf '%s' "$v"
}

# Find the main system battery (skip peripherals such as controllers).
find_battery() {
  local d
  for d in "$POWER_SUPPLY_DIR"/*; do
    [ -r "$d/type" ] || continue
    [ "$(cat "$d/type")" = "Battery" ] || continue
    [ -r "$d/capacity" ] || continue
    if [ -r "$d/scope" ] && [ "$(cat "$d/scope")" = "Device" ]; then
      continue
    fi
    printf '%s' "$d"
    return 0
  done
  return 1
}

load_knee() {
  local v
  v="$(read_int "$KNEE_FILE" 2>/dev/null || true)"
  if [ -n "$v" ] && [ "$v" -ge 50 ] && [ "$v" -le 99 ]; then
    printf '%s' "$v"
  else
    printf '%s' "$KNEE_PCT"
  fi
}

# Remember where fast charging really ended (smoothed across charges).
learn_knee() {
  local obs="$1" new
  if [ -f "$KNEE_FILE" ]; then
    new=$(( (knee_pct + obs + 1) / 2 ))
  else
    new="$obs"
  fi
  { [ "$new" -ge 50 ] && [ "$new" -le 99 ]; } || return 0
  knee_pct="$new"
  printf '%s\n' "$new" > "$KNEE_FILE" 2>/dev/null || true
  log "Fast charge ended at ${obs}%; knee is now ${new}%."
}

# "09:15 (in 25 min)" - adds the weekday if it isn't today.
fmt_eta() {
  local secs="$1" t fmt mins rel
  t=$(( $(date +%s) + secs ))
  if [ "$(date -d "@$t" +%F)" = "$(date +%F)" ]; then fmt='+%H:%M'; else fmt='+%a %H:%M'; fi
  mins=$(( (secs + 30) / 60 ))
  if [ "$mins" -lt 1 ]; then
    rel="in under a minute"
  elif [ "$mins" -lt 60 ]; then
    rel="in ${mins} min"
  else
    rel="in $(( mins / 60 ))h $(printf '%02d' $(( mins % 60 )))m"
  fi
  printf '%s (%s)' "$(date -d "@$t" "$fmt")" "$rel"
}

# One sentence about the fast-charge phase (uses cn, cf, ema_cur, fast_done).
describe_fast_charge() {
  if [ "$fast_done" -eq 1 ]; then
    printf 'Fast charging has finished; the rest is a slow top-up.'
    return
  fi
  if [ "$ema_cur" -le 0 ] || [ "$cf" -le 0 ]; then
    printf 'Fast-charge end time unavailable.'
    return
  fi
  local need secs
  need=$(( cf * knee_pct / 100 - cn ))
  if [ "$need" -le 0 ]; then
    printf 'Fast charge is about to finish.'
    return
  fi
  secs=$(( need * 3600 / ema_cur ))   # uAh / uA = hours
  if [ "$secs" -gt 43200 ]; then
    printf 'Fast-charge end time unavailable.'
    return
  fi
  printf 'Fast charge ends around %s, at about %s%%.' "$(fmt_eta "$secs")" "$knee_pct"
}

post() {   # post <title> <body>
  if command -v curl >/dev/null; then
    curl -fsS --max-time 15 \
      -H "Title: $1" \
      -H "Tags: battery,white_check_mark" \
      -H "Priority: default" \
      -d "$2" "${NTFY_URL}" >/dev/null
  else
    wget -q -O /dev/null --timeout=15 \
      --header="Title: $1" \
      --header="Tags: battery,white_check_mark" \
      --post-data="$2" "${NTFY_URL}"
  fi
}

# send_notification <cap> <kind: milestone|final> <milestone> <detail>
send_notification() {
  local cap="$1" kind="$2" milestone="$3" detail="$4" host title body
  host="$(hostname 2>/dev/null || echo 'Steam Frame')"
  if [ "$kind" = "final" ]; then
    if [ "$cap" -ge 100 ]; then
      title="Steam Frame fully charged"
      body="${host} is fully charged (${cap}%). You can unplug it."
    else
      title="Steam Frame finished charging"
      body="${host} has finished charging at ${cap}% (the charger has stopped). You can unplug it."
    fi
  else
    title="Steam Frame charge: ${milestone}%"
    body="${host} has reached ${milestone}% (currently ${cap}%) while charging. ${detail}"
  fi
  post "$title" "$body"
}

# One-shot test mode (used by `... test`).
if [ "${1:-}" = "--test" ]; then
  host="$(hostname 2>/dev/null || echo 'Steam Frame')"
  post "Steam Frame fully charged" "Test notification from ${host}." || exit $?
  log "Test notification sent to ${NTFY_URL}"
  exit 0
fi

BAT=""
next_milestone=0
first_pass=1
peak_cur=0
ema_cur=0
fast_done=0
drop_count=0
knee_candidate=0
cn=0; cf=0; cur=0
knee_pct="$(load_knee)"

log "Starting charge monitor -> ${NTFY_URL} (poll ${POLL_INTERVAL}s, knee ${knee_pct}%)"

while true; do
  if [ -z "$BAT" ] || [ ! -r "$BAT/capacity" ]; then
    BAT="$(find_battery || true)"
    if [ -z "$BAT" ]; then
      log "No battery found yet; retrying..."
      sleep "$POLL_INTERVAL"
      continue
    fi
    log "Watching battery: $BAT"
  fi

  cap="$(cat "$BAT/capacity" 2>/dev/null || echo 0)"
  status="$(cat "$BAT/status" 2>/dev/null || echo Unknown)"
  [[ "$cap" =~ ^[0-9]+$ ]] || cap=0

  # "on charge" = plugged in (Charging / Full / Not charging); anything else
  # (Discharging) means it's unplugged.
  case "$status" in
    Charging|Full|"Not charging") plugged=1 ;;
    *) plugged=0 ;;
  esac

  # Finished = reported Full, 100%, or the charger stopped ("Not charging")
  # near the top. The Frame's charger can stop at ~95% without ever saying Full.
  if [ "$status" = "Full" ] || [ "$cap" -ge 100 ]; then
    full=1
  elif [ "$status" = "Not charging" ] && [ "$cap" -ge "$DONE_MIN_PCT" ]; then
    full=1
  else
    full=0
  fi

  if [ "$plugged" -eq 0 ]; then
    # A new plugged-in session starts a fresh set of milestones and estimates.
    next_milestone=0
    peak_cur=0; ema_cur=0; fast_done=0; drop_count=0; knee_candidate=0
  else
    cn="$(read_int "$BAT/charge_now" || true)";  cn="${cn:-0}"
    cf="$(read_int "$BAT/charge_full" || true)"; cf="${cf:-0}"
    cur="$(read_int "$BAT/current_now" || true)"; cur="${cur:-0}"

    # Track the charge-current plateau (uA) while charging.
    if [ "$cur" -gt 0 ]; then
      [ "$cur" -gt "$peak_cur" ] && peak_cur="$cur"
      if [ "$ema_cur" -eq 0 ]; then
        ema_cur="$cur"
      else
        ema_cur=$(( (ema_cur * 3 + cur) / 4 ))
      fi
    fi

    # Has the fast-charge (constant-current) phase ended?
    if [ "$fast_done" -eq 0 ]; then
      if [ "$full" -eq 1 ]; then
        fast_done=1
      elif [ "$cur" -gt 0 ] && [ "$peak_cur" -gt 0 ] && [ "$cap" -ge "$KNEE_MIN_PCT" ] \
           && [ $(( cur * 100 )) -lt $(( peak_cur * FAST_DROP_PCT )) ]; then
        # Current fell well below its plateau; require two polls in a row so a
        # brief dip doesn't count. Remember where it happened, but only learn
        # it once the taper is confirmed (see below).
        drop_count=$(( drop_count + 1 ))
        if [ "$drop_count" -ge 2 ]; then
          fast_done=1
          knee_candidate="$cap"
        fi
      else
        drop_count=0
        # Plugged in already past the knee (or the knee estimate is a bit low).
        [ "$cap" -ge "$knee_pct" ] && fast_done=1
      fi
    elif [ "$knee_candidate" -gt 0 ]; then
      if [ "$full" -eq 1 ] || { [ "$cur" -ge 0 ] && [ $(( cur * 100 )) -lt $(( peak_cur * 35 )) ]; }; then
        # Current is deep into the taper (<35% of plateau): the candidate really was the knee.
        learn_knee "$knee_candidate"
        knee_candidate=0
      elif [ $(( cur * 100 )) -ge $(( peak_cur * 95 )) ]; then
        # Current recovered to its plateau: it was only a dip (e.g. heavy load).
        fast_done=0; drop_count=0; knee_candidate=0
      fi
    fi

    if [ "$next_milestone" -eq 0 ]; then
      if [ "$first_pass" -eq 1 ] && [ "$full" -eq 1 ]; then
        # Already full when the service started (e.g. at boot): don't spam.
        next_milestone=110
        log "Already full at startup; armed for next charge cycle."
      elif [ "$cap" -ge 100 ]; then
        next_milestone=100
      elif [ "$cap" -lt 10 ]; then
        next_milestone=10
      else
        next_milestone=$(( ((cap + 9) / 10) * 10 ))
      fi
    fi

    if [ "$cap" -lt "$RESET_BELOW" ] && [ "$next_milestone" -gt 100 ]; then
      next_milestone=100
    fi

    if [ "$next_milestone" -le 100 ] && { [ "$cap" -ge "$next_milestone" ] || [ "$full" -eq 1 ]; }; then
      if [ "$full" -eq 1 ]; then
        kind="final"; milestone=100; next_after=110
      else
        kind="milestone"; milestone="$next_milestone"; next_after=$(( next_milestone + 10 ))
      fi
      detail="$(describe_fast_charge)"

      if send_notification "$cap" "$kind" "$milestone" "$detail"; then
        log "Notification sent: ${kind} ${milestone}% (${cap}% currently). ${detail}"
        next_milestone="$next_after"
      else
        log "Notification failed (network?); will retry."
      fi
    fi
  fi

  first_pass=0
  sleep "$POLL_INTERVAL"
done
MONITOR_EOF
  chmod 755 "$BIN_FILE"
}

# Read the existing ntfy URL from the config or the saved subscribe file.
existing_config_url() {
  [ -f "$CONF_FILE" ] || return 0
  ( . "$CONF_FILE" 2>/dev/null; printf '%s' "${NTFY_URL:-}" )
}

existing_url() {
  local url=""
  url="$(existing_config_url)"
  if [ -z "$url" ]; then
    if [ -f "$SCRIPT_COPY" ]; then
      url="$(awk '/^[[:space:]]*URL:[[:space:]]*/ { sub(/^[[:space:]]*URL:[[:space:]]*/, ""); print; exit }' "$SCRIPT_COPY")"
    fi
  fi
  if [ -z "$url" ] && [ -f "$TOPIC_FILE" ]; then
    url="$(awk '/^[[:space:]]*URL:[[:space:]]*/ { sub(/^[[:space:]]*URL:[[:space:]]*/, ""); print; exit }' "$TOPIC_FILE")"
  fi
  printf '%s' "$url"
}

# Random, collision-resistant topic: StmFrmChrg_ + 16 hex chars (64 bits).
generate_url() {
  local rnd
  rnd="$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  [ "${#rnd}" -eq 16 ] || die "Could not read random data from /dev/urandom."
  printf '%s/StmFrmChrg_%s' "$NTFY_BASE" "$rnd"
}

write_config() {
  mkdir -p "$CONF_DIR"
  NTFY_URL_FINAL="$(existing_url)"
  if [ -z "$NTFY_URL_FINAL" ]; then
    NTFY_URL_FINAL="$(generate_url)"
    NEW_TOPIC=1
  else
    NEW_TOPIC=0   # reinstall: keep the user's existing topic
  fi
  # Never clobber a user-edited config on reinstall.
  if [ ! -f "$CONF_FILE" ]; then
    cat > "$CONF_FILE" <<CONF_EOF
# Steam Frame charge notifier settings.
# After editing, run:  systemctl --user restart ${SERVICE}

# ntfy topic URL that receives the notification (randomly generated at install).
# Subscribe to this exact URL / topic in the ntfy app.
NTFY_URL="${NTFY_URL_FINAL}"

# Seconds between battery checks
POLL_INTERVAL=30

# Re-arm the notifier once the battery falls below this percentage
RESET_BELOW=85

# Optional tuning for the fast-charge estimate (defaults shown; usually the
# knee is learned automatically from your own charges):
#KNEE_PCT=85          # starting guess for where fast charging ends (%)
#FAST_DROP_PCT=90     # fast phase is over when current < this % of its plateau
CONF_EOF
  else
    local configured_url
    configured_url="$(existing_config_url)"
    if [ -z "$configured_url" ]; then
      printf '\n# Restored saved subscribe URL from previous install\nNTFY_URL="%s"\n' \
        "$NTFY_URL_FINAL" >> "$CONF_FILE"
    fi
  fi
}

# Save the subscribe URL next to the script so the user can always find it.
write_subscribe_files() {
  local topic="${NTFY_URL_FINAL##*/}"
  local text
  text="Steam Frame charge notifier
---------------------------
Subscribe to this topic in the ntfy app (https://ntfy.sh) to get the
charge progress and fully charged notifications:

  URL:   ${NTFY_URL_FINAL}
  Topic: ${topic}

Anyone who knows this URL can read it, so don't share it publicly.
Change it in: ${CONF_FILE}
"
  printf '%s\n' "$text" > "$TOPIC_FILE"
  printf '%s\n' "$text" > "$SCRIPT_COPY" 2>/dev/null \
    || warn "Could not write ${SCRIPT_COPY} (folder not writable); see ${TOPIC_FILE}"
}

write_unit() {
  mkdir -p "$UNIT_DIR"
  cat > "$UNIT_FILE" <<UNIT_EOF
[Unit]
Description=Steam Frame charging notifier (ntfy)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_FILE}
Restart=always
RestartSec=10

[Install]
WantedBy=default.target
UNIT_EOF
}

# --------------------------------------------------------------- commands ----
do_install() {
  preflight
  have_battery || warn "No battery detected in /sys/class/power_supply right now. Installing anyway; the service will keep looking."

  say "Writing files"
  write_monitor
  write_config
  write_subscribe_files
  write_unit

  say "Enabling and starting service"
  systemctl --user daemon-reload
  systemctl --user enable "$SERVICE"
  # restart (not just start) so a reinstall picks up the new monitor script
  systemctl --user restart "$SERVICE"

  # Keep the service running even when no login session is open (best effort).
  if command -v loginctl >/dev/null; then
    loginctl enable-linger "$USER" 2>/dev/null \
      || warn "Could not enable linger (service will run while you're logged in)."
  fi

  say "Installed."
  echo
  printf '  \033[1mSubscribe to this in the ntfy app:\033[0m\n'
  printf '    URL:   %s\n' "$NTFY_URL_FINAL"
  printf '    Topic: %s\n' "${NTFY_URL_FINAL##*/}"
  echo
  say "Saved to: ${TOPIC_FILE}"
  [ -f "$SCRIPT_COPY" ] && say "      and: ${SCRIPT_COPY}"
  say "Try it:    $0 test   (after subscribing)"
  say "Settings:  ${CONF_FILE}"
}

do_uninstall() {
  preflight
  say "Stopping and disabling service"
  systemctl --user disable --now "$SERVICE" 2>/dev/null || true

  say "Removing files"
  rm -f  "$UNIT_FILE"
  rm -rf "$BIN_DIR" "$CONF_DIR"
  rm -f  "$SCRIPT_COPY"
  systemctl --user daemon-reload 2>/dev/null || true
  systemctl --user reset-failed "$SERVICE" 2>/dev/null || true

  say "Uninstalled. (User linger was left as-is; disable with: loginctl disable-linger $USER)"
}

do_status() {
  preflight
  systemctl --user --no-pager status "$SERVICE" || true
  echo
  local url; url="$(existing_url)"
  [ -n "$url" ] && printf 'Subscribe URL: %s\n\n' "$url"
  [ -f "${BIN_DIR}/learned_knee_pct" ] \
    && printf 'Learned end of fast charge: %s%%\n\n' "$(cat "${BIN_DIR}/learned_knee_pct")"
  local d
  for d in /sys/class/power_supply/*; do
    [ -r "$d/type" ] && [ "$(cat "$d/type")" = "Battery" ] || continue
    printf '%s: %s%% (%s)\n' "$(basename "$d")" \
      "$(cat "$d/capacity" 2>/dev/null || echo '?')" \
      "$(cat "$d/status" 2>/dev/null || echo '?')"
  done
}

do_test() {
  preflight
  [ -x "$BIN_FILE" ] || die "Not installed. Run: $0 install"
  "$BIN_FILE" --test
}

usage() { sed -n '3,/^# ====/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

case "${1:-help}" in
  install)            do_install ;;
  uninstall|remove)   do_uninstall ;;
  status)             do_status ;;
  test)               do_test ;;
  help|-h|--help)     usage ;;
  *) usage; exit 1 ;;
esac
