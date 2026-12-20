#!/usr/bin/env bash
# SPDX-License-Identifier: LicenseRef-MITNC-1.0
#
# manage-cron.sh - initialize config and manage the periodic Antigravity
# update checker (systemd user timer or classic user crontab).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE_NAME="antigravity-update-check"
DEFAULT_AT="08:15"

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/packaged-gravity"
CONFIG_FILE="${PG_CONFIG:-$CONFIG_DIR/config.env}"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/packaged-gravity"

USER_SYSTEMD_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
SERVICE_FILE="$USER_SYSTEMD_DIR/$SERVICE_NAME.service"
TIMER_FILE="$USER_SYSTEMD_DIR/$SERVICE_NAME.timer"
CRON_MARKER="# packaged-gravity-auto-update"

usage() {
  cat <<EOF
Usage: ./manage-cron.sh <action> [options]

Actions:
  --init                  Create ~/.config/packaged-gravity/config.env from template
  --install               Install and enable the scheduled update check
  --status                Show config, installed versions, scheduler, and last run
  --run-now               Trigger an update check immediately
  --logs                  Show the most recent check-update run log
  --remove                Disable and remove scheduled systemd timer and/or cron job
  -h, --help              Show this help

Schedule options (used with --install):
  --at <HH:MM>            Run daily at local time HH:MM (default: $DEFAULT_AT)
  --interval <duration>   Run every <duration> via systemd (e.g. 12h, 24h, 48h)
  --calendar <expr>       Custom systemd OnCalendar expression
  --accurate              Set AccuracySec=1s on systemd timer (default: 1min)
  --cron                  Use user crontab instead of systemd user timer
  --cron-expr <5-fields>  Custom cron schedule (used with --cron, e.g. "15 8 * * *")
  --force                 Overwrite existing config.env when used with --init

Examples:
  ./manage-cron.sh --init
  ./manage-cron.sh --install                        # systemd timer daily at 08:15
  ./manage-cron.sh --install --at 06:30 --accurate  # systemd timer daily at 06:30:00
  ./manage-cron.sh --install --interval 12h         # systemd timer every 12 hours
  ./manage-cron.sh --install --cron --at 04:00      # classic crontab daily at 04:00
  ./manage-cron.sh --status
  ./manage-cron.sh --logs
EOF
}

ACTION=""
AT_TIME="$DEFAULT_AT"
INTERVAL=""
CALENDAR_EXPR=""
CRON_EXPR=""
USE_CRON=0
ACCURATE=0
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --init)      ACTION="init"; shift;;
    --install)   ACTION="install"; shift;;
    --status)    ACTION="status"; shift;;
    --run-now)   ACTION="run-now"; shift;;
    --logs)      ACTION="logs"; shift;;
    --remove)    ACTION="remove"; shift;;
    --at)        AT_TIME="${2:-}"; shift 2;;
    --interval)  INTERVAL="${2:-}"; shift 2;;
    --calendar)  CALENDAR_EXPR="${2:-}"; shift 2;;
    --cron-expr) CRON_EXPR="${2:-}"; shift 2;;
    --cron)      USE_CRON=1; shift;;
    --accurate)  ACCURATE=1; shift;;
    --force)     FORCE=1; shift;;
    -h|--help)   usage; exit 0;;
    *)           echo "Error: unknown option '$1' (try --help)" >&2; exit 1;;
  esac
done

[[ -n "$ACTION" ]] || { usage; exit 1; }

validate_at_time() {
  local t="$1"
  if [[ ! "$t" =~ ^([01][0-9]|2[0-3]):([0-5][0-9])$ ]]; then
    echo "Error: invalid --at time '$t' (expected 24-hour HH:MM, e.g. 08:15)" >&2
    exit 1
  fi
}

init_config() {
  local template="$SCRIPT_DIR/config.env.example"
  if [[ ! -f "$template" ]]; then
    echo "Error: template not found at $template" >&2
    exit 1
  fi
  mkdir -p "$CONFIG_DIR"
  if [[ -f "$CONFIG_FILE" && "$FORCE" -eq 0 ]]; then
    echo "Config already exists: $CONFIG_FILE"
    echo "Edit it directly, or pass --init --force to reset it from the template."
    return 0
  fi
  cp "$template" "$CONFIG_FILE"
  chmod 0600 "$CONFIG_FILE"
  echo "Created config: $CONFIG_FILE"
  echo "Edit it to choose product, auto-install, or email notifications, then run:"
  echo "  ./manage-cron.sh --install"
}

