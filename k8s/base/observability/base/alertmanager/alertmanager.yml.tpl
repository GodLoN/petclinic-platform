# TEMPLATE, not loaded by Kustomize. scripts/create-observability-secrets.sh alertmanager fills the
# @...@ values from your input and stores the result in Secret alertmanager-config (never in Git).
# The SMTP password and the optional Slack webhook are separate files in that Secret.
global:
  smtp_smarthost: @SMTP_SMARTHOST@
  smtp_from: @SMTP_FROM@
  smtp_auth_username: @SMTP_USER@
  smtp_auth_password_file: /etc/alertmanager/smtp-password
  smtp_require_tls: true

route:
  receiver: notify
  group_by: [alertname, service, namespace]
  # Warnings are batched.
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 4h
  routes:
    # Critical alerts notify immediately.
    - matchers: ['severity="critical"']
      receiver: notify
      group_wait: 0s
      group_interval: 1m
      repeat_interval: 1h

receivers:
  - name: notify
    email_configs:
      - to: @ALERT_TO@
        send_resolved: true
#SLACK_CONFIGS#

inhibit_rules:
  # A down service explains its own error-rate and latency alerts.
  - source_matchers: ['alertname="ServiceDown"']
    target_matchers: ['alertname=~"HighErrorRate|HighLatency"']
    equal: [service]
  # A critical alert suppresses the same alert at warning level.
  - source_matchers: ['severity="critical"']
    target_matchers: ['severity="warning"']
    equal: [alertname, namespace]
# Maintenance windows: create silences in the UI or with amtool (docs/observability-guide.md).
