#!/usr/bin/env python3
"""Authenticated LAN dashboard for a RustDesk Server OSS host."""
from __future__ import annotations

import base64
import hmac
import json
import os
import re
import subprocess
import time
from pathlib import Path
from typing import Annotated

from fastapi import Depends, FastAPI, HTTPException, status
from fastapi.responses import FileResponse, HTMLResponse
from fastapi.security import HTTPBasic, HTTPBasicCredentials
from pydantic import BaseModel

DATA_DIR = Path('/opt/rustdesk-server/data')
SERVER_ENV = Path('/etc/rustdesk-server.env')
IMAGE = 'rustdesk/rustdesk-server:latest'
SERVICES = ('rustdesk-hbbs.service', 'rustdesk-hbbr.service')
PORTS = ((21115, 'tcp'), (21116, 'tcp'), (21116, 'udp'), (21117, 'tcp'))
security = HTTPBasic()
app = FastAPI(title='RustDesk Relay Manager', docs_url=None, redoc_url=None)


def run(args: list[str], timeout: int = 20) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout, check=False)
    except subprocess.TimeoutExpired as exc:
        raise HTTPException(504, f'Command timed out: {args[0]}') from exc


def authenticate(credentials: Annotated[HTTPBasicCredentials, Depends(security)]) -> str:
    expected_user = os.environ.get('DASHBOARD_USER', 'admin')
    expected_password = os.environ.get('DASHBOARD_PASSWORD', '')
    if not expected_password or not (
        hmac.compare_digest(credentials.username, expected_user)
        and hmac.compare_digest(credentials.password, expected_password)
    ):
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, 'Invalid dashboard login',
                            headers={'WWW-Authenticate': 'Basic'})
    return credentials.username


def logs(lines: int = 60) -> str:
    result = run(['journalctl', '-u', SERVICES[0], '-u', SERVICES[1], '-n', str(lines), '--no-pager', '-o', 'short-iso'])
    return result.stdout[-24000:] if result.returncode == 0 else result.stderr[-4000:]


def status_data() -> dict:
    services = {}
    for service in SERVICES:
        name = service.removesuffix('.service')
        active = run(['systemctl', 'is-active', service]).stdout.strip() or 'unknown'
        enabled = run(['systemctl', 'is-enabled', service]).stdout.strip() or 'unknown'
        services[name] = {'state': active, 'enabled_at_boot': enabled}
    listeners = []
    for port, proto in PORTS:
        flag = '-lnt' if proto == 'tcp' else '-lnu'
        listeners.append({'port': port, 'protocol': proto.upper(),
                          'listening': bool(run(['ss', '-H', flag, f'( sport = :{port} )']).stdout.strip())})
    key_path = DATA_DIR / 'id_ed25519.pub'
    containers = run(['docker', 'ps', '--filter', 'name=rustdesk-hbbs', '--filter', 'name=rustdesk-hbbr',
                       '--format', '{{.Names}}: {{.Status}}']).stdout.splitlines()
    disk = run(['df', '-h', str(DATA_DIR)]).stdout.splitlines()
    uptime = Path('/proc/uptime').read_text().split()[0]
    relay_host = ''
    if SERVER_ENV.is_file():
        for line in SERVER_ENV.read_text().splitlines():
            if line.startswith('RELAY_HOST='):
                relay_host = line.split('=', 1)[1]
    return {'services': services, 'listeners': listeners, 'containers': containers,
            'public_key': key_path.read_text().strip() if key_path.is_file() else '',
            'uptime_seconds': int(float(uptime)), 'disk': disk[-1].strip() if disk else 'unknown',
            'relay_host': relay_host}


class Action(BaseModel):
    action: str


class Config(BaseModel):
    relay_host: str


@app.get('/', response_class=HTMLResponse)
def home() -> str:
    return PAGE


@app.get('/api/status')
def get_status(_: Annotated[str, Depends(authenticate)]) -> dict:
    return status_data()


@app.get('/api/logs')
def get_logs(_: Annotated[str, Depends(authenticate)], lines: int = 60) -> dict:
    return {'logs': logs(max(1, min(lines, 200)))}


