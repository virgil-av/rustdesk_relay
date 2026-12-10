#!/usr/bin/env bash
set -Eeuo pipefail

# Install RustDesk Server OSS on Armbian/Debian/Ubuntu ARM boards.
# Usage: sudo bash install.sh [public-ip-or-dns-name]

APP_DIR="/opt/rustdesk-server"
DATA_DIR="${APP_DIR}/data"
IMAGE="rustdesk/rustdesk-server:latest"
RELAY_HOST="${1:-}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

say() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ ${EUID} -eq 0 ]] || die "Run with sudo: sudo bash install.sh [public-ip-or-dns-name]"
[[ -r /etc/os-release ]] || die "Cannot identify Linux distribution. This script expects Armbian/Debian/Ubuntu."
. /etc/os-release
case "${ID:-} ${ID_LIKE:-}" in
  *debian*|*ubuntu*|*armbian*) ;;
  *) die "Unsupported distribution '${PRETTY_NAME:-unknown}'. Use Armbian based on Debian or Ubuntu." ;;
esac

case "$(dpkg --print-architecture)" in
  arm64|armhf|amd64) ;;
  *) die "Unsupported CPU architecture: $(dpkg --print-architecture). Expected ARM64 or 32-bit ARM." ;;
esac

if [[ -z "$RELAY_HOST" ]]; then
  read -r -p "Public IP address or DNS name clients will use (not a local 192.168.x.x address): " RELAY_HOST
fi
[[ -n "$RELAY_HOST" ]] || die "A public IP address or DNS name is required."
[[ "$RELAY_HOST" =~ ^[A-Za-z0-9.:-]+$ ]] || die "Use a DNS name, IPv4 address, or unbracketed IPv6 address only."

say "Installing Docker and Python dashboard dependencies"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates iproute2 python3 python3-venv openssl
if command -v docker >/dev/null 2>&1; then
  say "Found existing Docker ($(docker --version)); keeping its current installation"
else
  say "Docker is not installed; installing Armbian/Debian's docker.io package"
  apt-get install -y docker.io
fi
systemctl enable --now docker

say "Creating persistent RustDesk server data directory"
install -d -m 0750 "$DATA_DIR"
printf 'RELAY_HOST=%s\n' "$RELAY_HOST" > /etc/rustdesk-server.env
chmod 0600 /etc/rustdesk-server.env

say "Writing systemd services"
cat > /etc/systemd/system/rustdesk-hbbr.service <<EOF
[Unit]
Description=RustDesk relay server (hbbr)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=-/usr/bin/docker rm -f rustdesk-hbbr
ExecStart=/usr/bin/docker run --rm --name rustdesk-hbbr --network host -v ${DATA_DIR}:/root ${IMAGE} hbbr
ExecStop=/usr/bin/docker stop -t 10 rustdesk-hbbr
Restart=always
RestartSec=5
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/rustdesk-hbbs.service <<EOF
[Unit]
Description=RustDesk ID/rendezvous server (hbbs)
Requires=docker.service rustdesk-hbbr.service
After=docker.service rustdesk-hbbr.service network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/rustdesk-server.env
ExecStartPre=-/usr/bin/docker rm -f rustdesk-hbbs
ExecStart=/usr/bin/docker run --rm --name rustdesk-hbbs --network host -v ${DATA_DIR}:/root ${IMAGE} hbbs -r \${RELAY_HOST}:21117
ExecStop=/usr/bin/docker stop -t 10 rustdesk-hbbs
Restart=always
RestartSec=5
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF

say "Installing the authenticated HTTPS management dashboard"
install -d -m 0750 /opt/rustdesk-dashboard /etc/rustdesk-dashboard
install -d -m 0700 /var/backups/rustdesk
install -m 0644 "${SCRIPT_DIR}/dashboard/app.py" /opt/rustdesk-dashboard/app.py
python3 -m venv /opt/rustdesk-dashboard/venv
/opt/rustdesk-dashboard/venv/bin/pip install --disable-pip-version-check -r "${SCRIPT_DIR}/dashboard/requirements.txt"

DASHBOARD_BIND_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')"
if [[ -z "$DASHBOARD_BIND_IP" ]]; then
  DASHBOARD_BIND_IP="$(hostname -I | awk '{print $1}')"
fi
[[ "$DASHBOARD_BIND_IP" =~ ^[0-9.]+$ ]] || die "Could not determine this board's LAN IPv4 address. Connect it to the LAN and retry."

