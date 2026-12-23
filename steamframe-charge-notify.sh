#!/usr/bin/env bash
# =============================================================================
# Steam Frame charging notifier - installer / uninstaller
#
# Installs a small systemd *user* service that watches the battery and sends a
# push notification to a private ntfy topic as the device charges.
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
# Steam Frame charge monitor - sends an ntfy notification every 10% while charging.
set -u

CONF="${XDG_CONFIG_HOME:-$HOME/.config}/steamframe-charge-notify/config"
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"

NTFY_URL="${NTFY_URL:-}"
if [ -z "$NTFY_URL" ]; then
  echo "NTFY_URL is not set in $CONF; reinstall to generate one." >&2
  exit 1
fi
POLL_INTERVAL="${POLL_INTERVAL:-30}"   # seconds between checks
RESET_BELOW="${RESET_BELOW:-95}"       # re-arm once charge drops under this %

log() { printf '%s\n' "$*"; }

# Find the main system battery (skip peripherals such as controllers).
find_battery() {
  local d
  for d in /sys/class/power_supply/*; do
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

send_notification() {
  local cap="$1" milestone="$2" eta="$3" host title body
  host="$(hostname 2>/dev/null || echo 'Steam Frame')"
  if [ "$milestone" -ge 100 ]; then
    title="Steam Frame fully charged"
    body="${host} has reached 100% (currently ${cap}%) and is still on charge. You can unplug it. Estimated completion: ${eta}."
  else
    title="Steam Frame charge: ${milestone}%"
    body="${host} has reached ${milestone}% (currently ${cap}%) while charging. Estimated completion: ${eta}."
  fi
  if command -v curl >/dev/null; then
    curl -fsS --max-time 15 \
      -H "Title: ${title}" \
      -H "Tags: battery,white_check_mark" \
      -H "Priority: default" \
      -d "${body}" "${NTFY_URL}" >/dev/null
  else
    wget -q -O /dev/null --timeout=15 \
      --header="Title: ${title}" \
      --header="Tags: battery,white_check_mark" \
      --post-data="${body}" "${NTFY_URL}"
  fi
}

# One-shot test mode (used by `... test`).
if [ "${1:-}" = "--test" ]; then
  host="$(hostname 2>/dev/null || echo 'Steam Frame')"
  title="Steam Frame fully charged"
  body="Test notification from ${host}."
  if command -v curl >/dev/null; then
    curl -fsS --max-time 15 \
      -H "Title: ${title}" \
      -H "Tags: battery,white_check_mark" \
      -H "Priority: default" \
      -d "${body}" "${NTFY_URL}" >/dev/null || exit $?
  else
    wget -q -O /dev/null --timeout=15 \
      --header="Title: ${title}" \
      --header="Tags: battery,white_check_mark" \
      --post-data="${body}" "${NTFY_URL}" || exit $?
  fi
  log "Test notification sent to ${NTFY_URL}"
  exit $?
fi

BAT=""
next_milestone=0
charge_start_cap=""
charge_start_time=""
first_pass=1

log "Starting charge monitor -> ${NTFY_URL} (poll ${POLL_INTERVAL}s)"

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

  if [ "$status" = "Full" ] || [ "$cap" -ge 100 ]; then full=1; else full=0; fi
  now="$(date +%s)"

  if [ "$plugged" -eq 0 ]; then
    # A new plugged-in session starts a fresh set of charge milestones.
    next_milestone=0
    charge_start_cap=""
    charge_start_time=""
  else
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
      charge_start_cap="$cap"
      charge_start_time="$now"
    fi

    if [ "$cap" -lt "$RESET_BELOW" ] && [ "$next_milestone" -gt 100 ]; then
      next_milestone=100
    fi

    if [ "$next_milestone" -le 100 ] && [ "$cap" -ge "$next_milestone" ]; then
      eta="unavailable"
      remaining=""
      if [ "$full" -eq 1 ]; then
        eta="now"
      elif [ -r "$BAT/time_to_full_now" ]; then
        remaining="$(cat "$BAT/time_to_full_now" 2>/dev/null || true)"
        [[ "$remaining" =~ ^[0-9]+$ ]] && [ "$remaining" -gt 0 ] || remaining=""
      fi
      if [ -z "$remaining" ] && [ -n "$charge_start_cap" ] \
        && [ "$cap" -gt "$charge_start_cap" ] && [ "$now" -gt "$charge_start_time" ]; then
        remaining=$(( (100 - cap) * (now - charge_start_time) / (cap - charge_start_cap) ))
      fi
      if [ -n "$remaining" ] && [ "$remaining" -gt 0 ]; then
        eta="$(TZ=:/etc/localtime date -d "@$((now + remaining))" '+%H:%M')"
      fi

      if send_notification "$cap" "$next_milestone" "$eta"; then
        log "Notification sent for ${next_milestone}% milestone (${cap}% currently, ETA ${eta})."
        next_milestone=$((next_milestone + 10))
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
RESET_BELOW=95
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
  systemctl --user enable --now "$SERVICE"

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

usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-help}" in
  install)            do_install ;;
  uninstall|remove)   do_uninstall ;;
  status)             do_status ;;
  test)               do_test ;;
  help|-h|--help)     usage ;;
  *) usage; exit 1 ;;
esac
