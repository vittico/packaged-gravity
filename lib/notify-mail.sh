# shellcheck shell=bash
# SPDX-License-Identifier: LicenseRef-MITNC-1.0
#
# notify-mail.sh - send plain-text email notifications (with optional log file
# attachments) via the host's local sendmail / Postfix MTA.
#
# This file is meant to be sourced, not executed.

_find_sendmail() {
  local cand
  for cand in /usr/sbin/sendmail /usr/lib/sendmail; do
    if [[ -x "$cand" ]]; then
      echo "$cand"
      return 0
    fi
  done
  if command -v sendmail >/dev/null 2>&1; then
    command -v sendmail
    return 0
  fi
  return 1
}

# send_notification_email <subject> <body> [attachment_path] [to] [from]
send_notification_email() {
  local subject="$1"
  local body="$2"
  local attachment="${3:-}"
  local to="${4:-${PG_NOTIFY_TO:-}}"
  local from="${5:-${PG_NOTIFY_FROM:-}}"

  if [[ -z "$to" ]]; then
    return 0
  fi

  if [[ -z "$from" ]]; then
    local host
    host="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo localhost)"
    from="packaged-gravity@${host}"
  fi

  local sendmail_bin
  if ! sendmail_bin="$(_find_sendmail)"; then
    echo "Warning: sendmail not found (install postfix/msmtp or disable email). Skipping notification." >&2
    return 1
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    echo "Warning: python3 not found. Cannot compose notification email." >&2
    return 1
  fi

  local rc=0
  python3 - "$sendmail_bin" "$subject" "$body" "$attachment" "$to" "$from" <<'PYEOF' || rc=$?
import os
import re
import subprocess
import sys
from email.message import EmailMessage
from email.utils import formatdate

sendmail_bin, subject, body, attachment, to_addr, from_addr = sys.argv[1:7]
ansi_re = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")

msg = EmailMessage()
msg["From"] = f"packaged-gravity <{from_addr}>"
msg["To"] = to_addr
msg["Subject"] = subject
msg["Date"] = formatdate(localtime=True)
msg.set_content(body)

if attachment and os.path.isfile(attachment):
    with open(attachment, "r", encoding="utf-8", errors="replace") as f:
        cleaned = ansi_re.sub("", f.read())
    msg.add_attachment(
        cleaned.encode("utf-8"),
        maintype="text",
        subtype="plain",
        filename=os.path.basename(attachment),
    )

proc = subprocess.run([sendmail_bin, "-t"], input=msg.as_bytes())
sys.exit(proc.returncode)
PYEOF

  if [[ $rc -eq 0 ]]; then
    echo "Notification email sent to $to: '$subject'${attachment:+ (attached: $(basename "$attachment"))}" >&2
  else
    echo "Warning: Failed to send email to $to (exit code $rc)" >&2
  fi
  return $rc
}
