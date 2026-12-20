#!/usr/bin/env bash
# SPDX-License-Identifier: LicenseRef-MITNC-1.0
#
# check-update.sh - check for upstream Google Antigravity releases, download
# and package new versions with build.sh (DEB, RPM, or AppImage), optionally
# auto-install via passwordless sudo, and send email notifications.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/lib"

# shellcheck source=lib/notify-mail.sh
source "$LIB_DIR/notify-mail.sh"

CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/packaged-gravity"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/packaged-gravity"
CONFIG_FILE="${PG_CONFIG:-$CONFIG_DIR/config.env}"
DOWNLOAD_PAGE="https://antigravity.google/download"

usage() {
  cat <<'EOF'
Usage: ./check-update.sh [options]

Check Google Antigravity release endpoints, build packages when a new version
is available, optionally install updates automatically, and notify via email.

Configuration is loaded from ~/.config/packaged-gravity/config.env (if present)
and can be overridden with any option below.

Options:
  --product <agent|ide|both>    Target product (default: agent)
  --format <auto|deb|rpm|appimage>
                                Package format to build (default: auto)
  --install                     Auto-install built package via passwordless sudo
  --no-install                  Build package only; do not auto-install
  --check-only                  Only check versions and exit; no download/build
  --force                       Re-download and rebuild even if up to date
  --email-to <address>          Recipient email address (enables notifications)
  --email-from <address>        Sender email address
  --notify <changes|always|never>
                                When to send emails (default: changes)
  --no-email                    Disable email notifications for this run
  --test-email                  Send a test notification email and exit
  --config <path>               Use an alternate config.env file
  -h, --help                    Show this help

Examples:
  ./check-update.sh --check-only
  ./check-update.sh --product both --install
  ./check-update.sh --format rpm --email-to you@example.com
EOF
}

# Pre-scan for --config or --help before sourcing the config file.
_args=("$@")
for ((i = 0; i < ${#_args[@]}; i++)); do
  case "${_args[$i]}" in
    -h|--help)
      usage
      exit 0
      ;;
    --config)
      if ((i + 1 >= ${#_args[@]})); then
        echo "Error: --config requires a file path" >&2
        exit 1
      fi
      CONFIG_FILE="${_args[$((i + 1))]}"
      ;;
  esac
done

# Load optional user configuration.
if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
fi

# Effective defaults (config.env -> env -> hardcoded defaults).
PRODUCT="${PG_PRODUCT:-agent}"
FORMAT="${PG_FORMAT:-auto}"
AUTO_INSTALL="${PG_AUTO_INSTALL:-0}"
NOTIFY_TO="${PG_NOTIFY_TO:-}"
NOTIFY_FROM="${PG_NOTIFY_FROM:-}"
NOTIFY_MODE="${PG_NOTIFY_MODE:-changes}"
KEEP_TARBALLS="${PG_KEEP_TARBALLS:-2}"
KEEP_LOGS="${PG_KEEP_LOGS:-20}"
FORCE_BUILD=0
CHECK_ONLY=0
TEST_EMAIL=0

# Parse CLI flags (override config).
while [[ $# -gt 0 ]]; do
  case "$1" in
    --product)    PRODUCT="${2:-}"; shift 2;;
    --format)     FORMAT="${2:-}"; shift 2;;
    --install)    AUTO_INSTALL=1; shift;;
    --no-install) AUTO_INSTALL=0; shift;;
    --check-only) CHECK_ONLY=1; shift;;
    --force)      FORCE_BUILD=1; shift;;
    --email-to)   NOTIFY_TO="${2:-}"; shift 2;;
    --email-from) NOTIFY_FROM="${2:-}"; shift 2;;
    --notify)     NOTIFY_MODE="${2:-}"; shift 2;;
    --no-email)   NOTIFY_MODE="never"; shift;;
    --test-email) TEST_EMAIL=1; shift;;
    --config)     shift 2;;
    -h|--help)    usage; exit 0;;
    *)            echo "Error: unknown option '$1' (try --help)" >&2; exit 1;;
  esac
done

case "$PRODUCT" in
  agent|ide|both) ;;
  *) echo "Error: invalid --product '$PRODUCT' (expected: agent, ide, or both)" >&2; exit 1;;
esac

case "$FORMAT" in
  auto|deb|rpm|appimage) ;;
  *) echo "Error: invalid --format '$FORMAT' (expected: auto, deb, rpm, or appimage)" >&2; exit 1;;
esac

case "$NOTIFY_MODE" in
  changes|always|never) ;;
  *) echo "Error: invalid --notify '$NOTIFY_MODE' (expected: changes, always, or never)" >&2; exit 1;;
