#!/usr/bin/env bash
# Messege Api - one-command installer for a fresh Ubuntu VM (Oracle Cloud Always Free, or any Ubuntu 22.04/24.04 server).
#
#   sudo bash oracle-setup.sh                      -> site on http://YOUR-IP
#   sudo bash oracle-setup.sh name.duckdns.org     -> site on https://name.duckdns.org (free HTTPS)
#
# Safe to run again: re-running UPDATES the app and keeps your accounts, WhatsApp links and settings.
set -Eeuo pipefail
STEP="starting"
trap 'echo; echo "!! Failed during: $STEP"; echo "!! Copy the last 15 lines above and send them to whoever is helping you."; exit 1' ERR

[ "$(id -u)" -eq 0 ] || { echo "Please run with sudo:  sudo bash $0 [your-domain]"; exit 1; }
DOMAIN="${1:-}"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # the folder holding server.js + package.json next to this script
APP=/opt/messege
DATA=/var/lib/messege
ENVF=/etc/messege.env
export DEBIAN_FRONTEND=noninteractive

STEP="installing base packages"; echo "==> $STEP"
apt-get update -y
apt-get install -y curl ca-certificates gnupg rsync openssl iptables

STEP="installing Node.js 20"; echo "==> $STEP"
need_node=1
if command -v node >/dev/null 2>&1; then [ "$(node -p 'process.versions.node.split(".")[0]')" -ge 20 ] && need_node=0; fi
if [ "$need_node" = 1 ]; then curl -fsSL https://deb.nodesource.com/setup_20.x | bash -; apt-get install -y nodejs; fi
NODE_BIN="$(command -v node)"; echo "Node $(node -v)"

STEP="copying the app"; echo "==> $STEP"
id messege >/dev/null 2>&1 || useradd --system --home-dir "$APP" --shell /usr/sbin/nologin messege
mkdir -p "$APP" "$DATA"
[ -f "$SRC/server.js" ] && [ -f "$SRC/package.json" ] || { echo "server.js and package.json must be in the same folder as this script."; exit 1; }
rsync -a --delete --exclude data --exclude node_modules --exclude .git --exclude "*.sh" --exclude "*.txt" --exclude "*.zip" --exclude .env "$SRC"/ "$APP"/
chown -R messege:messege "$APP" "$DATA"
chmod 700 "$DATA"

STEP="installing the WhatsApp library (npm install)"; echo "==> $STEP"
( cd "$APP" && sudo -u messege env HOME="$APP" npm install --omit=dev --no-audit --no-fund )

STEP="writing settings"; echo "==> $STEP"
if [ ! -f "$ENVF" ]; then
  echo; echo "Create the admin login (you will use it to sign in at /login)."
  while :; do read -rp "Admin email: " AE; [[ "$AE" == *@*.* ]] && break; echo "  that doesn't look like an email, try again"; done
  while :; do read -rsp "Admin password (8+ characters, avoid quotes and backslashes): " AP; echo
    [ "${#AP}" -ge 8 ] && [[ "$AP" != *\"* && "$AP" != *\'* && "$AP" != *\\* ]] && break; echo "  too short, or contains a quote/backslash"; done
  umask 077
  {
    echo "ADMIN_EMAIL=$AE"
    echo "ADMIN_PASSWORD=$AP"
    echo "SESSION_SECRET=$(openssl rand -hex 32)"
    echo "DATA_DIR=$DATA"
    echo "PORT=3000"
    echo "# Approve new sign-ups automatically while no email provider works. Delete this line once BREVO_API_KEY works."
    echo "SIGNUP_WITHOUT_EMAIL=true"
    echo "#BREVO_API_KEY="
    echo "#EMAIL_FROM=Messege Api <sender-you-verified@example.com>"
  } > "$ENVF"
  umask 022
  chmod 600 "$ENVF"
else
  echo "Keeping your existing settings in $ENVF"
fi
# PUBLIC_URL follows the domain you pass (re-written on every run so it can be changed)
sed -i '/^PUBLIC_URL=/d' "$ENVF"
if [ -n "$DOMAIN" ]; then echo "PUBLIC_URL=https://$DOMAIN" >> "$ENVF"; fi

STEP="creating the background service"; echo "==> $STEP"
cat > /etc/systemd/system/messege.service <<EOF
[Unit]
Description=Messege Api
After=network-online.target
Wants=network-online.target

[Service]
User=messege
WorkingDirectory=$APP
EnvironmentFile=$ENVF
ExecStart=$NODE_BIN server.js
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=$DATA

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable messege >/dev/null 2>&1
systemctl restart messege

STEP="installing the web server (Caddy) for ports 80/443"; echo "==> $STEP"
if ! command -v caddy >/dev/null 2>&1; then
  if ! apt-get install -y caddy >/dev/null 2>&1; then
    apt-get install -y debian-keyring debian-archive-keyring apt-transport-https
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -y; apt-get install -y caddy
  fi
fi
if [ -n "$DOMAIN" ]; then
  printf '%s {\n\tencode gzip\n\treverse_proxy 127.0.0.1:3000\n}\n' "$DOMAIN" > /etc/caddy/Caddyfile
else
  printf ':80 {\n\tencode gzip\n\treverse_proxy 127.0.0.1:3000\n}\n' > /etc/caddy/Caddyfile
fi
systemctl enable caddy >/dev/null 2>&1
systemctl restart caddy

STEP="opening the VM firewall (ports 80 and 443)"; echo "==> $STEP"
for p in 80 443; do iptables -C INPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p tcp --dport "$p" -j ACCEPT; done
apt-get install -y iptables-persistent >/dev/null 2>&1 || true
netfilter-persistent save >/dev/null 2>&1 || true

STEP="checking the site is up"; echo "==> $STEP"
ok=0; for i in $(seq 1 30); do curl -fsS http://127.0.0.1:3000/healthz >/dev/null 2>&1 && { ok=1; break; }; sleep 1; done
[ "$ok" = 1 ] || { echo "The app did not start. Last log lines:"; journalctl -u messege -n 25 --no-pager; exit 1; }

IP="$(curl -fsS -m 6 https://api.ipify.org 2>/dev/null || echo YOUR-VM-IP)"
echo
echo "=========================================================="
echo " Messege Api is running."
if [ -n "$DOMAIN" ]; then echo " Open:  https://$DOMAIN      (first visit can take ~1 minute while the free HTTPS certificate is issued)"
else echo " Open:  http://$IP"; fi
echo " Sign in at /login with the admin email + password you just chose."
echo
echo " Still can't open it from your browser? Do step 3 of START-HERE.txt (open ports 80 and 443 in the Oracle console)."
echo " Logs:    sudo journalctl -u messege -f"
echo " Restart: sudo systemctl restart messege"
echo " Update:  upload the new folder and run this same command again."
echo " Backup:  sudo tar czf ~/messege-backup.tgz $DATA $ENVF"
echo "=========================================================="
