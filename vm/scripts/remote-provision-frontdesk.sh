#!/usr/bin/env bash
# remote-provision-frontdesk.sh — deploys the Front Desk half of the
# Master (Two Offices) CTF box onto an already-booted Ubuntu 24.04
# guest (run over SSH as ctfbuilder, with sudo). Native build: real
# Flask app via systemd, real cron, real openssh-server. No Docker
# anywhere. Public, so never hardcode the release secret here -- it
# must only ever arrive via the SSH session's own environment.
set -euo pipefail

: "${RELEASE_SECRET:?RELEASE_SECRET must be passed in (never hardcode it here -- this script is public)}"

CLERK_PASSWORD="Cl3rk-Front2024!"   # only ever disclosed via the flag 4 XXE read

echo "== Front Desk: packages & venv =="
sudo apt-get install -y -qq python3-venv >/dev/null 2>&1 || true
sudo python3 -m venv /opt/venv
sudo /opt/venv/bin/pip install -q --no-cache-dir flask==3.1.0 lxml==5.3.0 cryptography==43.0.3

sudo mkdir -p /opt/shared /opt/app /opt/frontdesk/secret /root/secret /opt/admin/bin

echo "== Front Desk: shared flag/crypto modules =="
sudo tee /opt/shared/generate_flags.py >/dev/null <<'EOF'
import hmac
import hashlib

BOX_ID = "master-two-offices"


def flag_for(secret: str, n: int) -> str:
    digest = hmac.new(secret.encode(), f"{BOX_ID}:{n}".encode(), hashlib.sha256).hexdigest()
    return f"HLC{{{digest[:10]}}}"


def fragment_for(secret: str, which: str) -> str:
    digest = hmac.new(secret.encode(), f"{BOX_ID}:fragment:{which}".encode(), hashlib.sha256).hexdigest()
    return digest[:20]
EOF

sudo tee /opt/shared/flagcrypto.py >/dev/null <<'EOF'
#!/usr/bin/env python3
"""
flagcrypto.py -- ships to players unchanged. scrypt for password-based
key derivation, AES-256-GCM for authenticated encryption.

File format (binary): b"HLCX1" + 16-byte salt + 12-byte nonce + ciphertext||tag

Usage:
    python3 flagcrypto.py encrypt <passphrase> <in-file> <out-file.enc>
    python3 flagcrypto.py decrypt <passphrase> <in-file.enc> <out-file|->
"""
import sys

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.scrypt import Scrypt

MAGIC = b"HLCX1"
SALT_LEN = 16
NONCE_LEN = 12
KEY_LEN = 32


def _derive_key(passphrase: str, salt: bytes) -> bytes:
    kdf = Scrypt(salt=salt, length=KEY_LEN, n=2**14, r=8, p=1)
    return kdf.derive(passphrase.encode("utf-8"))


def encrypt_bytes(passphrase: str, plaintext: bytes) -> bytes:
    import os
    salt = os.urandom(SALT_LEN)
    nonce = os.urandom(NONCE_LEN)
    key = _derive_key(passphrase, salt)
    ct = AESGCM(key).encrypt(nonce, plaintext, None)
    return MAGIC + salt + nonce + ct


def decrypt_bytes(passphrase: str, blob: bytes) -> bytes:
    if not blob.startswith(MAGIC):
        raise ValueError("Not a recognized flagcrypto file (bad magic).")
    rest = blob[len(MAGIC):]
    salt, nonce, ct = rest[:SALT_LEN], rest[SALT_LEN:SALT_LEN + NONCE_LEN], rest[SALT_LEN + NONCE_LEN:]
    key = _derive_key(passphrase, salt)
    return AESGCM(key).decrypt(nonce, ct, None)


