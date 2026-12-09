#!/usr/bin/env bash
# pickle-web install.sh — assumes Ubuntu, curl|bash compatible, idempotent on re-run.
#   curl -fsSL https://raw.githubusercontent.com/<org>/pickle-web/main/install.sh | bash
#   GOOGLE_EMAIL=me@gmail.com bash install.sh   # override default user@gmail.com
# Safe to re-run after a mid-script failure; existing state is kept (create-if-missing).
set -euo pipefail

CONFIG_DIR="${CONFIG_DIR:-$HOME/.config/pickle-web}"
DATA_DIR="${DATA_DIR:-$HOME/pickle-web-workspace/files}"
SYSTEMD_DIR="$HOME/.config/systemd/user"
PICKLE_USER="${PICKLE_USER:-pickle}"
GOOGLE_EMAIL="${GOOGLE_EMAIL:-user@gmail.com}"
QUANTUM_VER="${QUANTUM_VER:-v2.0.2-stable}"
OAUTH2_PROXY_VER="${OAUTH2_PROXY_VER:-v7.6.0}"

WEB_PORT="${WEB_PORT:-18080}"
WEBDAV_PORT="${WEBDAV_PORT:-18081}"
FILES_PORT="${FILES_PORT:-18082}"
OAUTH2_PORT="${OAUTH2_PORT:-18083}"

log() { echo "[pickle-web] $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

mkdir -p "$CONFIG_DIR"/{caddy,rclone,oauth2-proxy,filebrowser,webpy,tailscale,systemd} \
         "$DATA_DIR"/{chats/archive,attachments,outbox/web_to_mobile,inbox/mobile_to_web/processed,outbox/web_to_mobile/processed} \
         "$SYSTEMD_DIR"

# ---- 0. ports.env (single source of truth, create-if-missing) ----
PORTS_ENV="$CONFIG_DIR/ports.env"
if [[ ! -f "$PORTS_ENV" ]]; then
  cat >"$PORTS_ENV" <<EOF
WEB_PORT=$WEB_PORT
WEBDAV_PORT=$WEBDAV_PORT
FILES_PORT=$FILES_PORT
OAUTH2_PORT=$OAUTH2_PORT
EOF
  log "wrote $PORTS_ENV"
else
  # shellcheck disable=SC1090
  source "$PORTS_ENV"
  WEB_PORT="${WEB_PORT:-18080}"; WEBDAV_PORT="${WEBDAV_PORT:-18081}"
  FILES_PORT="${FILES_PORT:-18082}"; OAUTH2_PORT="${OAUTH2_PORT:-18083}"
  log "keep existing $PORTS_ENV"
fi

# ---- 1. apt packages (idempotent: install only if missing) ----
if have sudo; then SUDO="sudo"; else SUDO=""; fi
if ! have curl; then $SUDO apt-get update && $SUDO apt-get install -y curl; fi
if ! have htpasswd; then $SUDO apt-get install -y apache2-utils; fi
if ! have uuidgen; then $SUDO apt-get install -y uuid-runtime || true; fi
if ! have python3; then $SUDO apt-get install -y python3; fi
if ! have rclone; then $SUDO apt-get install -y rclone; fi

# caddy (official repo, only if missing)
if ! have caddy; then
  $SUDO apt-get install -y debian-keyring debian-archive-keyring apt-transport-https
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | $SUDO gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | $SUDO tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null
  $SUDO apt-get update && $SUDO apt-get install -y caddy
else log "skip caddy (exists)"; fi

# tailscale (only if missing)
if ! have tailscale; then
  curl -fsSL https://tailscale.com/install.sh | sh
else log "skip tailscale (exists)"; fi

# ---- 2. Binaries: Quantum + oauth2-proxy (pinned versions, only if missing) ----
ARCH="$(uname -m)"; case "$ARCH" in x86_64) GOARCH=amd64;; aarch64|arm64) GOARCH=arm64;; *) GOARCH=amd64;; esac
if ! have filebrowser; then
  TMP="$(mktemp -d)"
  curl -fsSL "https://github.com/gtsteffaniak/filebrowser/releases/download/${QUANTUM_VER}/filebrowser_${QUANTUM_VER#v}_linux_${GOARCH}.tar.gz" -o "$TMP/fb.tgz" \
    || curl -fsSL "https://github.com/gtsteffaniak/filebrowser/releases/download/${QUANTUM_VER}/filebrowser-linux-${GOARCH}.tar.gz" -o "$TMP/fb.tgz"
  tar xzf "$TMP/fb.tgz" -C "$TMP" && $SUDO install -m 0755 "$TMP"/filebrowser /usr/local/bin/filebrowser
  rm -rf "$TMP"; log "installed filebrowser $QUANTUM_VER"
