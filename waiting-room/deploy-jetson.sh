#!/usr/bin/env bash
# deploy-jetson.sh — install or update the Lighthouse Waiting Room on the Jetson.
#
# Follows read -> diff -> approval -> write:
#   sudo bash deploy-jetson.sh           CHECK ONLY. Reports what is running and
#                                        what would change. Writes nothing.
#   sudo bash deploy-jetson.sh --apply   Makes the changes, after a backup.
#
# What --apply does:
#   1. Backs up /opt/waiting-room to /opt/waiting-room.bak-<date-time>
#   2. Copies main.py, router.py, pyproject.toml, MEMORY.md into /opt/waiting-room
#   3. Creates /opt/waiting-room/.env if missing (mode 600). Fills SPRING_TOKEN and
#      JWT_SECRET with fresh random values ONLY when missing or placeholders.
#      Existing good values are kept. Secrets are never printed.
#   4. Sets WAITING_ROOM_HOST=127.0.0.1 so it no longer listens on the marina network
#   5. Installs and restarts the waiting-room systemd service on the Jetson itself
#   6. Publishes it over Tailscale only, with HTTPS: tailscale serve --bg 8443
#   7. Health-checks locally and over Tailscale
#
# It stops instead of guessing when:
#   - another program (not the waiting-room service) holds port 8443
#   - the old LXC container is running (pass --stop-lxc to stop it; it is not deleted)
#   - something already uses port 443 on this machine
set -euo pipefail

APPLY=0
STOP_LXC=0
for arg in "$@"; do
  case "$arg" in
    --apply)    APPLY=1 ;;
    --stop-lxc) STOP_LXC=1 ;;
    -h|--help)  sed -n '2,27p' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0 $*" >&2
  exit 1
fi

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="/opt/waiting-room"
SERVICE="waiting-room"
UNIT="/etc/systemd/system/${SERVICE}.service"
PORT=8443
LXC_NAME="lighthouse-waiting-room"
RUN_USER="${SUDO_USER:-root}"
FILES=(main.py router.py pyproject.toml MEMORY.md)
STAMP="$(date +%Y%m%d-%H%M%S)"