if __name__ == "__main__":
    if len(sys.argv) != 5 or sys.argv[1] not in ("encrypt", "decrypt"):
        print(__doc__)
        sys.exit(1)
    mode, passphrase, infile, outfile = sys.argv[1:5]
    with open(infile, "rb") as f:
        data = f.read()
    result = encrypt_bytes(passphrase, data) if mode == "encrypt" else decrypt_bytes(passphrase, data)
    if outfile == "-":
        sys.stdout.buffer.write(result)
    else:
        with open(outfile, "wb") as f:
            f.write(result)
EOF

getflag() { /opt/venv/bin/python3 -c "import sys; sys.path.insert(0,'/opt/shared'); from generate_flags import flag_for; print(flag_for('$RELEASE_SECRET', $1))"; }
getfrag() { /opt/venv/bin/python3 -c "import sys; sys.path.insert(0,'/opt/shared'); from generate_flags import fragment_for; print(fragment_for('$RELEASE_SECRET', '$1'))"; }

echo "== Front Desk: app.py =="
sudo tee /opt/app/app.py >/dev/null <<'PYEOF'
"""
Front Desk -- the regional branch's public-facing workstation. Flask,
port 5000 (published). INTENTIONALLY VULNERABLE: XXE in the schedule
importer. This host also serves final.enc from the very start (teased
upfront) -- it can't be decrypted until you've rooted BOTH hosts in this
box and combined what each one gives you.
"""
import os
import sys

from flask import Flask, request, Response
from lxml import etree

sys.path.insert(0, "/opt/shared")
from generate_flags import flag_for  # noqa: E402

SECRET = os.environ["CTF_SECRET"]
app = Flask(__name__)


def flag(n):
    return flag_for(SECRET, n)