else log "skip filebrowser (exists)"; fi

if ! have oauth2-proxy; then
  TMP="$(mktemp -d)"
  curl -fsSL "https://github.com/oauth2-proxy/oauth2-proxy/releases/download/${OAUTH2_PROXY_VER}/oauth2-proxy-${OAUTH2_PROXY_VER}.linux-${GOARCH}.tar.gz" -o "$TMP/o2.tgz"
  tar xzf "$TMP/o2.tgz" -C "$TMP" && $SUDO install -m 0755 "$TMP"/oauth2-proxy-*/oauth2-proxy /usr/local/bin/oauth2-proxy
  rm -rf "$TMP"; log "installed oauth2-proxy $OAUTH2_PROXY_VER"
else log "skip oauth2-proxy (exists)"; fi

# ---- 3. rclone access user 'pickle' (create-if-missing, password = fresh uuid) ----
HTPASSWD="$CONFIG_DIR/rclone/htpasswd"
PWFILE="$CONFIG_DIR/rclone/.pickle_password"
UUID_NEW="$(cat /proc/sys/kernel/random/uuid)"
if [[ ! -f "$HTPASSWD" ]] || ! grep -q "^${PICKLE_USER}:" "$HTPASSWD" 2>/dev/null; then
  touch "$HTPASSWD"; chmod 600 "$HTPASSWD"
  htpasswd -B -b "$HTPASSWD" "$PICKLE_USER" "$UUID_NEW"
  echo -n "$UUID_NEW" >"$PWFILE"; chmod 600 "$PWFILE"
  log "created rclone user '$PICKLE_USER'. password saved to $PWFILE (shown once below)"
  echo "=== RCLONE pickle password (copy into mobile instruction) ==="
  echo "$UUID_NEW"
  echo "============================================================="
else
  log "keep existing rclone user '$PICKLE_USER' (no password rotation)"
fi

# ---- 4. oauth2-proxy config (create-if-missing, GOOGLE_EMAIL added by default) ----
O2CFG="$CONFIG_DIR/oauth2-proxy/oauth2-proxy.cfg"
if [[ ! -f "$O2CFG" ]]; then
  COOKIE_SECRET="$(python3 -c 'import secrets,base64;print(base64.urlsafe_b64encode(secrets.token_bytes(32)).decode())')"
  cat >"$O2CFG" <<EOF
provider="google"
client_id="PUT_GOOGLE_CLIENT_ID_HERE"
client_secret="PUT_GOOGLE_CLIENT_SECRET_HERE"
cookie_secret="$COOKIE_SECRET"
reverse_proxy=true
http_address="127.0.0.1:${OAUTH2_PORT}"
upstreams="static://200"
email_domains="*"
authenticated_emails="$GOOGLE_EMAIL"
htpasswd_file="$HTPASSWD"
display_htpasswd_form="true"
skip_auth_routes="^/ping,^/ready"
cookie_secure="true"
EOF
  chmod 600 "$O2CFG"
  log "wrote $O2CFG (fill client_id/secret per docs/google-sso-setup-playbook.md)"
else
  if ! grep -q "$GOOGLE_EMAIL" "$O2CFG"; then
    sed -i "s/^authenticated_emails=.*/authenticated_emails=\"$(grep '^authenticated_emails=' "$O2CFG" | cut -d'\"' -f2),${GOOGLE_EMAIL}\"/" "$O2CFG" || true
    log "appended $GOOGLE_EMAIL to authenticated_emails"
  else log "keep existing $O2CFG"; fi
fi

# ---- 5. Caddyfile (create-if-missing, uses ports.env values) ----
# Note: /webdav Basic auth is enforced by rclone --htpasswd itself,
# so Caddy just proxies it. Browser paths use oauth2-proxy forward_auth.
CADDYFILE="$CONFIG_DIR/caddy/Caddyfile"
if [[ ! -f "$CADDYFILE" ]]; then
  cat >"$CADDYFILE" <<EOF