esac

mkdir -p "$CACHE_DIR"
RUN_TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
RUN_LOG="$CACHE_DIR/antigravity-check-${RUN_TIMESTAMP}.log"
HOST_NAME="$(hostname 2>/dev/null || echo localhost)"

log() {
  local line
  line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$line" | tee -a "$RUN_LOG"
}

maybe_send_email() {
  local event="$1" subject="$2" body="$3"
  [[ -n "$NOTIFY_TO" ]] || return 0
  [[ "$NOTIFY_MODE" != "never" ]] || return 0
  if [[ "$event" == "uptodate" && "$NOTIFY_MODE" != "always" ]]; then
    return 0
  fi
  send_notification_email "$subject" "$body" "$RUN_LOG" "$NOTIFY_TO" "$NOTIFY_FROM" || true
}

resolve_format() {
  if [[ "$FORMAT" != "auto" ]]; then
    echo "$FORMAT"
    return 0
  fi
  if command -v dpkg-deb >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1; then
    echo "deb"
  elif command -v rpmbuild >/dev/null 2>&1 && command -v rpm >/dev/null 2>&1; then
    echo "rpm"
  else
    echo "appimage"
  fi
}

detect_arch_slug() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64)  echo "linux-x64" ;;
    aarch64|arm64) echo "linux-arm" ;;
    *)
      log "Error: unsupported host CPU architecture '$machine'"
      return 1
      ;;
  esac
}

get_installed_version() {
  local pkg_name="$1" format="$2" state_file="$3" legacy_state="$4"
  local ver="" status_line=""

  if [[ "$format" == "deb" ]] && command -v dpkg-query >/dev/null 2>&1; then
    status_line="$(dpkg-query -W -f='${Status}\t${Version}\n' "$pkg_name" 2>/dev/null || true)"
    if [[ "$status_line" == "install ok installed"* ]]; then
      ver="${status_line#*$'\t'}"
    fi
  elif [[ "$format" == "rpm" ]] && command -v rpm >/dev/null 2>&1; then
    ver="$(rpm -q --qf '%{VERSION}\n' "$pkg_name" 2>/dev/null || true)"
    [[ "$ver" == *"is not installed"* ]] && ver=""
  fi

  if [[ -z "$ver" && -f "$state_file" ]]; then
    ver="$(tr -d '[:space:]' < "$state_file" || true)"
  elif [[ -z "$ver" && -n "$legacy_state" && -f "$legacy_state" ]]; then
    ver="$(tr -d '[:space:]' < "$legacy_state" || true)"
  fi

  echo "$ver"
}