@app.get('/api/key')
def download_public_key(_: Annotated[str, Depends(authenticate)]) -> FileResponse:
    key_path = DATA_DIR / 'id_ed25519.pub'
    if not key_path.is_file():
        raise HTTPException(404, 'RustDesk public key has not been generated yet.')
    return FileResponse(key_path, filename='id_ed25519.pub', media_type='text/plain')


@app.get('/api/client-config')
def get_client_config(_: Annotated[str, Depends(authenticate)]) -> dict:
    settings = status_data()
    if not settings['relay_host']:
        raise HTTPException(409, 'Set the ID/relay server address first.')
    if not settings['public_key']:
        raise HTTPException(409, 'RustDesk public key has not been generated yet.')
    # RustDesk's client export format is reversed Base64 of compact JSON.
    payload = {
        'host': settings['relay_host'],
        'relay': '',
        'api': '',
        'key': settings['public_key'],
    }
    encoded = base64.b64encode(json.dumps(payload, separators=(',', ':'), ensure_ascii=False).encode('utf-8')).decode('ascii')
    return {'config': encoded[::-1]}


@app.get('/api/backup/latest')
def download_backup(_: Annotated[str, Depends(authenticate)]) -> FileResponse:
    archives = sorted(Path('/var/backups/rustdesk').glob('rustdesk-server-backup-*.tar.gz'))
    if not archives:
        raise HTTPException(404, 'No backup exists yet. Create one first.')
    return FileResponse(archives[-1], filename=archives[-1].name, media_type='application/gzip')


@app.post('/api/config')
def update_config(body: Config, _: Annotated[str, Depends(authenticate)]) -> dict:
    host = body.relay_host.strip()
    if not re.fullmatch(r'[A-Za-z0-9.:-]{1,253}', host):
        raise HTTPException(400, 'Enter a hostname or IP address without a scheme or port.')
    SERVER_ENV.write_text(f'RELAY_HOST={host}\n', encoding='utf-8')
    os.chmod(SERVER_ENV, 0o600)
    result = run(['systemctl', 'restart', SERVICES[0]], timeout=60)
    if result.returncode:
        raise HTTPException(500, result.stderr[-2000:] or 'Saved setting, but hbbs restart failed')
    return {'ok': True, 'message': f'ID server now advertises {host}:21117.'}


@app.post('/api/action')
def do_action(body: Action, _: Annotated[str, Depends(authenticate)]) -> dict:
    commands = {
        'start': ['systemctl', 'start', *SERVICES],
        'stop': ['systemctl', 'stop', *SERVICES],
        'restart': ['systemctl', 'restart', *SERVICES],
        'restart-hbbs': ['systemctl', 'restart', SERVICES[0]],
        'restart-hbbr': ['systemctl', 'restart', SERVICES[1]],
    }
    if body.action == 'update':
        pulled = run(['docker', 'pull', IMAGE], timeout=600)
        if pulled.returncode:
            raise HTTPException(500, pulled.stderr[-2000:] or 'Image pull failed')
        commands['update'] = ['systemctl', 'restart', SERVICES[1], SERVICES[0]]
    elif body.action == 'backup':
        archive = f"/var/backups/rustdesk/rustdesk-server-backup-{time.strftime('%Y%m%d-%H%M%S')}.tar.gz"
        result = run(['tar', '-czf', archive, '-C', '/opt/rustdesk-server', 'data'], timeout=120)
        if result.returncode:
            raise HTTPException(500, result.stderr[-2000:] or 'Backup failed')
        os.chmod(archive, 0o600)
        return {'ok': True, 'message': f'Backup created at {archive}. It includes the private key; keep it secure.'}
    args = commands.get(body.action)
    if args is None:
        raise HTTPException(400, 'Unknown action')
    result = run(args, timeout=60)
    if result.returncode:
        raise HTTPException(500, result.stderr[-2000:] or f'{body.action} failed')
    return {'ok': True, 'message': f'{body.action.capitalize()} command completed.'}