say()  { printf '%s\n' "$*"; }
head1() { printf '\n== %s ==\n' "$*"; }
stop() { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- READ
head1 "What is running now"

listener="$(ss -ltnpH "sport = :${PORT}" 2>/dev/null || true)"
if [[ -n "$listener" ]]; then
  say "Port ${PORT}: $listener"
else
  say "Port ${PORT}: nothing listening"
fi

if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
  say "Service ${SERVICE} on this machine: active"
else
  say "Service ${SERVICE} on this machine: not active"
fi

lxc_running=0
if command -v lxc >/dev/null 2>&1 && lxc info "$LXC_NAME" >/dev/null 2>&1; then
  state="$(lxc info "$LXC_NAME" | awk -F': *' '/^Status/ {print $2}')"
  say "LXC container ${LXC_NAME}: ${state:-unknown}"
  [[ "${state^^}" == "RUNNING" ]] && lxc_running=1
else
  say "LXC container ${LXC_NAME}: not found"
fi

# The listener is ours when its process belongs to the waiting-room.service cgroup.
own_listener=0
listener_pid="$(grep -oE 'pid=[0-9]+' <<<"$listener" | head -1 | cut -d= -f2 || true)"
if [[ -n "$listener_pid" ]] && grep -q "/${SERVICE}.service" "/proc/${listener_pid}/cgroup" 2>/dev/null; then
  own_listener=1
fi
if [[ -n "$listener" && $own_listener -eq 0 ]]; then
  say "Port ${PORT} is held by something other than the ${SERVICE} service on this machine."
  if [[ -n "$listener_pid" ]]; then
    ps -o pid=,user=,args= -p "$listener_pid" 2>/dev/null | sed 's/^/  process: /' || true
    holder_unit="$(grep -oE '[^/]+\.(service|scope)' "/proc/${listener_pid}/cgroup" 2>/dev/null | tail -1 || true)"
    [[ -n "$holder_unit" ]] && say "  started by: $holder_unit"
  fi
fi

if [[ -f "$APP_DIR/.env" ]]; then
  say ".env: present at $APP_DIR/.env"
else
  say ".env: not present yet"
fi

port443="$(ss -ltnpH "sport = :443" 2>/dev/null || true)"
serve_status="$(tailscale serve status 2>&1 || true)"
say "Tailscale serve: ${serve_status:-nothing configured}"
serve_ours=0
grep -qE "(127\.0\.0\.1|localhost):${PORT}" <<<"$serve_status" && serve_ours=1
serve_other=0
if [[ $serve_ours -eq 0 ]] && grep -q 'https://' <<<"$serve_status"; then
  serve_other=1
fi

TS_NAME="$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))' 2>/dev/null || true)"
say "Tailscale name: ${TS_NAME:-unknown}"

# ---------------------------------------------------------------- DIFF
head1 "What --apply would change"

for f in "${FILES[@]}"; do
  [[ -f "$SRC_DIR/$f" ]] || stop "missing $SRC_DIR/$f — run this from the waiting-room folder of the repository"
  if [[ ! -f "$APP_DIR/$f" ]]; then
    say "  new file:  $APP_DIR/$f"
  elif ! cmp -s "$SRC_DIR/$f" "$APP_DIR/$f"; then
    say "  update:    $APP_DIR/$f ($(diff -U0 "$APP_DIR/$f" "$SRC_DIR/$f" | grep -c '^[+-][^+-]') lines differ)"
  else
    say "  unchanged: $APP_DIR/$f"
  fi
done

env_value() { grep -E "^$1=" "$APP_DIR/.env" 2>/dev/null | tail -1 | cut -d= -f2- || true; }
is_weak() {
  case "$1" in
    ""|change-me|change-me-to-something-strong|your-secret-token-here) return 0 ;;
  esac
  [[ ${#1} -lt 32 ]]
}
for key in SPRING_TOKEN JWT_SECRET; do
  if is_weak "$(env_value "$key")"; then
    say "  .env: $key will get a new random value (missing, short or placeholder)"
  else
    say "  .env: $key kept as is"
  fi
done
if [[ "$(env_value WAITING_ROOM_HOST)" == "127.0.0.1" ]]; then
  say "  .env: WAITING_ROOM_HOST already 127.0.0.1"
else
  say "  .env: WAITING_ROOM_HOST set to 127.0.0.1 (off the marina network)"
fi
say "  service: $UNIT (runs as $RUN_USER, listens on 127.0.0.1:${PORT})"
say "  tailscale: serve https://${TS_NAME:-<this machine>.ts.net} -> 127.0.0.1:${PORT}"

if [[ $lxc_running -eq 1 && $STOP_LXC -eq 0 ]]; then
  stop "the old LXC container ${LXC_NAME} is running. Re-run with --apply --stop-lxc to stop it (it is kept, not deleted)."
fi
if [[ -n "$listener" && $own_listener -eq 0 && $lxc_running -eq 0 ]]; then
  stop "port ${PORT} is in use by another program (shown above). Nothing changed."
fi
if [[ $serve_other -eq 1 ]]; then
  stop "tailscale serve is already publishing something else (shown above). Replacing it could break that. Nothing changed."
fi
if [[ -n "$port443" ]] && ! grep -q '"tailscaled"' <<<"$port443"; then
  say "Port 443 listeners: $port443"
  stop "port 443 is already used by another program, so tailscale serve could clash. Nothing changed."
fi

if [[ $APPLY -eq 0 ]]; then
  head1 "Check only — nothing was changed"
  say "To make these changes: sudo bash $0 --apply"
  exit 0
fi

# ---------------------------------------------------------------- WRITE
head1 "Applying"

if [[ $lxc_running -eq 1 ]]; then
  lxc stop "$LXC_NAME"
  say "Stopped LXC container $LXC_NAME (kept; start again with: lxc start $LXC_NAME)"
fi

if [[ -d "$APP_DIR" ]]; then
  cp -a "$APP_DIR" "${APP_DIR}.bak-${STAMP}"
  say "Backup: ${APP_DIR}.bak-${STAMP}"
fi
install -d -m 755 "$APP_DIR"
for f in "${FILES[@]}"; do install -m 644 "$SRC_DIR/$f" "$APP_DIR/$f"; done
say "Copied: ${FILES[*]}"

[[ -f "$APP_DIR/.env" ]] || install -m 600 "$SRC_DIR/.env.example" "$APP_DIR/.env"
chmod 600 "$APP_DIR/.env"

set_env() {  # set_env KEY VALUE  — replace or append, without echoing the value
  local key="$1" value="$2" tmp
  tmp="$(mktemp)"
  grep -vE "^${key}=" "$APP_DIR/.env" > "$tmp" || true
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  install -m 600 "$tmp" "$APP_DIR/.env"
  rm -f "$tmp"
}
for key in SPRING_TOKEN JWT_SECRET; do
  if is_weak "$(env_value "$key")"; then
    set_env "$key" "$(openssl rand -hex 32)"
    say ".env: new $key generated"
  fi
done
set_env WAITING_ROOM_HOST 127.0.0.1
[[ -n "$(env_value WAITING_ROOM_PORT)" ]] || set_env WAITING_ROOM_PORT "$PORT"
chown -R "$RUN_USER":"$RUN_USER" "$APP_DIR"

RUN_HOME="$(getent passwd "$RUN_USER" | cut -d: -f6)"
UV="$(sudo -u "$RUN_USER" bash -lc 'command -v uv' || true)"
if [[ -z "$UV" ]]; then
  say "Installing uv for $RUN_USER"
  sudo -u "$RUN_USER" bash -lc 'curl -LsSf https://astral.sh/uv/install.sh | sh'
  UV="$RUN_HOME/.local/bin/uv"
fi
sudo -u "$RUN_USER" bash -c "cd '$APP_DIR' && '$UV' sync --no-dev"
say "Python packages installed"

cat > "$UNIT" <<EOF
[Unit]
Description=Lighthouse Waiting Room
After=network-online.target ollama.service
Wants=network-online.target

[Service]
User=${RUN_USER}
WorkingDirectory=${APP_DIR}
EnvironmentFile=${APP_DIR}/.env
ExecStart=${UV} run --no-dev uvicorn main:app --host \${WAITING_ROOM_HOST} --port \${WAITING_ROOM_PORT}
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable "$SERVICE" >/dev/null
systemctl restart "$SERVICE"
say "Service installed and restarted"

for _ in $(seq 1 20); do
  curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 && break
  sleep 1
done
if ! curl -fsS "http://127.0.0.1:${PORT}/health"; then
  journalctl -u "$SERVICE" -n 30 --no-pager
  stop "the service did not answer on 127.0.0.1:${PORT}. Log shown above. Backup is at ${APP_DIR}.bak-${STAMP}"
fi
echo

tailscale serve --bg "$PORT"
say "Published over Tailscale"

head1 "Verify"
listener="$(ss -ltnH "sport = :${PORT}" || true)"
say "Port ${PORT} now: $listener"
if grep -qE '0\.0\.0\.0:|\[::\]:|\*:' <<<"$listener"; then
  say "WARNING: still listening on all addresses"
else
  say "OK: listening on 127.0.0.1 only"
fi
if [[ -n "$TS_NAME" ]]; then
  curl -fsS "https://${TS_NAME}/health" && echo && say "OK: reachable at https://${TS_NAME}"
fi

head1 "For the Patricia app"
say "Server address: https://${TS_NAME:-<this machine>.ts.net}"
say "Shared password: sudo grep '^SPRING_TOKEN=' ${APP_DIR}/.env | cut -d= -f2-"
say "Undo: sudo systemctl stop ${SERVICE}; sudo tailscale serve --https=443 off; restore ${APP_DIR}.bak-${STAMP}"
