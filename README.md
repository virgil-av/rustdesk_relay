# Private RustDesk relay on Armbian

This package installs **RustDesk Server OSS** (`hbbs` + `hbbr`) on either an Orange Pi PC running 32-bit Armbian or a NanoPi R4S running 64-bit Armbian. It uses the official multi-architecture RustDesk Docker image, Docker's host networking, persistent key storage, and systemd services enabled to start on every boot. Systemd also restarts either service if its process exits unexpectedly.

The Orange Pi PC is an older, relatively low-powered board. It should work for a small number of connections, but connection performance depends mostly on upload bandwidth and whether traffic must be relayed. The NanoPi R4S is the stronger choice when available.

## Files and what they do

- `install.sh` installs or configures Docker (it keeps an existing `docker` command), installs the dashboard's Python dependencies in a virtual environment, creates the systemd services, and enables them at boot.
- `rustdeskctl.sh` provides the terminal menu and commands for status, monitoring, logs, service control, image updates, key display, and backups. The installer installs it as `/usr/local/sbin/rustdeskctl`.
- `rustdeskdash.sh` provides separate dashboard controls: status, URL, monitoring, start/stop/restart, logs, and password recovery or reset. The installer installs it as `/usr/local/sbin/rustdeskdash`.
- `dashboard/app.py` is the authenticated FastAPI web dashboard. It reports service and port status, shows logs and client setup values, and handles server controls and configuration changes.
- `dashboard/requirements.txt` lists FastAPI and Uvicorn, installed into `/opt/rustdesk-dashboard/venv` by the installer.

RustDesk Server OSS itself runs as two services: `hbbs` handles IDs/rendezvous and tells clients where the relay is; `hbbr` relays session traffic when a direct peer-to-peer connection cannot be made.

## Before installing

You need:

- Armbian already installed and updated, with SSH or console access and a sudo-capable account.
- A wired network connection and a stable LAN address for the board. Set a DHCP reservation in your router.
- A public IPv4 address, or a DNS name that points to it. If your ISP uses CGNAT, ordinary router port forwarding will not expose the board; use a VPS or a private mesh VPN such as Tailscale/WireGuard instead.
- Permission to forward ports on the internet-facing router.

The server does not need a monitor or desktop after setup. Run the server on **one** board; the other board can remain a spare or be used as a replacement. The installer does not change the router or enable the host firewall.

## Install

Copy this folder onto the board (or clone the repository), then run:

```bash
cd rustdesk-relay
chmod +x install.sh
sudo ./install.sh YOUR_PUBLIC_IP_OR_DNS_NAME
```

For example:

```bash
sudo ./install.sh remote.example.net
```

If the address is omitted, the script prompts for it. Do not enter the board's private LAN address if clients will connect from outside your home. The installer keeps Docker if it is already installed; it installs the `docker.io` package only when no `docker` command is present. It then downloads the official RustDesk Server image for the board's architecture, creates systemd services, and prints the server public key.

## Router and firewall

Forward these ports from the router to the board's reserved LAN IP. Allow them through any host firewall too.

| Port | Protocol | Purpose |
|---|---|---|
| 21115 | TCP | NAT test |
| 21116 | TCP and UDP | ID/rendezvous and hole punching |
| 21117 | TCP | Relay |

Ports 21118/TCP and 21119/TCP are only needed for RustDesk web-client support and are not configured here. Do not expose SSH (port 22) to the internet unless you have separately secured it.

If your router supports hairpin NAT poorly, clients inside your home may need a local DNS override so the same server name resolves to the board's LAN IP when at home.

## Configure RustDesk clients

On each client device:

1. Install the RustDesk client.
2. Open **Settings → Network → ID/Relay Server** (wording may vary by client version).
3. Set **ID Server** to your public hostname/IP. Leave **Relay Server** and **API Server** blank; `hbbs` advertises the relay address configured on the server, and API Server is for Pro features.
4. Paste the `id_ed25519.pub` value into **Key**. You can download this public key from the web dashboard.
5. Save, then check that the client reports **Ready**.