PAGE = r'''<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>RustDesk Relay Manager</title><style>
:root{color-scheme:dark;--bg:#10151d;--panel:#1a2330;--line:#2c3949;--text:#eef3f8;--muted:#a9b5c3;--accent:#69c3ff;--green:#63d6a0;--red:#ff8585}*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:15px system-ui,Segoe UI,sans-serif}main{max-width:1050px;margin:32px auto;padding:0 18px}header,.row,.actions{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}h1{font-size:25px;margin:0}h2{font-size:17px;margin:0 0 14px}.muted{color:var(--muted)}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(230px,1fr));gap:14px;margin:18px 0}.card{background:var(--panel);border:1px solid var(--line);border-radius:12px;padding:18px}.service{font-size:17px;font-weight:650}.ok{color:var(--green)}.bad{color:var(--red)}button{border:1px solid var(--line);border-radius:8px;background:#253448;color:var(--text);padding:10px 13px;font:inherit;cursor:pointer}button:hover{border-color:var(--accent)}button.danger{background:#462b32}pre{white-space:pre-wrap;overflow-wrap:anywhere;max-height:420px;overflow:auto;background:#0b0f14;border:1px solid var(--line);border-radius:8px;padding:14px;font:12px ui-monospace,monospace}.key{overflow-wrap:anywhere;font:13px ui-monospace,monospace}#message{min-height:24px;color:var(--accent)}.warn{border-left:3px solid #e6b85c;padding-left:12px;color:var(--muted)}
</style></head><body><main><header><div><h1>RustDesk Relay Manager</h1><div class="muted">LAN server controls · <span id="updated">Loading…</span></div></div><button onclick="refresh()">Refresh</button></header>
<div id="message" role="status"></div><section class="grid" id="services"></section><section class="card"><div class="row"><h2>Server controls</h2><span class="muted">Actions take effect immediately</span></div><div class="actions"><button onclick="act('start')">Start all</button><button onclick="act('restart')">Restart all</button><button onclick="act('restart-hbbs')">Restart ID service</button><button onclick="act('restart-hbbr')">Restart relay</button><button class="danger" onclick="act('stop')">Stop all</button><button onclick="act('update')">Update server</button><button onclick="act('backup')">Create backup</button></div></section>
<section class="grid"><div class="card"><h2>Network listeners</h2><div id="ports" class="muted">Loading…</div></div><div class="card"><h2>Runtime / storage</h2><div id="runtime" class="muted">Loading…</div></div></section><section class="card"><h2>Client public key</h2><div id="key" class="key muted">Loading…</div></section>
<section class="card" style="margin-top:14px"><h2>Relay address configuration</h2><p class="muted">The ID server passes this relay address to clients. Saving restarts the ID service.</p><div class="row"><input id="relayHost" autocomplete="off" placeholder="remote.example.net" style="flex:1;min-width:220px;padding:10px;border-radius:8px;background:#0b0f14;border:1px solid var(--line);color:var(--text)"><button onclick="saveConfig()">Save and restart ID service</button></div></section>
<section class="card" style="margin-top:14px"><div class="row"><h2>Recent server logs</h2><button onclick="loadLogs()">Reload logs</button></div><pre id="logs">Loading…</pre></section><p class="warn">Do not forward this dashboard port to the internet. Backups contain the private server key. The OSS server does not report a live per-client session list.</p></main>
<script>let auth=sessionStorage.getItem('rdAuth')||'';async function req(path,opt={}){opt.headers={...(opt.headers||{}),...(auth?{Authorization:'Basic '+auth}:{})};if(opt.body)opt.headers['Content-Type']='application/json';let r=await fetch(path,opt);if(r.status===401){let u=prompt('Dashboard username','admin');if(u===null)throw Error('Login cancelled');let p=prompt('Dashboard password');if(p===null)throw Error('Login cancelled');auth=btoa(unescape(encodeURIComponent(u+':'+p)));sessionStorage.setItem('rdAuth',auth);opt.headers.Authorization='Basic '+auth;r=await fetch(path,opt)}if(!r.ok){let d=await r.json().catch(()=>({detail:r.statusText}));throw Error(d.detail||'Request failed')}return r.json()}function esc(s){return String(s).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]))}async function loadLogs(){try{document.querySelector('#logs').textContent=(await req('/api/logs')).logs||'(No logs returned)'}catch(e){document.querySelector('#logs').textContent=e.message}}async function refresh(){try{let d=await req('/api/status');document.querySelector('#services').innerHTML=Object.entries(d.services).map(([n,s])=>`<div class="card"><div class="service">${esc(n)}</div><p>State: <b class="${s.state==='active'?'ok':'bad'}">${esc(s.state)}</b></p><p>Starts at boot: <b class="${s.enabled_at_boot==='enabled'?'ok':'bad'}">${esc(s.enabled_at_boot)}</b></p></div>`).join('');document.querySelector('#ports').innerHTML=d.listeners.map(p=>`<div class="row"><span>${p.protocol} ${p.port}</span><b class="${p.listening?'ok':'bad'}">${p.listening?'Listening':'Not listening'}</b></div>`).join('');document.querySelector('#runtime').innerHTML=`Uptime: ${Math.floor(d.uptime_seconds/60)} min<br>Disk: ${esc(d.disk)}<br>Containers: ${d.containers.map(esc).join('<br>')||'none reported'}`;document.querySelector('#key').textContent=d.public_key||'Public key not found';document.querySelector('#relayHost').value=d.relay_host||'';document.querySelector('#updated').textContent='Updated '+new Date().toLocaleTimeString();await loadLogs()}catch(e){document.querySelector('#message').textContent=e.message}}async function saveConfig(){let relay_host=document.querySelector('#relayHost').value.trim();if(!relay_host)return;try{let d=await req('/api/config',{method:'POST',body:JSON.stringify({relay_host})});document.querySelector('#message').textContent=d.message;setTimeout(refresh,1500)}catch(e){document.querySelector('#message').textContent=e.message}}async function act(action){if(action==='stop'&&!confirm('Stop both services?'))return;if(action==='update'&&!confirm('Pull latest image and restart services now?'))return;if(action==='backup'&&!confirm('Create backup containing the private key?'))return;try{let d=await req('/api/action',{method:'POST',body:JSON.stringify({action})});document.querySelector('#message').textContent=d.message;setTimeout(refresh,1200)}catch(e){document.querySelector('#message').textContent=e.message}}refresh();setInterval(refresh,15000);</script></body></html>'''