find_built_package() {
  local pkg_name="$1" display_name="$2" version="$3" format="$4"
  local outdir="$SCRIPT_DIR/dist"
  local -a matches=()

  shopt -s nullglob
  case "$format" in
    deb)      matches=("$outdir/${pkg_name}_${version}_"*.deb) ;;
    rpm)      matches=("$outdir/${pkg_name}-${version}-"*.rpm) ;;
    appimage) matches=("$outdir/${display_name// /-}-${version}-"*.AppImage) ;;
  esac
  shopt -u nullglob

  if ((${#matches[@]} > 0)); then
    echo "${matches[0]}"
  fi
}

human_size() {
  local file="$1"
  if [[ -f "$file" ]]; then
    du -h "$file" | cut -f1
  else
    echo "unknown"
  fi
}

prune_cache() {
  local keep_tar="$KEEP_TARBALLS" keep_log="$KEEP_LOGS"
  if [[ "$keep_tar" =~ ^[0-9]+$ ]] && ((keep_tar > 0)); then
    local prefix
    for prefix in Antigravity Antigravity-IDE; do
      mapfile -t _tars < <(
        find "$CACHE_DIR" -maxdepth 1 -type f -name "${prefix}-[0-9]*.tar.gz" -printf '%T@\t%p\n' 2>/dev/null \
          | sort -rn | cut -f2-
      )
      if ((${#_tars[@]} > keep_tar)); then
        local idx
        for ((idx = keep_tar; idx < ${#_tars[@]}; idx++)); do
          rm -f "${_tars[$idx]}"
        done
      fi
    done
  fi

  if [[ "$keep_log" =~ ^[0-9]+$ ]] && ((keep_log > 0)); then
    mapfile -t _logs < <(
      find "$CACHE_DIR" -maxdepth 1 -type f -name 'antigravity-check-*.log' -printf '%T@\t%p\n' 2>/dev/null \
        | sort -rn | cut -f2-
    )
    if ((${#_logs[@]} > keep_log)); then
      local idx
      for ((idx = keep_log; idx < ${#_logs[@]}; idx++)); do
        rm -f "${_logs[$idx]}"
      done
    fi
  fi
}

install_package() {
  local pkg_file="$1" format="$2" install_log="$3"
  {
    case "$format" in
      deb)
        sudo -n dpkg -i "$pkg_file"
        ;;
      rpm)
        if command -v dnf >/dev/null 2>&1; then
          sudo -n dnf upgrade -y "$pkg_file"
        else
          sudo -n rpm -Uvh "$pkg_file"
        fi
        ;;
      appimage)
        echo "AppImage does not require system installation: $pkg_file"
        ;;
    esac
  } > "$install_log" 2>&1
}

manual_install_hint() {
  local pkg_file="$1" format="$2"
  case "$format" in
    deb)      echo "sudo apt install \"$pkg_file\"" ;;
    rpm)      echo "sudo dnf upgrade \"$pkg_file\"" ;;
    appimage) echo "chmod +x \"$pkg_file\" && \"$pkg_file\"" ;;
  esac
}

# Handle --test-email immediately.
if [[ "$TEST_EMAIL" -eq 1 ]]; then
  if [[ -z "$NOTIFY_TO" ]]; then
    echo "Error: no recipient configured. Pass --email-to <addr> or set PG_NOTIFY_TO in $CONFIG_FILE" >&2
    exit 1
  fi
  log "Sending test notification email to $NOTIFY_TO ..."
  send_notification_email \
    "[Antigravity Checker] Test Notification" \
    "This is a test notification from packaged-gravity on ${HOST_NAME} at $(date). The run log is attached." \
    "$RUN_LOG" \
    "$NOTIFY_TO" \
    "$NOTIFY_FROM"
  exit $?
fi

# Prevent overlapping runs (skip lock for read-only checks).
if [[ "$CHECK_ONLY" -eq 0 ]] && command -v flock >/dev/null 2>&1; then
  exec 9>"$CACHE_DIR/.check-update.lock"
  if ! flock -n 9; then
    echo "Another check-update.sh run is already in progress; exiting." >&2
    exit 0
  fi
fi

EFFECTIVE_FORMAT="$(resolve_format)"
ARCH_SLUG="$(detect_arch_slug)"

log "=== Antigravity Update Checker Run Started on ${HOST_NAME} ==="
log "Product: $PRODUCT | Format: $EFFECTIVE_FORMAT | Arch: $ARCH_SLUG | Auto-install: $AUTO_INSTALL"

# Fetch download page once for all selected products.
log "Fetching release links from $DOWNLOAD_PAGE ..."
if ! command -v curl >/dev/null 2>&1; then
  log "Error: required tool 'curl' not found."
  exit 1
fi

PAGE_CONTENT="$(curl -fsSL "$DOWNLOAD_PAGE" 2>>"$RUN_LOG" || true)"
if [[ -z "$PAGE_CONTENT" ]]; then
  log "Error: Failed to fetch download page from $DOWNLOAD_PAGE"
  maybe_send_email "error" \
    "[Antigravity Checker] ERROR: Failed to reach download page" \
    "Antigravity check run on ${HOST_NAME} at $(date) could not retrieve ${DOWNLOAD_PAGE}.

See the attached log file for details."
  exit 1
fi

check_one_product() {
  local prod="$1"
  local pkg_name display_name tarball_prefix state_file legacy_state=""
  case "$prod" in
    agent)
      pkg_name="antigravity"
      display_name="Antigravity"
      tarball_prefix="Antigravity"
      state_file="$CACHE_DIR/last_seen_version-agent"
      legacy_state="$CACHE_DIR/last_seen_version"
      ;;
    ide)
      pkg_name="antigravity-ide"
      display_name="Antigravity IDE"
      tarball_prefix="Antigravity-IDE"
      state_file="$CACHE_DIR/last_seen_version-ide"
      ;;
  esac

  log "--- Checking $display_name ($prod) ---"

  local remote_url=""
  case "$prod" in
    agent)
      remote_url="$(echo "$PAGE_CONTENT" | grep -o -E "https://storage\.googleapis\.com/antigravity-public/antigravity-hub/[^\"' ]+/${ARCH_SLUG}/Antigravity\.tar\.gz" | head -1 || true)"
      ;;
    ide)
      remote_url="$(echo "$PAGE_CONTENT" | grep -o -E "https://[^\"' ]+/${ARCH_SLUG}/Antigravity(%20| )IDE\.tar\.gz" | head -1 || true)"
      ;;
  esac

  if [[ -z "$remote_url" ]]; then
    log "Error: Could not extract $ARCH_SLUG download URL for '$prod'"
    maybe_send_email "error" \
      "[Antigravity Checker] ERROR: Could not parse download URL ($display_name)" \
      "Antigravity check run on ${HOST_NAME} at $(date) could not extract a ${ARCH_SLUG} download URL for '${display_name}' from ${DOWNLOAD_PAGE}.

See the attached log file for details."
    return 1
  fi

  log "Detected remote URL: $remote_url"

  local remote_version=""
  if [[ "$remote_url" =~ /([0-9]+\.[0-9]+\.[0-9]+)(-[0-9]+)?/ ]]; then
    remote_version="${BASH_REMATCH[1]}"
  fi

  if [[ -z "$remote_version" ]]; then
    log "Error: Failed to parse version string from $remote_url"
    maybe_send_email "error" \
      "[Antigravity Checker] ERROR: Failed to parse version ($display_name)" \
      "Could not parse version string from remote URL: ${remote_url}.

See the attached log file for details."
    return 1
  fi

  local installed_version
  installed_version="$(get_installed_version "$pkg_name" "$EFFECTIVE_FORMAT" "$state_file" "$legacy_state")"
  log "Installed: ${installed_version:-none} | Upstream: $remote_version"

  local new_version_available=0
  if [[ "$FORCE_BUILD" -eq 1 ]]; then
    new_version_available=1
    log "Force build requested."
  elif [[ -z "$installed_version" ]]; then
    new_version_available=1
    log "No installed version detected; build required."
  elif [[ "$remote_version" != "$installed_version" ]]; then
    new_version_available=1
    log "Update available: $installed_version -> $remote_version"
  else
    log "$display_name is up to date (v$installed_version)."
  fi

  if [[ "$new_version_available" -eq 0 ]]; then
    maybe_send_email "uptodate" \
      "[Antigravity Checker] Checked: $display_name up to date (v$installed_version)" \
      "Antigravity check run on ${HOST_NAME} completed successfully.

Product: ${display_name}
Status: Up to date (no upgrade required)
Installed version: ${installed_version}
Upstream version: ${remote_version}
Checked at: $(date)
Source URL: ${remote_url}

The full check log is attached."
    return 0
  fi

  if [[ "$CHECK_ONLY" -eq 1 ]]; then
    log "Check-only mode: skipping download and build."
    return 0
  fi

  # Download tarball (reuse cached copy unless --force).
  local tarball_dest="$CACHE_DIR/${tarball_prefix}-${remote_version}.tar.gz"
  if [[ -s "$tarball_dest" && "$FORCE_BUILD" -eq 0 ]]; then
    log "Reusing cached tarball: $tarball_dest ($(human_size "$tarball_dest"))"
  else
    log "Downloading $remote_url ..."
    local part_file="${tarball_dest}.part"
    rm -f "$part_file"
    if ! curl -fsSL "$remote_url" -o "$part_file" >>"$RUN_LOG" 2>&1; then
      rm -f "$part_file"
      log "Error: Failed to download tarball from $remote_url"
      maybe_send_email "error" \
        "[Antigravity Checker] FAILED: Download error for $display_name v$remote_version" \
        "Attempted to download ${display_name} v${remote_version} on ${HOST_NAME}, but curl failed.
URL: ${remote_url}

The full run log is attached."
      return 1
    fi
    mv "$part_file" "$tarball_dest"
    log "Download completed: $(human_size "$tarball_dest")"
  fi

  # Build package.
  log "Building $EFFECTIVE_FORMAT package using build.sh ..."
  local build_log="$CACHE_DIR/build-${prod}-${remote_version}.log"
  local build_start build_end build_duration build_rc=0
  build_start="$(date +%s)"

  if "$SCRIPT_DIR/build.sh" "$tarball_dest" --product "$prod" --format "$EFFECTIVE_FORMAT" > "$build_log" 2>&1; then
    cat "$build_log" >> "$RUN_LOG"
    build_end="$(date +%s)"
    build_duration=$((build_end - build_start))

    local pkg_file pkg_size
    pkg_file="$(find_built_package "$pkg_name" "$display_name" "$remote_version" "$EFFECTIVE_FORMAT")"
    pkg_size="$(human_size "$pkg_file")"

    echo "$remote_version" > "$state_file"
    if [[ "$prod" == "agent" ]]; then
      echo "$remote_version" > "$CACHE_DIR/last_seen_version"
    fi
    log "Build SUCCESS in ${build_duration}s: ${pkg_file:-unknown} ($pkg_size)"

    local install_ok=0 install_status="Skipped (auto-install disabled)" install_details=""
    if [[ "$AUTO_INSTALL" -eq 1 && -n "$pkg_file" ]]; then
      log "Auto-install enabled; installing $pkg_file ..."
      local install_log="$CACHE_DIR/install-${prod}-${remote_version}.log"
      local install_rc=0
      if install_package "$pkg_file" "$EFFECTIVE_FORMAT" "$install_log"; then
        cat "$install_log" >> "$RUN_LOG"
        local active_ver
        active_ver="$(get_installed_version "$pkg_name" "$EFFECTIVE_FORMAT" "$state_file" "$legacy_state")"
        log "Package installed successfully (active version: ${active_ver:-$remote_version})."
        install_ok=1
        install_status="INSTALLED AUTOMATICALLY on ${HOST_NAME} (v${active_ver:-$remote_version})"
      else
        install_rc=$?
        cat "$install_log" >> "$RUN_LOG" || true
        log "Warning: Auto-install failed with exit code $install_rc (see $install_log)"
        install_status="FAILED (exit code $install_rc — verify passwordless sudo rule)"
        install_details="$(tail -n 20 "$install_log" 2>/dev/null || true)"
      fi
    fi

    if [[ "$install_ok" -eq 1 ]]; then
      maybe_send_email "change" \
        "[Antigravity Checker] SUCCESS: Built & Installed $display_name v$remote_version" \
        "A new version of ${display_name} was packaged and automatically installed on ${HOST_NAME}.

Summary:
- Previous Version: ${installed_version:-none}
- New Version: ${remote_version}
- Format: ${EFFECTIVE_FORMAT}
- Status: ${install_status}
- Package File: ${pkg_file} (${pkg_size})
- Build Duration: ${build_duration}s
- Timestamp: $(date)

The full build and install log is attached."
    elif [[ "$AUTO_INSTALL" -eq 1 ]]; then
      maybe_send_email "error" \
        "[Antigravity Checker] WARNING: Built $display_name v$remote_version (Install Failed)" \
        "A new version of ${display_name} (v${remote_version}) was packaged, but automatic installation failed.

Summary:
- Version: ${remote_version}
- Format: ${EFFECTIVE_FORMAT}
- Status: ${install_status}
- Package File: ${pkg_file} (${pkg_size})
- Build Duration: ${build_duration}s
- Timestamp: $(date)

To install manually:
  $(manual_install_hint "$pkg_file" "$EFFECTIVE_FORMAT")
${install_details:+
Installation Error Output:
----------------------------------------
$install_details
----------------------------------------}

The full run log is attached."
    else
      local hint
      hint="$(manual_install_hint "$pkg_file" "$EFFECTIVE_FORMAT")"
      log "To install manually: $hint"
      maybe_send_email "change" \
        "[Antigravity Checker] READY: Built $display_name v$remote_version" \
        "A new version of ${display_name} (v${remote_version}) was built on ${HOST_NAME} and is ready to install.

Summary:
- Previous Version: ${installed_version:-none}
- New Version: ${remote_version}
- Format: ${EFFECTIVE_FORMAT}
- Package File: ${pkg_file} (${pkg_size})
- Build Duration: ${build_duration}s
- Timestamp: $(date)

To install:
  ${hint}

The full build log is attached."
    fi
    return 0
  else
    build_rc=$?
    cat "$build_log" >> "$RUN_LOG" || true
    build_end="$(date +%s)"
    build_duration=$((build_end - build_start))
    log "Build FAILED with exit code $build_rc after ${build_duration}s."

    local log_snippet
    log_snippet="$(tail -n 25 "$build_log" 2>/dev/null || true)"
    maybe_send_email "error" \
      "[Antigravity Checker] FAILED: Build error for $display_name v$remote_version" \
      "New release ${display_name} v${remote_version} was downloaded on ${HOST_NAME}, but build.sh failed with exit code ${build_rc}.

Log snippet:
----------------------------------------
${log_snippet}
----------------------------------------

The full build and run log is attached."
    return "$build_rc"
  fi
}

OVERALL_RC=0
if [[ "$PRODUCT" == "both" ]]; then
  check_one_product agent || OVERALL_RC=$?
  check_one_product ide   || OVERALL_RC=$?
else
  check_one_product "$PRODUCT" || OVERALL_RC=$?
fi

prune_cache

if [[ "$OVERALL_RC" -eq 0 ]]; then
  log "=== Run Completed ==="
else
  log "=== Run Failed (exit code $OVERALL_RC) ==="
fi
exit "$OVERALL_RC"