The key is generated in `/opt/rustdesk-server/data/id_ed25519.pub`. Keep the matching private key file `id_ed25519` safe and backed up. Never share that private file. The public key is intended to be copied into clients.

## Manage the server

The installer provides both a browser dashboard and the `rustdeskctl` terminal menu.

### Web dashboard

Open the HTTPS address printed at the end of installation, for example `https://192.168.1.40:8443/`. The dashboard binds to the board's LAN IPv4 address and has a randomly generated administrator password. The installer prints the password once; it is also stored in `/etc/rustdesk-dashboard/dashboard.env`, readable only by root. Use username `admin`.

The dashboard certificate is self-signed, so your browser will show a certificate warning the first time. Verify that the address is the board's LAN IP, then proceed to the page. The dashboard shows the RustDesk OSS client settings (ID Server from your configured relay address, Relay Server blank, API Server blank, and Key), plus service/boot state, listening ports, uptime/storage, and recent logs. Use **Download public key** to save `id_ed25519.pub`. Or choose **Generate and copy import string**, then in each RustDesk client choose **Settings → Network → Import Server Config** and paste/apply the copied string. The generated value uses RustDesk's client export format (reversed Base64 JSON) and contains the server address and public key; it's meant to be shared with clients, not kept private like the server's private key. The dashboard can also start/stop/restart either server component, pull an updated RustDesk image, create a key backup, and change the advertised relay hostname/IP (which restarts `hbbs`).

Dashboard maintenance commands:

```bash
sudo rustdeskdash                         # interactive dashboard menu
sudo rustdeskdash status                  # service and listener status
sudo rustdeskdash monitor                 # live view; Ctrl+C to exit
sudo rustdeskdash restart                 # restart web interface
sudo rustdeskdash logs                    # follow dashboard logs
sudo rustdeskdash url                     # print its LAN URL
sudo rustdeskdash password                # recover current admin password
sudo rustdeskdash reset-password          # generate and apply a new password
```

The dashboard login username is `admin`. Password recovery prints the current password; reset generates and applies a replacement, then prints it. The source settings file is `/etc/rustdesk-dashboard/dashboard.env` and is root-readable only. The dashboard service is separate from the RustDesk ID and relay services, so restarting it does not restart an active RustDesk relay. You can also use `sudo systemctl restart rustdesk-dashboard` and `sudo journalctl -u rustdesk-dashboard -f` directly.

Keep port **8443** on the LAN only: do not create a router port-forward for it. If you have enabled a host firewall, allow 8443/TCP only from your LAN subnet. For UFW, replace the example subnet with yours:

```bash
sudo ufw allow from 192.168.1.0/24 to any port 8443 proto tcp
```

The dashboard starts at boot and restarts if it exits unexpectedly. Check it with `sudo systemctl status rustdesk-dashboard` or view its logs with `sudo journalctl -u rustdesk-dashboard -f`.

### Terminal manager

The installer puts `rustdeskctl` in `/usr/local/sbin`. Launch the interactive menu with:

```bash
sudo rustdeskctl
```

The menu can show status, run a live monitor, start/stop/restart services, follow logs, update the server image, show the client key, or create a secure backup of the server data and keys. You can also run actions directly:

```bash
sudo rustdeskctl status
sudo rustdeskctl monitor
sudo rustdeskctl restart
sudo rustdeskctl stop
sudo rustdeskctl start
sudo rustdeskctl logs
sudo rustdeskctl update
sudo rustdeskctl backup
```

`monitor` refreshes every five seconds and shows service/container state, whether expected ports are listening, the client public key, and recent service log activity. Press **Ctrl+C** to exit the monitor or log view. This is a server-health/activity monitor: the free OSS server does not provide a live per-client session dashboard or authenticated user list; its logs only report activity the server emits. For individual client connection status, check the RustDesk client itself.

## Verify and monitor connections

A green **Ready** status in a RustDesk client means it reached the ID/rendezvous service. It does not by itself mean a remote desktop session is active or that the relay carried that session. RustDesk tries a direct peer-to-peer connection when possible. If that works, `hbbr` may have no log entry for the session. If the direct connection fails and RustDesk falls back to your relay, `hbbr` logs the relay request; when both ends arrive, the log can show that the request was paired. A relay log entry without adding `/r` is normal: it means the client needed relay fallback. See RustDesk's [self-hosted connection flow](https://rustdesk.com/docs/en/self-host/) and [force-relay FAQ](https://github.com/rustdesk/rustdesk/wiki/FAQ#force-relay).