PAGE = PAGE.replace('<section class="card"><h2>Client public key</h2><div id="key" class="key muted">Loading…</div></section>', '<section class="card"><h2>RustDesk client settings (OSS)</h2><p>ID server: <code id="clientId">Loading…</code></p><p>Relay server: <b>Leave blank</b></p><p>API server: <b>Leave blank</b></p><div class="row"><div><p>Key:</p><div id="key" class="key muted">Loading…</div></div><button onclick="downloadKey()">Download public key</button></div></section>')
PAGE = PAGE.replace('<p>API server: <b>Leave blank</b></p>', '<p>API server: <b>Leave blank</b></p><p>On each client, choose Settings → Network → Import Server Config, then paste this value and apply it.</p><div class="row"><button onclick="generateImportConfig()">Generate and copy import string</button></div><textarea id="importConfig" readonly rows="3" style="display:none;width:100%;margin-top:12px;padding:10px;border-radius:8px;background:#0b0f14;border:1px solid var(--line);color:var(--text);overflow-wrap:anywhere"></textarea>')
PAGE = PAGE.replace("async function refresh(){", "async function downloadKey(){try{await req('/api/status');let r=await fetch('/api/key',{headers:{Authorization:'Basic '+auth}});if(!r.ok)throw Error('Public key download failed');let a=document.createElement('a');a.href=URL.createObjectURL(await r.blob());a.download='id_ed25519.pub';a.click();URL.revokeObjectURL(a.href)}catch(e){document.querySelector('#message').textContent=e.message}}async function refresh(){")
PAGE = PAGE.replace("async function refresh(){", "async function generateImportConfig(){try{let d=await req('/api/client-config');let box=document.querySelector('#importConfig');box.value=d.config;box.style.display='block';try{await navigator.clipboard.writeText(d.config)}catch{box.focus();box.select();document.execCommand('copy')}document.querySelector('#message').textContent='RustDesk import string copied to clipboard. Paste it with Import Server Config in each client.'}catch(e){document.querySelector('#message').textContent=e.message}}async function refresh(){")
PAGE = PAGE.replace("document.querySelector('#key').textContent=d.public_key||'Public key not found';", "document.querySelector('#key').textContent=d.public_key||'Public key not found';document.querySelector('#clientId').textContent=d.relay_host||'Set the relay address below';")