if [[ ! -s /etc/rustdesk-dashboard/dashboard.env ]] || ! grep -q '^DASHBOARD_PASSWORD=.' /etc/rustdesk-dashboard/dashboard.env; then
  DASHBOARD_PASSWORD="$(openssl rand -hex 24)"
  printf 'DASHBOARD_USER=admin\nDASHBOARD_PASSWORD=%s\nDASHBOARD_BIND_IP=%s\n' "$DASHBOARD_PASSWORD" "$DASHBOARD_BIND_IP" > /etc/rustdesk-dashboard/dashboard.env
  chmod 0600 /etc/rustdesk-dashboard/dashboard.env
else
  sed -i "s/^DASHBOARD_BIND_IP=.*/DASHBOARD_BIND_IP=${DASHBOARD_BIND_IP}/" /etc/rustdesk-dashboard/dashboard.env
  if ! grep -q '^DASHBOARD_BIND_IP=' /etc/rustdesk-dashboard/dashboard.env; then
    printf 'DASHBOARD_BIND_IP=%s\n' "$DASHBOARD_BIND_IP" >> /etc/rustdesk-dashboard/dashboard.env
  fi
  chmod 0600 /etc/rustdesk-dashboard/dashboard.env
  DASHBOARD_PASSWORD="$(sed -n 's/^DASHBOARD_PASSWORD=//p' /etc/rustdesk-dashboard/dashboard.env)"
fi

openssl req -x509 -newkey rsa:2048 -nodes -days 1825 \
  -keyout /etc/rustdesk-dashboard/dashboard.key -out /etc/rustdesk-dashboard/dashboard.crt \
  -subj "/CN=${DASHBOARD_BIND_IP}" -addext "subjectAltName=IP:${DASHBOARD_BIND_IP}"
chmod 0600 /etc/rustdesk-dashboard/dashboard.key
chmod 0644 /etc/rustdesk-dashboard/dashboard.crt

cat > /etc/systemd/system/rustdesk-dashboard.service <<'EOF'
[Unit]
Description=RustDesk LAN management dashboard
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/rustdesk-dashboard/dashboard.env
WorkingDirectory=/opt/rustdesk-dashboard
ExecStart=/opt/rustdesk-dashboard/venv/bin/uvicorn app:app --host ${DASHBOARD_BIND_IP} --port 8443 --ssl-keyfile /etc/rustdesk-dashboard/dashboard.key --ssl-certfile /etc/rustdesk-dashboard/dashboard.crt
Restart=always
RestartSec=5
User=root
Group=root
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/etc/rustdesk-server.env /opt/rustdesk-server /var/backups/rustdesk

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
say "Downloading the official RustDesk Server image and starting both services"
docker pull "$IMAGE"
systemctl enable --now rustdesk-hbbr.service rustdesk-hbbs.service rustdesk-dashboard.service
install -m 0755 "${SCRIPT_DIR}/rustdeskctl.sh" /usr/local/sbin/rustdeskctl
install -m 0755 "${SCRIPT_DIR}/rustdeskdash.sh" /usr/local/sbin/rustdeskdash

[[ "$(systemctl is-enabled rustdesk-hbbr.service)" == enabled ]] || die "Could not enable hbbr to start at boot."
[[ "$(systemctl is-enabled rustdesk-hbbs.service)" == enabled ]] || die "Could not enable hbbs to start at boot."
[[ "$(systemctl is-enabled rustdesk-dashboard.service)" == enabled ]] || die "Could not enable dashboard to start at boot."

for _ in {1..30}; do
  [[ -s "$DATA_DIR/id_ed25519.pub" ]] && break
  sleep 1
done
[[ -s "$DATA_DIR/id_ed25519.pub" ]] || die "Services started, but the public key was not created. Check: journalctl -u rustdesk-hbbs -u rustdesk-hbbr"

printf '\nInstallation complete.\n'
printf 'Server address: %s\n' "$RELAY_HOST"
printf 'Server key:     '
cat "$DATA_DIR/id_ed25519.pub"
printf '\n'
printf 'Save this key privately. Add it and the server address to each RustDesk client.\n'
printf 'Status: sudo systemctl status rustdesk-hbbs rustdesk-hbbr\n'
printf 'Logs:   sudo journalctl -u rustdesk-hbbs -u rustdesk-hbbr -f\n'
printf 'Manage: sudo rustdeskctl menu\n'
printf 'Dashboard: https://%s:8443/ (username: admin)\n' "$DASHBOARD_BIND_IP"
printf 'Dashboard password: %s\n' "$DASHBOARD_PASSWORD"
printf 'Dashboard credentials are also stored in /etc/rustdesk-dashboard/dashboard.env (root-only).\n'
