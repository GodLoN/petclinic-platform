#!/usr/bin/env bash
set -euo pipefail

#
# create-observability-secrets.sh: create the private Secrets the observability stack needs.
#
#   ./scripts/create-observability-secrets.sh grafana        # Secret grafana-admin
#   ./scripts/create-observability-secrets.sh alertmanager   # Secret alertmanager-config (SMTP, optional Slack)
#
# Run it yourself in an interactive terminal. Secret values are read with "read -s" (not echoed), written
# to a private temporary directory (mode 700) and loaded with "kubectl create secret --from-file", so they
# never appear in shell history, process arguments, Git or chat. The directory is removed on exit.
#
# --dry-run renders everything but does not call kubectl; it keeps the directory and prints its path
# (delete it afterwards). Non-secret answers can be pre-set with SMTP_SMARTHOST, SMTP_FROM, SMTP_USER and
# ALERT_TO. Passwords are always asked for, or taken from the files named by GRAFANA_PASSWORD_FILE and
# SMTP_PASSWORD_FILE.
#

NS=monitoring
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMPLATE="$ROOT/k8s/base/observability/base/alertmanager/alertmanager.yml.tpl"
DRY=0
WHAT="${1:-}"
[ "${2:-}" = "--dry-run" ] && DRY=1
[ "$WHAT" = "grafana" ] || [ "$WHAT" = "alertmanager" ] || { echo "usage: $0 grafana|alertmanager [--dry-run]" >&2; exit 2; }
for cmd in python3 kubectl; do command -v "$cmd" >/dev/null || { echo "ERROR: $cmd not found" >&2; exit 1; }; done

umask 077
BASE="${XDG_RUNTIME_DIR:-$HOME/.cache}"
[ -n "$BASE" ] && [ -d "$BASE" ] && [ "$BASE" != "/" ] || { echo "ERROR: no usable temporary base directory" >&2; exit 1; }
DIR="$(mktemp -d "$BASE/obs-secret.XXXXXX")"
# Only ever act on the directory just created, never on an empty or root path.
case "$DIR" in "$BASE"/obs-secret.??????) ;; *) echo "ERROR: unexpected temporary directory '$DIR'" >&2; exit 1 ;; esac
[ "$DRY" = 1 ] || trap 'rm -rf -- "$DIR"' EXIT

ask() { # ask VAR "prompt" [default]
  local var="$1" prompt="$2" def="${3:-}" val="${!1:-}"
  if [ -z "$val" ]; then
    read -r -p "$prompt${def:+ [$def]}: " val
    val="${val:-$def}"
  fi
  [ -n "$val" ] || { echo "ERROR: $var is required" >&2; exit 1; }
  printf -v "$var" '%s' "$val"
}

ask_secret() { # ask_secret OUTFILE "prompt" [PRESET_FILE]
  local out="$1" prompt="$2" preset="${3:-}" a b
  [ -n "$out" ] || { echo "ERROR: empty output path" >&2; exit 1; }
  if [ -n "$preset" ]; then
    [ -f "$preset" ] && [ -s "$preset" ] || { echo "ERROR: preset file '$preset' is missing or empty" >&2; exit 1; }
    cp -- "$preset" "$out"
  else
    read -r -s -p "$prompt: " a; echo
    read -r -s -p "$prompt (again): " b; echo
    [ -n "$a" ] && [ "$a" = "$b" ] || { echo "ERROR: empty or different values" >&2; exit 1; }
    printf '%s' "$a" > "$out"
  fi
  chmod 600 "$out"
}

apply_secret() { # apply_secret NAME FILE...
  local name="$1"; shift
  local args=() f
  for f in "$@"; do
    case "$f" in "$DIR"/?*) ;; *) echo "ERROR: '$f' is not inside the temporary directory" >&2; exit 1 ;; esac
    [ -f "$f" ] && [ -s "$f" ] || { echo "ERROR: '$f' is missing or empty" >&2; exit 1; }
    args+=("--from-file=$(basename "$f")=$f")
  done
  if [ "$DRY" = 1 ]; then echo "dry run: would create Secret $NS/$name from: $(for f in "$@"; do basename "$f"; done | tr '\n' ' ')"; return; fi
  kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n "$NS" create secret generic "$name" "${args[@]}" --dry-run=client -o yaml | kubectl apply -f -
}

if [ "$WHAT" = "grafana" ]; then
  GF_USER="${GF_USER:-}"; ask GF_USER "Grafana admin user" admin
  printf '%s' "$GF_USER" > "$DIR/admin-user"
  ask_secret "$DIR/admin-password" "Grafana admin password" "${GRAFANA_PASSWORD_FILE:-}"
  apply_secret grafana-admin "$DIR/admin-user" "$DIR/admin-password"
else
  SMTP_SMARTHOST="${SMTP_SMARTHOST:-}"; SMTP_FROM="${SMTP_FROM:-}"; SMTP_USER="${SMTP_USER:-}"; ALERT_TO="${ALERT_TO:-}"
  ask SMTP_SMARTHOST "SMTP server host:port (e.g. smtp.example.com:587)"
  ask SMTP_USER "SMTP username"
  ask SMTP_FROM "Sender address" "$SMTP_USER"
  ask ALERT_TO "Recipient address(es), comma separated"
  ask_secret "$DIR/smtp-password" "SMTP password or app password" "${SMTP_PASSWORD_FILE:-}"
  FILES=("$DIR/alertmanager.yml" "$DIR/smtp-password")
  if [ -z "${SLACK_WEBHOOK_URL_FILE:-}" ]; then
    read -r -p "Also send to Slack? [y/N]: " yn
  else yn=y; fi
  if [ "${yn:-n}" = "y" ] || [ "${yn:-n}" = "Y" ]; then
    ask_secret "$DIR/slack-webhook-url" "Slack webhook URL" "${SLACK_WEBHOOK_URL_FILE:-}"
    FILES+=("$DIR/slack-webhook-url"); SLACK=1
  else SLACK=0; fi
  # The renderer reads exactly these seven variables. Shell variables are not exported, so pass each one
  # explicitly. No password is among them: passwords only ever travel as files.
  SMTP_SMARTHOST="$SMTP_SMARTHOST" SMTP_FROM="$SMTP_FROM" SMTP_USER="$SMTP_USER" ALERT_TO="$ALERT_TO" \
  SLACK="$SLACK" TEMPLATE="$TEMPLATE" OUT="$DIR/alertmanager.yml" python3 -I - <<'PY'
import json, os
t = open(os.environ["TEMPLATE"]).read()
q = lambda k: json.dumps(os.environ[k])          # a JSON string is a valid, safely quoted YAML scalar
slack = ("    slack_configs:\n      - api_url_file: /etc/alertmanager/slack-webhook-url\n        send_resolved: true"
         if os.environ["SLACK"] == "1" else "")
t = (t.replace("@SMTP_SMARTHOST@", q("SMTP_SMARTHOST")).replace("@SMTP_FROM@", q("SMTP_FROM"))
      .replace("@SMTP_USER@", q("SMTP_USER")).replace("@ALERT_TO@", q("ALERT_TO")))
t = t.replace("#SLACK_CONFIGS#", slack) if slack else t.replace("#SLACK_CONFIGS#\n", "")
open(os.environ["OUT"], "w").write(t)
PY
  apply_secret alertmanager-config "${FILES[@]}"
fi
[ "$DRY" = 1 ] && echo "rendered files kept in $DIR (contains secrets: delete it with rm -rf)" || echo "done; temporary files removed"