# pickle-web gateway. tailscale serve -> :443 -> here.
:443 {
  handle /oauth2/* {
    reverse_proxy 127.0.0.1:${OAUTH2_PORT}
  }
  handle_path /webdav/* {
    reverse_proxy 127.0.0.1:${WEBDAV_PORT}
  }
  handle_path /files/* {
    forward_auth 127.0.0.1:${OAUTH2_PORT} {
      uri /oauth2/auth
      copy_headers X-Auth-Request-User X-Auth-Request-Email
    }
    reverse_proxy 127.0.0.1:${FILES_PORT}
  }
  handle {
    forward_auth 127.0.0.1:${OAUTH2_PORT} {
      uri /oauth2/auth
      copy_headers X-Auth-Request-User X-Auth-Request-Email
    }
    reverse_proxy 127.0.0.1:${WEB_PORT}
  }
}
EOF
  log "wrote $CADDYFILE"
else log "keep existing $CADDYFILE"; fi

# ---- 6. filebrowser config (create-if-missing) ----
FB_CFG="$CONFIG_DIR/filebrowser/config.yaml"
if [[ ! -f "$FB_CFG" ]]; then
  cat >"$FB_CFG" <<EOF
server:
  database:
    path: "$CONFIG_DIR/filebrowser/filebrowser.sqlite"
  sources:
    - path: "$DATA_DIR"
      name: "files"
http:
  listen: "127.0.0.1"
  port: $FILES_PORT
  baseURL: "/files"
  trustProxyHeaders: true
  disableWebDAV: true
auth:
  methods:
    proxy: {}
EOF
  log "wrote $FB_CFG (built-in WebDAV disabled; rclone owns /webdav)"
else log "keep existing $FB_CFG"; fi

# ---- 7. systemd --user units (skip when content identical) ----
write_unit() { # $1=name $2=content
  local f="$SYSTEMD_DIR/$1"
  if [[ -f "$f" ]] && diff -q <(cat "$f") <(printf '%s' "$2") >/dev/null; then log "keep unit $1"; return; fi
  printf '%s' "$2" >"$f"; log "wrote unit $1"
}
write_unit "pickle-rclone.service" "[Unit]
Description=pickle-web rclone webdav
After=network.target
[Service]
ExecStart=/usr/bin/rclone serve webdav $DATA_DIR --addr 127.0.0.1:$WEBDAV_PORT --htpasswd $HTPASSWD --baseurl /webdav --read-only=false --vfs-cache-mode writes
Restart=always
RestartSec=5
[Install]
WantedBy=default.target
"
write_unit "pickle-files.service" "[Unit]
Description=pickle-web filebrowser quantum
After=network.target
[Service]
ExecStart=/usr/local/bin/filebrowser -c $FB_CFG
Restart=always
RestartSec=5
[Install]
WantedBy=default.target
"
write_unit "pickle-web.service" "[Unit]
Description=pickle-web web.py viewer+merger
After=network.target
[Service]
ExecStart=/usr/bin/python3 $HOME/git/pickle-web/web.py --root $DATA_DIR --port $WEB_PORT
WorkingDirectory=$DATA_DIR
Restart=always
RestartSec=5
[Install]
WantedBy=default.target
"
write_unit "pickle-oauth2.service" "[Unit]
Description=pickle-web oauth2-proxy
After=network.target
[Service]
ExecStart=/usr/local/bin/oauth2-proxy --config=$O2CFG
Restart=always
RestartSec=5
[Install]
WantedBy=default.target
"
systemctl --user daemon-reload
for u in pickle-rclone.service pickle-files.service pickle-web.service pickle-oauth2.service; do
  systemctl --user enable --now "$u" || log "WARN: $u failed to start (web.py may not exist yet; re-run recovers)"
done

# ---- 8. tailscale serve (add only missing paths, idempotent) ----
if tailscale status >/dev/null 2>&1; then
  STATUS="$(tailscale serve status --json 2>/dev/null || echo '{}')"
  for p in webdav files web; do
    case "$p" in
      webdav) PORT="$WEBDAV_PORT";; files) PORT="$FILES_PORT";; web) PORT="$WEB_PORT";; esac
    if echo "$STATUS" | grep -q "\"/$p\""; then log "keep tailscale /$p"; else
      tailscale serve --bg --set-path="/$p" "http://127.0.0.1:${PORT}" && log "added tailscale /$p -> $PORT" || log "WARN: tailscale serve /$p failed"
    fi
  done
  tailscale serve status || true
else
  log "tailscale not logged in — run: tailscale up   then re-run this script"
fi

log "done. next: (1) fill client_id/secret per docs/google-sso-setup-playbook.md (2) copy $PWFILE into the mobile instruction"
