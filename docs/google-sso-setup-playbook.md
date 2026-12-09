# Google SSO setup playbook (pickle-web)

Goal: expose `/web` (viewer) and `/files` (Quantum) behind Google login only.
`/webdav` (machine access for the mobile agent) stays on Basic auth (`pickle` user) and is unrelated to this procedure.

Default allowed email: `user@gmail.com` (override with `GOOGLE_EMAIL=me@gmail.com bash install.sh`).

## 1. Create an OAuth client in Google Cloud Console (one time, ~5 min)

1. Go to https://console.cloud.google.com/ and select a project (create one if needed).
2. `APIs & Services > OAuth consent screen` → External → app name `pickle-web`, support email yourself, no extra scopes → add `user@gmail.com` under test users → save.
3. `APIs & Services > Credentials > + Create Credentials > OAuth client ID`
   - Type: **Web application**, name: `pickle-web`
   - Register exactly one authorized redirect URI:
     - `https://<machine>.<tailnet>.ts.net/oauth2/callback`
     - (`<machine>.<tailnet>.ts.net` is the MagicDNS name from `tailscale status`; same for Funnel.)
4. Copy the issued **client ID / client secret**.

## 2. Enter them on the home PC (idempotent, re-run safe)

```bash
# Edit only the file created by install.sh (run install.sh once first if missing)
nano ~/.config/pickle-web/oauth2-proxy/oauth2-proxy.cfg
#  Replace only these two lines: client_id="..."  client_secret="..."
#  Verify authenticated_emails contains user@gmail.com

systemctl --user restart pickle-oauth2.service
systemctl --user status pickle-oauth2.service
```

`install.sh` never overwrites an existing `oauth2-proxy.cfg`, so re-running it will not delete the ID/secret.

## 3. Verify

1. Inside the tailnet, open `https://<machine>.<tailnet>.ts.net/web/` → Google login → sign in with `user@gmail.com` succeeds.
2. Sign in with a non-allowed account → 403 (expected).
3. Open `https://<machine>.<tailnet>.ts.net/webdav/` → a **browser Basic-auth popup** (not a Google page) means correct (user `pickle`, password in `~/.config/pickle-web/rclone/.pickle_password`).
4. On failure, check logs:
   ```bash
   journalctl --user -u pickle-oauth2.service -n 100 --no-pager
   journalctl --user -u caddy -n 100 --no-pager  # use sudo journalctl -u caddy if Caddy runs as a system service
   ```
   Common causes: redirect-URI typo (trailing `/`), test user not registered, re-login needed after `cookie_secret` change.

## Notes

- Caddy asks `oauth2-proxy` via `forward_auth 127.0.0.1:18083` for `/web` and `/files`, and excludes `/webdav` (Basic). Changing this split breaks WebDAV clients, which cannot follow OAuth redirects.
- To add an email: `GOOGLE_EMAIL=other@gmail.com bash install.sh` → appended to the existing cfg (no duplicates).
