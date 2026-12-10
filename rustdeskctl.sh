#!/usr/bin/env bash
set -Eeuo pipefail

DATA_DIR="/opt/rustdesk-server/data"
IMAGE="rustdesk/rustdesk-server:latest"
SERVICES=(rustdesk-hbbs.service rustdesk-hbbr.service)

usage() {
  cat <<'EOF'
RustDesk Server manager

Usage: sudo rustdeskctl COMMAND

  menu       Interactive control menu
  status     Service state, containers, listening ports, key, recent logs
  monitor    Live status view (refreshes every 5 seconds; Ctrl+C to exit)
  start      Start both services
  stop       Stop both services
  restart    Restart both services
  logs       Follow both services' logs (Ctrl+C to exit)
  update     Pull the latest image and restart both services
  key        Display the public key for RustDesk clients
  backup     Create a timestamped backup of server data and keys
EOF
}

require_root() {
  if [[ ${EUID} -ne 0 ]]; then
    echo "Run this command with sudo, for example: sudo rustdeskctl status" >&2
    exit 1
  fi
}

service_status() {
  local service state
  for service in "${SERVICES[@]}"; do
    state="$(systemctl is-active "$service" 2>/dev/null || true)"
    printf '%-24s %s\n' "$service" "${state:-unknown}"
  done
}

show_ports() {
  if ! command -v ss >/dev/null 2>&1; then
    echo "ss is not installed; install iproute2 to inspect listening ports."
    return
  fi
  echo "Expected listeners (TCP 21115-21117, UDP 21116):"
  local port proto found
  for port in 21115 21116 21117; do
    if ss -H -lnt "( sport = :${port} )" 2>/dev/null | grep -q .; then
      printf '  TCP %s: listening\n' "$port"
    else
      printf '  TCP %s: NOT listening\n' "$port"
    fi
  done
  if ss -H -lnu "( sport = :21116 )" 2>/dev/null | grep -q .; then
    echo "  UDP 21116: listening"
  else
    echo "  UDP 21116: NOT listening"
  fi
}

show_status() {
  echo "=== RustDesk services ==="
  service_status
  echo
  echo "=== Docker containers ==="
  docker ps --filter name=rustdesk-hbbs --filter name=rustdesk-hbbr --format '  {{.Names}}: {{.Status}}' 2>/dev/null || true
  echo
  show_ports
  echo
  if [[ -s "${DATA_DIR}/id_ed25519.pub" ]]; then
    printf 'Public key: '
    cat "${DATA_DIR}/id_ed25519.pub"
  else
    echo "Public key: not present yet"
  fi
  echo
  echo "=== Recent service log lines ==="
  journalctl -u rustdesk-hbbs -u rustdesk-hbbr -n 8 --no-pager 2>/dev/null || true
}

monitor() {
  while true; do
    clear
    printf 'RustDesk server monitor — %s (Ctrl+C to exit)\n\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    service_status
    echo
    docker ps --filter name=rustdesk-hbbs --filter name=rustdesk-hbbr --format 'Container {{.Names}}: {{.Status}}' 2>/dev/null || true
    echo
    show_ports
    echo
    echo "Recent activity (last 12 log lines):"
    journalctl -u rustdesk-hbbs -u rustdesk-hbbr -n 12 --no-pager 2>/dev/null || true
    sleep 5
  done
}

backup() {
  local destination="/root/rustdesk-server-backup-$(date '+%Y%m%d-%H%M%S').tar.gz"
  [[ -d "$DATA_DIR" ]] || { echo "No data directory at ${DATA_DIR}" >&2; return 1; }
  umask 077
  tar -czf "$destination" -C /opt/rustdesk-server data
  echo "Backup created: ${destination}"
  echo "This archive includes the private server key. Keep it secure."
}

menu() {
  local choice
  while true; do
    cat <<'EOF'

RustDesk Server control
  1) Status and recent activity
  2) Live monitor
  3) Start
  4) Stop
  5) Restart
  6) Follow logs
  7) Update server image
  8) Show client public key
  9) Back up server data and keys
  0) Exit
EOF
    read -r -p 'Choose an action: ' choice
    case "$choice" in
      1) show_status ;;
      2) monitor ;;
      3) systemctl start "${SERVICES[@]}" ;;
      4) systemctl stop "${SERVICES[@]}" ;;
      5) systemctl restart "${SERVICES[@]}" ;;
      6) journalctl -u rustdesk-hbbs -u rustdesk-hbbr -f ;;
      7) docker pull "$IMAGE" && systemctl restart rustdesk-hbbr.service rustdesk-hbbs.service ;;
      8) [[ -s "${DATA_DIR}/id_ed25519.pub" ]] && cat "${DATA_DIR}/id_ed25519.pub" || echo "Public key not found." ;;
      9) backup ;;
      0) return ;;
      *) echo "Choose a number from 0 to 9." ;;
    esac
  done
}

command="${1:-menu}"
case "$command" in
  menu) require_root; menu ;;
  status) require_root; show_status ;;
  monitor) require_root; monitor ;;
  start) require_root; systemctl start "${SERVICES[@]}" ;;
  stop) require_root; systemctl stop "${SERVICES[@]}" ;;
  restart) require_root; systemctl restart "${SERVICES[@]}" ;;
  logs) require_root; journalctl -u rustdesk-hbbs -u rustdesk-hbbr -f ;;
  update) require_root; docker pull "$IMAGE"; systemctl restart rustdesk-hbbr.service rustdesk-hbbs.service ;;
  key) [[ -s "${DATA_DIR}/id_ed25519.pub" ]] && cat "${DATA_DIR}/id_ed25519.pub" || { echo "Public key not found." >&2; exit 1; } ;;
  backup) require_root; backup ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