# Same Halcyon Dynamics house CSS as this box's Docker-hosted sibling
# (ctf-orchestrator/boxes-src/master-two-offices/docker/frontdesk/static/style.css),
# ported in verbatim. Served from its own route rather than Flask's
# static/ folder since this whole app is one file with no templates --
# a raw (non-f) string, so the CSS's own braces need no escaping.
STYLE_CSS = r"""
:root {
  --bg: #f3f4f6;
  --surface: #ffffff;
  --border: #d7dbe0;
  --text: #1f2733;
  --text-muted: #5b6472;
  --brand: #3b4f63;
  --brand-dark: #2a3847;
  --ok-bg: #e6f4ea; --ok-fg: #1e7a46;
  --warn-bg: #fdf3dc; --warn-fg: #8a6100;
  --err-bg: #fbe8e7; --err-fg: #a32f27;
  --radius: 6px;
}
* { box-sizing: border-box; }
body {
  margin: 0;
  background: var(--bg);
  color: var(--text);
  font-family: system-ui, -apple-system, "Segoe UI", Helvetica, Arial, sans-serif;
  font-size: 14px;
  line-height: 1.55;
}
a { color: var(--brand); text-decoration: none; }
a:hover { text-decoration: underline; }
header.site-header { background: var(--brand); color: #fff; padding: 14px 24px; }
header.site-header .header-inner { max-width: 880px; margin: 0 auto; display: flex; align-items: center; gap: 10px; }
header.site-header .brand { font-weight: 700; font-size: 16px; color: #fff; letter-spacing: 0.2px; }
header.site-header .brand::before {
  content: ""; display: inline-block; width: 18px; height: 18px; margin-right: 8px;
  border-radius: 4px; background: linear-gradient(135deg, #ffffff88, #ffffff22); vertical-align: -3px;
}
header.site-header .tag { font-size: 12px; color: #d8e1ea; margin-left: auto; }
main { max-width: 880px; margin: 32px auto; padding: 0 24px; }
h1 { font-size: 22px; margin: 0 0 6px; }
h2 { font-size: 15px; margin: 24px 0 8px; }
.meta { color: var(--text-muted); margin: 0 0 18px; }
.card { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); padding: 16px 20px; margin-bottom: 16px; }
table.ops-table { width: 100%; border-collapse: collapse; background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); overflow: hidden; }
table.ops-table th, table.ops-table td { text-align: left; padding: 10px 14px; border-bottom: 1px solid var(--border); font-size: 13px; }
table.ops-table th { color: var(--text-muted); font-weight: 600; background: #eef0f3; }
table.ops-table tr:last-child td { border-bottom: none; }
.pill { display: inline-block; padding: 2px 10px; border-radius: 999px; font-size: 12px; font-weight: 600; }
.pill-ok { background: var(--ok-bg); color: var(--ok-fg); }
.pill-warn { background: var(--warn-bg); color: var(--warn-fg); }
.pill-err { background: var(--err-bg); color: var(--err-fg); }
code { background: #eceff2; border-radius: 4px; padding: 2px 6px; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12.5px; }
pre { background: #eceff2; border: 1px solid var(--border); border-radius: var(--radius); padding: 12px 14px; overflow-x: auto; white-space: pre-wrap; word-break: break-word; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12.5px; }
ul.file-list, ul.link-list { list-style: none; margin: 0; padding: 0; }
ul.file-list li, ul.link-list li { display: flex; justify-content: space-between; align-items: center; padding: 10px 0; border-bottom: 1px solid var(--border); }
ul.file-list li:last-child, ul.link-list li:last-child { border-bottom: none; }
.desc { color: var(--text-muted); font-size: 13px; }

/* Front Desk kiosk flourishes */
.kiosk-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 14px; margin-top: 16px; }
.kiosk-btn {
  display: block; background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius);
  padding: 18px 20px; text-align: left; transition: border-color .15s, box-shadow .15s;
}
.kiosk-btn:hover { border-color: var(--brand); box-shadow: 0 1px 6px rgba(0,0,0,0.06); text-decoration: none; }
.kiosk-btn .kiosk-btn-title { display: block; font-size: 15px; font-weight: 600; color: var(--text); margin-bottom: 4px; }
.kiosk-btn .kiosk-btn-desc { display: block; font-size: 12.5px; color: var(--text-muted); }
.visitor-note { background: var(--ok-bg); color: var(--ok-fg); border-radius: var(--radius); padding: 10px 14px; font-size: 13px; margin-top: 18px; }
form.staff-form label { display: block; font-size: 13px; color: var(--text-muted); margin: 10px 0 4px; }
form.staff-form input { width: 100%; max-width: 280px; padding: 8px 10px; border: 1px solid var(--border); border-radius: 4px; font-size: 14px; }
form.staff-form button {
  margin-top: 14px; background: var(--brand); color: #fff; border: none; border-radius: 4px;
  padding: 9px 18px; font-size: 14px; cursor: pointer;
}
form.staff-form button:hover { background: var(--brand-dark); }
"""

BASE_HEAD = '<meta charset="utf-8"><link rel="stylesheet" href="/style.css">'
HEADER = ('<header class="site-header"><div class="header-inner">'
          '<span class="brand">Halcyon Dynamics</span>'
          '<span class="tag">Regional Branch — Front Desk</span></div></header>')


@app.route("/style.css")
def style_css():
    return Response(STYLE_CSS, mimetype="text/css")


@app.route("/")
def index():
    return f"""<!DOCTYPE html><html><head>{BASE_HEAD}<title>Front Desk — Halcyon Dynamics</title></head><body>
    {HEADER}
    <main>
    <!-- {flag(1)} -->
    <h1>Halcyon Regional Branch — Front Desk</h1>
    <p class="meta">Everything your branch needs, in one portal.</p>
    <div class="kiosk-grid">
      <a class="kiosk-btn" href="/login"><span class="kiosk-btn-title">Staff Login</span><span class="kiosk-btn-desc">Branch staff portal access.</span></a>
      <a class="kiosk-btn" href="/import-schedule"><span class="kiosk-btn-title">Import Shipment Schedule</span><span class="kiosk-btn-desc">Upload a schedule as XML.</span></a>
      <a class="kiosk-btn" href="/final.enc"><span class="kiosk-btn-title">final.enc</span><span class="kiosk-btn-desc">The last piece of this case file — available from day one.</span></a>
    </div>
    <p class="visitor-note">You'll need more than this page to open final.enc.</p>
    </main>
    </body></html>"""