check_linger_hint() {
  if command -v loginctl >/dev/null 2>&1; then
    local linger
    linger="$(loginctl show-user "$USER" -p Linger --value 2>/dev/null || true)"
    if [[ "$linger" == "no" ]]; then
      echo ""
      echo "Note: systemd user lingering is currently disabled (Linger=no)."
      echo "On a headless server where you aren't always logged in, enable it so"
      echo "the timer runs right on schedule even when logged out:"
      echo "  sudo loginctl enable-linger $USER"
    fi
  fi
}

install_systemd() {
  if ! command -v systemctl >/dev/null 2>&1; then
    echo "Error: systemctl not found. Use --cron instead." >&2
    exit 1
  fi

  local timer_body="" schedule_desc=""
  if [[ -n "$INTERVAL" ]]; then
    timer_body="OnBootSec=10min
OnUnitActiveSec=${INTERVAL}
Persistent=true"
    schedule_desc="every ${INTERVAL} (OnUnitActiveSec)"
  elif [[ -n "$CALENDAR_EXPR" ]]; then
    timer_body="OnCalendar=${CALENDAR_EXPR}
Persistent=true"
    schedule_desc="OnCalendar=${CALENDAR_EXPR}"
  else
    validate_at_time "$AT_TIME"
    timer_body="OnCalendar=*-*-* ${AT_TIME}:00
Persistent=true"
    schedule_desc="daily at ${AT_TIME}"
  fi

  if [[ "$ACCURATE" -eq 1 ]]; then
    timer_body="${timer_body}
AccuracySec=1s"
  fi

  mkdir -p "$USER_SYSTEMD_DIR"

  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Check and build latest Google Antigravity packages
After=network-online.target

[Service]
Type=oneshot
WorkingDirectory=$SCRIPT_DIR
ExecStart=$SCRIPT_DIR/check-update.sh
StandardOutput=journal
StandardError=journal
EOF

  cat > "$TIMER_FILE" <<EOF
[Unit]
Description=Run Antigravity update check (${schedule_desc})

[Timer]
${timer_body}

[Install]
WantedBy=timers.target
EOF

  systemctl --user daemon-reload
  systemctl --user enable --now "$SERVICE_NAME.timer"

  echo "Installed systemd user timer ($schedule_desc)."
  systemctl --user list-timers --all "$SERVICE_NAME.timer" --no-pager
  check_linger_hint
}

install_cron() {
  if ! command -v crontab >/dev/null 2>&1; then
    echo "Error: crontab command not found." >&2
    exit 1
  fi

  local expr=""
  if [[ -n "$CRON_EXPR" ]]; then
    expr="$CRON_EXPR"
  else
    validate_at_time "$AT_TIME"
    local hh="${AT_TIME%%:*}" mm="${AT_TIME##*:}"
    # Strip leading zeros cleanly for cron fields.
    expr="$((10#$mm)) $((10#$hh)) * * *"
  fi

  mkdir -p "$CACHE_DIR"
  local cron_line="${expr} ${SCRIPT_DIR}/check-update.sh >> ${CACHE_DIR}/cron.log 2>&1 ${CRON_MARKER}"
  local existing
  existing="$(crontab -l 2>/dev/null || true)"
  {
    printf '%s\n' "$existing" | grep -vF "$SCRIPT_DIR/check-update.sh" | grep -vF "$CRON_MARKER" || true
    printf '%s\n' "$cron_line"
  } | sed '/^$/N;/^\n$/D' | crontab -

  echo "Installed user crontab entry:"
  echo "  $cron_line"
}

remove_all() {
  local removed=0
  if command -v systemctl >/dev/null 2>&1 && [[ -f "$TIMER_FILE" || -f "$SERVICE_FILE" ]]; then
    systemctl --user disable --now "$SERVICE_NAME.timer" 2>/dev/null || true
    rm -f "$SERVICE_FILE" "$TIMER_FILE"
    systemctl --user daemon-reload 2>/dev/null || true
    echo "Removed systemd user timer and service ($SERVICE_NAME)."
    removed=1
  fi

  if command -v crontab >/dev/null 2>&1; then
    local existing filtered
    existing="$(crontab -l 2>/dev/null || true)"
    if printf '%s\n' "$existing" | grep -qF "$SCRIPT_DIR/check-update.sh"; then
      filtered="$(printf '%s\n' "$existing" | grep -vF "$SCRIPT_DIR/check-update.sh" | grep -vF "$CRON_MARKER" || true)"
      if [[ -n "$filtered" ]]; then
        printf '%s\n' "$filtered" | crontab -
      else
        crontab -r 2>/dev/null || true
      fi
      echo "Removed packaged-gravity entry from user crontab."
      removed=1
    fi
  fi

  if [[ "$removed" -eq 0 ]]; then
    echo "No scheduled packaged-gravity timer or cron job was installed."
  fi
}

