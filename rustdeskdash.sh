#!/usr/bin/env bash
set -Eeuo pipefail

SERVICE="rustdesk-dashboard.service"
ENV_FILE="/etc/rustdesk-dashboard/dashboard.env"

usage() {
  cat <<'EOF'
RustDesk web dashboard manager

Usage: sudo rustdeskdash COMMAND

  menu               Interactive dashboard control menu
  status             Show service, URL, port, and installation status
  monitor            Refresh dashboard health every 5 seconds (Ctrl+C to exit)
  start              Start the dashboard
  stop               Stop the dashboard
  restart            Restart the dashboard
  logs               Follow dashboard service logs (Ctrl+C to exit)
  password           Recover/display the current admin password
  reset-password     Generate and apply a new admin password
  url                Print the local HTTPS dashboard URL
EOF
}

require_root() {
  if [[ ${EUID} -ne 0 ]]; then
    echo "Run with sudo, for example: sudo rustdeskdash status" >&2
    exit 1
  fi
}

read_env_value() {
  local key="$1"
  [[ -r "$ENV_FILE" ]] || return 0
  sed -n "s/^${key}=//p" "$ENV_FILE" | tail -n 1
}

dashboard_status() {
  local state enabled ip url
  state="$(systemctl is-active "$SERVICE" 2>/dev/null || true)"
  enabled="$(systemctl is-enabled "$SERVICE" 2>/dev/null || true)"
  ip="$(read_env_value DASHBOARD_BIND_IP)"
  if [[ -n "$ip" ]]; then url="https://${ip}:8443/"; else url="(dashboard address not configured)"; fi
  printf 'Service:        %s\n' "${state:-unknown}"
  printf 'Starts at boot: %s\n' "${enabled:-unknown}"
  printf 'URL:            %s\n' "$url"
  if command -v ss >/dev/null 2>&1 && ss -H -ltn '( sport = :8443 )' 2>/dev/null | grep -q .; then
    echo 'Port 8443/TCP:  listening'
  else
    echo 'Port 8443/TCP:  not listening'
  fi
  if [[ -x /opt/rustdesk-dashboard/venv/bin/uvicorn && -f /opt/rustdesk-dashboard/app.py ]]; then
    echo 'App files:      present'
  else
    echo 'App files:      missing or incomplete'
  fi
}

show_password() {
  local username password
  username="$(read_env_value DASHBOARD_USER)"
  password="$(read_env_value DASHBOARD_PASSWORD)"
  [[ -n "$password" ]] || { echo "Dashboard password not found at ${ENV_FILE}" >&2; return 1; }
  printf 'Username: %s\nPassword: %s\n' "${username:-admin}" "$password"
}

reset_password() {
  local username ip password temporary
  [[ -f "$ENV_FILE" ]] || { echo "Dashboard settings not found at ${ENV_FILE}" >&2; return 1; }
  username="$(read_env_value DASHBOARD_USER)"
  ip="$(read_env_value DASHBOARD_BIND_IP)"
  username="${username:-admin}"
  [[ -n "$ip" ]] || { echo 'Dashboard LAN address is missing from its settings.' >&2; return 1; }
  command -v openssl >/dev/null 2>&1 || { echo 'openssl is required to generate a password.' >&2; return 1; }
  password="$(openssl rand -hex 24)"
  temporary="${ENV_FILE}.new"
  umask 077
  printf 'DASHBOARD_USER=%s\nDASHBOARD_PASSWORD=%s\nDASHBOARD_BIND_IP=%s\n' "$username" "$password" "$ip" > "$temporary"
  chmod 0600 "$temporary"
  mv -f -- "$temporary" "$ENV_FILE"
  if ! systemctl restart "$SERVICE"; then
    echo 'Password was changed, but the dashboard did not restart. Check: sudo journalctl -u rustdesk-dashboard -n 60 --no-pager' >&2
    return 1
  fi
  printf 'New dashboard login:\nUsername: %s\nPassword: %s\n' "$username" "$password"
}

monitor() {
  while true; do
    clear
    printf 'RustDesk dashboard monitor — %s (Ctrl+C to exit)\n\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    dashboard_status
    echo
    echo 'Recent dashboard log lines:'
    journalctl -u "$SERVICE" -n 10 --no-pager 2>/dev/null || true
    sleep 5
  done
}

menu() {
  local choice
  while true; do
    cat <<'EOF'

RustDesk web dashboard control
  1) Status and URL
  2) Live monitor
  3) Start dashboard
  4) Stop dashboard
  5) Restart dashboard
  6) Follow dashboard logs
  7) Recover current admin password
  8) Reset admin password
  0) Exit
EOF
    read -r -p 'Choose an action: ' choice
    case "$choice" in
      1) dashboard_status ;;
      2) monitor ;;
      3) systemctl start "$SERVICE" ;;
      4) systemctl stop "$SERVICE" ;;
      5) systemctl restart "$SERVICE" ;;
      6) journalctl -u "$SERVICE" -f ;;
      7) show_password ;;
      8) reset_password ;;
      0) return ;;
      *) echo 'Choose a number from 0 to 8.' ;;
    esac
  done
}

command="${1:-menu}"
case "$command" in
  menu) require_root; menu ;;
  status) require_root; dashboard_status ;;
  monitor) require_root; monitor ;;
  start) require_root; systemctl start "$SERVICE" ;;
  stop) require_root; systemctl stop "$SERVICE" ;;
  restart) require_root; systemctl restart "$SERVICE" ;;
  logs) require_root; journalctl -u "$SERVICE" -f ;;
  password) require_root; show_password ;;
  reset-password) require_root; reset_password ;;
  url)
    require_root
    ip="$(read_env_value DASHBOARD_BIND_IP)"
    [[ -n "$ip" ]] || { echo 'Dashboard address not configured.' >&2; exit 1; }
    printf 'https://%s:8443/\n' "$ip"
    ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