@app.route("/login", methods=["GET", "POST"])
def login():
    error = ""
    if request.method == "POST":
        u = request.form.get("username", "")
        p = request.form.get("password", "")
        if u == "branch_staff" and p == "branch2024":
            return f"""<!DOCTYPE html><html><head>{BASE_HEAD}<title>Staff Login — Halcyon Dynamics</title></head><body>
            {HEADER}
            <main><h2>Welcome back.</h2><p class="visitor-note">{flag(2)}</p></main></body></html>"""
        error = "Invalid credentials."
    error_html = f'<p class="pill pill-err">{error}</p>' if error else ""
    return f"""<!DOCTYPE html><html><head>{BASE_HEAD}<title>Staff Login — Halcyon Dynamics</title></head><body>
    {HEADER}
    <main>
    <h2>Staff Login</h2>
    {error_html}
    <form class="staff-form" method="post">
      <label for="username">Username</label>
      <input id="username" name="username"><br>
      <label for="password">Password</label>
      <input id="password" name="password" type="password"><br>
      <button type="submit">Log in</button>
    </form>
    </main></body></html>"""


@app.route("/import-schedule", methods=["GET", "POST"])
def import_schedule():
    if request.method == "GET":
        return f"""<!DOCTYPE html><html><head>{BASE_HEAD}<title>Import Shipment Schedule — Halcyon Dynamics</title></head><body>
        {HEADER}
        <main>
        <h2>Import Shipment Schedule (XML)</h2>
        <p class="meta">POST raw XML as the request body, Content-Type: application/xml.</p>
        <pre>Example: &lt;schedule&gt;&lt;name&gt;Week 12&lt;/name&gt;&lt;/schedule&gt;</pre>
        </main></body></html>"""
    parser = etree.XMLParser(resolve_entities=True, no_network=False, load_dtd=True)
    try:
        tree = etree.fromstring(request.data, parser)
        name = tree.findtext("name") or "(no name field)"
        return Response(f"Schedule imported: {name}\n", mimetype="text/plain")
    except Exception as e:
        return Response(f"Import failed: {e}\n", status=400, mimetype="text/plain")


@app.route("/admin")
def admin_decoy():
    return Response("Not implemented yet. Ticket IT-2290.\n", status=501)


@app.route("/final.enc")
def final_enc():
    try:
        with open("/opt/frontdesk/final.enc", "rb") as f:
            return Response(f.read(), mimetype="application/octet-stream")
    except Exception as e:
        return Response(f"not ready: {e}", status=404)


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000)
PYEOF

echo "== Front Desk: svc account (runs the app -- the XXE alone must NOT hand over root) =="
if ! id svc >/dev/null 2>&1; then
  sudo useradd -m -s /usr/sbin/nologin svc
fi

echo "== Front Desk: systemd service (runs as svc, not root) =="
sudo tee /etc/systemd/system/frontdesk-app.service >/dev/null <<EOF
[Unit]
Description=Front Desk Flask app
After=network.target

[Service]
User=svc
Environment=CTF_SECRET=$RELEASE_SECRET
ExecStart=/opt/venv/bin/python3 /opt/app/app.py
WorkingDirectory=/opt/app
Restart=always

[Install]
WantedBy=multi-user.target
EOF
# Unit files default to world-readable (644); lock this one down since
# it carries CTF_SECRET in plaintext and svc (unprivileged, running
# this same XXE-vulnerable app) must not be able to read it back off
# disk either.
sudo chmod 640 /etc/systemd/system/frontdesk-app.service
sudo systemctl daemon-reload
sudo systemctl enable --now frontdesk-app.service