show_installed_versions() {
  local pkg ver status_line
  for pkg in antigravity antigravity-ide; do
    ver=""
    if command -v dpkg-query >/dev/null 2>&1; then
      status_line="$(dpkg-query -W -f='${Status}\t${Version}\n' "$pkg" 2>/dev/null || true)"
      if [[ "$status_line" == "install ok installed"* ]]; then
        ver="${status_line#*$'\t'} (deb)"
      fi
    elif command -v rpm >/dev/null 2>&1; then
      ver="$(rpm -q --qf '%{VERSION}\n' "$pkg" 2>/dev/null || true)"
      if [[ "$ver" == *"is not installed"* ]]; then
        ver=""
      elif [[ -n "$ver" ]]; then
        ver="${ver} (rpm)"
      fi
    fi
    printf '  %-16s %s\n' "$pkg:" "${ver:-not installed}"
  done
}

latest_log_file() {
  find "$CACHE_DIR" -maxdepth 1 -type f -name 'antigravity-check-*.log' -printf '%T@\t%p\n' 2>/dev/null \
    | sort -rn | head -1 | cut -f2-
}

show_status() {
  echo "=== Configuration ==="
  if [[ -f "$CONFIG_FILE" ]]; then
    echo "  File: $CONFIG_FILE"
    grep -vE '^\s*#|^\s*$' "$CONFIG_FILE" | sed 's/^/  /' || true
  else
    echo "  File: (none — using defaults; run './manage-cron.sh --init' to create one)"
  fi

  echo ""
  echo "=== Installed Packages ==="
  show_installed_versions

  echo ""
  echo "=== Scheduler ==="
  local found=0
  if command -v systemctl >/dev/null 2>&1 && [[ -f "$TIMER_FILE" ]]; then
    found=1
    systemctl --user list-timers --all "$SERVICE_NAME.timer" --no-pager 2>&1 || true
    if command -v loginctl >/dev/null 2>&1; then
      local linger
      linger="$(loginctl show-user "$USER" -p Linger --value 2>/dev/null || echo unknown)"
      echo "  User linger: $linger"
    fi
  fi

  if command -v crontab >/dev/null 2>&1; then
    local cron_match
    cron_match="$(crontab -l 2>/dev/null | grep -F "$SCRIPT_DIR/check-update.sh" || true)"
    if [[ -n "$cron_match" ]]; then
      found=1
      echo "  Crontab: $cron_match"
    fi
  fi

  if [[ "$found" -eq 0 ]]; then
    echo "  Not scheduled (run './manage-cron.sh --install' to enable)."
  fi

  echo ""
  echo "=== Latest Run Log ==="
  local latest
  latest="$(latest_log_file)"
  if [[ -n "$latest" ]]; then
    echo "  File: $latest"
    tail -n 3 "$latest" | sed 's/^/  /'
  else
    echo "  (no runs recorded yet)"
  fi
}

show_logs() {
  local latest
  latest="$(latest_log_file)"
  if [[ -z "$latest" ]]; then
    echo "No check-update logs found in $CACHE_DIR"
    return 0
  fi
  echo "=== $latest ==="
  cat "$latest"
}

run_now() {
  if command -v systemctl >/dev/null 2>&1 && [[ -f "$SERVICE_FILE" ]]; then
    echo "Triggering $SERVICE_NAME.service via systemd --user ..."
    local rc=0
    systemctl --user start "$SERVICE_NAME.service" || rc=$?
    echo ""
    show_logs
    exit "$rc"
  else
    echo "Running $SCRIPT_DIR/check-update.sh directly ..."
    exec "$SCRIPT_DIR/check-update.sh"
  fi
}

case "$ACTION" in
  init)    init_config ;;
  install)
    if [[ "$USE_CRON" -eq 1 ]]; then
      install_cron
    else
      install_systemd
    fi
    ;;
  remove)  remove_all ;;
  status)  show_status ;;
  logs)    show_logs ;;
  run-now) run_now ;;
esac