To watch relay activity while starting a connection:

```bash
sudo journalctl -u rustdesk-hbbr -f
```

In another terminal, watch ID/rendezvous activity:

```bash
sudo journalctl -u rustdesk-hbbs -f
```

Or view both services together:

```bash
sudo journalctl -u rustdesk-hbbs -u rustdesk-hbbr --since '15 minutes ago' --no-pager
```

The dashboard's **Recent server logs** panel shows the same systemd logs and refreshes with the dashboard. For a test that specifically exercises the relay, connect to a second RustDesk device and append `/r` to its ID (for example `123456789/r`); RustDesk documents this as forcing relay. Remove the suffix for normal use. To verify access from outside your home, test with one device on a mobile hotspot rather than relying only on two devices on the same LAN.

To confirm automatic startup is enabled after installation, run `sudo systemctl is-enabled rustdesk-hbbs rustdesk-hbbr rustdesk-dashboard`; all three should report `enabled`. `sudo systemctl status rustdesk-hbbs rustdesk-hbbr rustdesk-dashboard` shows whether they are running now.

The data and keys remain under `/opt/rustdesk-server/data` when containers are restarted or updated. `sudo rustdeskctl backup` creates a root-readable archive under `/root`; dashboard backups are stored under `/var/backups/rustdesk`. Keep backups secure because they include the private server key. Losing the private key means clients need the new public key.

## Troubleshooting

- **Not ready:** Check that both `hbbs` and `hbbr` are active (`sudo rustdeskctl status`), then check DNS/public IP, router port forwards, host firewall, and logs. Confirm that TCP 21115–21117 and UDP 21116 reach the board.
- **Works on LAN, not outside:** Check router forwarding and CGNAT. A WAN address in `100.64.0.0/10`, RFC1918 ranges, or a WAN address different from what public IP lookup reports often indicates upstream NAT.
- **ID works but relay fails:** Check TCP 21117 forwarding and confirm the relay hostname/IP configured in the dashboard is correct and reachable. Look for an `hbbr` relay request in the logs while testing.
- **Client says Ready but no relay log appears:** The connection may be direct peer-to-peer, so `hbbr` was not needed. Force a relay test with `/r` appended to the target ID.
- **Can't open the dashboard:** Confirm `rustdesk-dashboard` is active, use the board's current LAN IP on port 8443, and allow 8443/TCP from your LAN in the host firewall. Do not router-forward this management port.
- **Dashboard won't start:** Check `sudo journalctl -u rustdesk-dashboard -n 100 --no-pager`; it may identify a missing file, Python dependency, or systemd configuration issue.
- **Forgot the dashboard password:** Run `sudo grep '^DASHBOARD_PASSWORD=' /etc/rustdesk-dashboard/dashboard.env` on the board.
- **Image/architecture error:** Check `dpkg --print-architecture`. The expected values are `armhf` (Orange Pi PC 32-bit) or `arm64` (NanoPi R4S 64-bit). Armbian images and board revisions can differ.
- **Services fail:** `sudo journalctl -u rustdesk-hbbs -u rustdesk-hbbr --no-pager`.

RustDesk typically tries a direct peer-to-peer connection first; relay traffic is used when a direct connection cannot be established. This server coordinates IDs and relays traffic, but it does not replace strong RustDesk access passwords and normal device security.

## References

- [RustDesk Server OSS overview](https://rustdesk.com/docs/en/self-host/rustdesk-server-oss/)
- [Official Docker deployment and ports](https://rustdesk.com/docs/en/self-host/rustdesk-server-oss/docker/)
- [RustDesk Server OSS installation](https://rustdesk.com/docs/en/self-host/rustdesk-server-oss/install/)
- [RustDesk client configuration and import/export](https://rustdesk.com/docs/en/self-host/client-configuration/)