echo "== Front Desk: XXE targets =="
getflag 3 | sudo tee /opt/frontdesk/secret/flag3.txt >/dev/null
sudo tee /opt/frontdesk/secret/creds.txt >/dev/null <<EOF
# leftover from provisioning -- clerk's SSH password, never rotated
clerk:$CLERK_PASSWORD
EOF
sudo tee /opt/frontdesk/secret/old_backup.txt >/dev/null <<'EOF'
rotated after the migration, don't bother -- these work nowhere:
branch_admin:Adm1n-Legacy-99
EOF
sudo chmod 644 /opt/frontdesk/secret/flag3.txt /opt/frontdesk/secret/creds.txt /opt/frontdesk/secret/old_backup.txt

echo "== Front Desk: clerk account =="
if ! id clerk >/dev/null 2>&1; then
  sudo useradd -m -s /bin/bash clerk
fi
echo "clerk:$CLERK_PASSWORD" | sudo chpasswd
getflag 4 | sudo tee /home/clerk/flag4.txt >/dev/null
sudo chown clerk:clerk /home/clerk/flag4.txt
sudo chmod 600 /home/clerk/flag4.txt

sudo tee /etc/ssh/sshd_config.d/90-clerk-password-auth.conf >/dev/null <<'EOF'
Match User clerk
    PasswordAuthentication yes
EOF

echo "== Front Desk: PATH-hijack cron privesc =="
sudo chmod 1777 /opt/admin/bin
sudo tee /opt/admin/daily_report.sh >/dev/null <<'EOF'
#!/bin/bash
# Daily branch report helper (auto-generated, don't edit by hand).
backup-helper
EOF
sudo chmod 755 /opt/admin/daily_report.sh
sudo chown root:root /opt/admin/daily_report.sh

sudo tee /etc/cron.d/daily-report >/dev/null <<'EOF'
SHELL=/bin/bash
PATH=/opt/admin/bin:/usr/bin:/bin
* * * * * root /opt/admin/daily_report.sh >> /var/log/daily-report.log 2>&1
EOF
sudo chmod 644 /etc/cron.d/daily-report
sudo touch /var/log/daily-report.log
sudo chmod 644 /var/log/daily-report.log
sudo systemctl restart cron

echo "== Front Desk: root's own secrets (reachable only via the cron privesc) =="
F5=$(getflag 5)
FRAG_A=$(getfrag A)
echo "$F5" | sudo tee /root/secret/flag5.txt >/dev/null
echo "$FRAG_A" | sudo tee /root/secret/fragmentA.txt >/dev/null
sudo tee /root/secret/backoffice_notes.txt >/dev/null <<'EOF'
Reminder to self: the back-office workstation ("backoffice" on this
branch's internal network) isn't reachable from outside this office at
all -- that's intentional. If you're reading this from a shell on THIS
box, you can reach it directly though. It runs its own internal tools
API; nothing about its credentials is written down here on purpose.
EOF
sudo chmod 600 /root/secret/flag5.txt /root/secret/fragmentA.txt /root/secret/backoffice_notes.txt

echo "== Front Desk: final.enc (both fragments derivable from the secret alone) =="
FRAG_B=$(getfrag B)
F10=$(getflag 10)
echo -n "$F10" > /tmp/flag10_plain.txt
/opt/venv/bin/python3 /opt/shared/flagcrypto.py encrypt "${FRAG_A}${FRAG_B}" /tmp/flag10_plain.txt /tmp/final.enc
rm -f /tmp/flag10_plain.txt
sudo mv /tmp/final.enc /opt/frontdesk/final.enc
sudo chmod 644 /opt/frontdesk/final.enc

echo "== Front Desk: /etc/hosts entry for the internal link =="
if ! grep -q '^10\.10\.10\.2 backoffice' /etc/hosts; then
  echo "10.10.10.2 backoffice" | sudo tee -a /etc/hosts >/dev/null
fi

echo "== Front Desk: restart sshd (clean, no orphaned listeners) =="
sudo pkill -9 -f 'sshd: /usr/sbin/sshd -D \[listener\]' 2>/dev/null || true
sleep 1
sudo systemctl restart ssh

echo "[remote-provision-frontdesk] Front Desk ready."
