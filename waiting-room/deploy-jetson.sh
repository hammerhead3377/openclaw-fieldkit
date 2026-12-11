#!/usr/bin/env bash
# deploy-jetson.sh — install or update the Lighthouse Waiting Room on the Jetson.
#
# Follows read -> diff -> approval -> write:
#   sudo bash deploy-jetson.sh                   CHECK ONLY. Reports what is running and
#                                                what would change. Writes nothing.
#   sudo bash deploy-jetson.sh --apply           Makes the changes, after a backup.
#   sudo bash deploy-jetson.sh --apply --replace-old
#                                                Also stops and disables the old
#                                                lighthouse-waiting-room service and the old
#                                                LXC container (both kept, not deleted).
#
# Where it listens afterwards:
#   http://<Jetson Tailscale address>:8443   same address agents already use, but on
#                                            Tailscale only, no longer the marina network
#   https://<Jetson name>.ts.net:8444        encrypted address for the Patricia app,
#                                            via tailscale serve. OpenClaw's main
#                                            Tailscale address (port 443) is left alone.
#
# What --apply does:
#   1. Backs up /opt/waiting-room to /opt/waiting-room.bak-<date-time>
#   2. Copies main.py, router.py, pyproject.toml, MEMORY.md into /opt/waiting-room
#   3. Keeps /opt/waiting-room/.env values that are strong. Fills SPRING_TOKEN or
#      JWT_SECRET with fresh random values ONLY when missing or weak. Never prints them.
#   4. Carries the "orient" memory file name over from the old main.py into .env
#   5. Sets WAITING_ROOM_HOST to this machine's Tailscale address
#   6. With --replace-old: stops and disables the old service and container
#   7. Installs and starts the waiting-room systemd service
#   8. Publishes the app address with tailscale serve on port 8444
#   9. Health-checks. If the new service fails, it stops it and restarts the old one.
#
# It stops instead of guessing when:
#   - port 8443 is held by anything other than the old or new Waiting Room
#   - the old service or container is running and --replace-old was not given
#   - port 8444 is already used, or tailscale serve already uses it for something else
set -euo pipefail

APPLY=0
REPLACE_OLD=0
for arg in "$@"; do
  case "$arg" in
    --apply)                   APPLY=1 ;;
    --replace-old|--stop-lxc)  REPLACE_OLD=1 ;;
    -h|--help)                 sed -n '2,37p' "$0"; exit 0 ;;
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
OLD_SERVICE="lighthouse-waiting-room"
UNIT="/etc/systemd/system/${SERVICE}.service"
PORT=8443
APP_HTTPS_PORT=8444
LXC_NAME="lighthouse-waiting-room"
RUN_USER="${SUDO_USER:-root}"
RUN_HOME="$(getent passwd "$RUN_USER" | cut -d: -f6)"
OLD_MAIN="${RUN_HOME}/openclaw-fieldkit/waiting-room/main.py"
FILES=(main.py router.py pyproject.toml MEMORY.md)
STAMP="$(date +%Y%m%d-%H%M%S)"

say()   { printf '%s\n' "$*"; }
head1() { printf '\n== %s ==\n' "$*"; }
stop()  { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }
unit_of_pid() { grep -oE '[^/]+\.(service|scope)' "/proc/$1/cgroup" 2>/dev/null | tail -1 || true; }
RUN_UID="$(id -u "$RUN_USER")"
user_systemctl() {  # systemctl for RUN_USER's own (user-level) services
  sudo -u "$RUN_USER" XDG_RUNTIME_DIR="/run/user/${RUN_UID}" systemctl --user "$@"
}

# ---------------------------------------------------------------- READ
head1 "What is running now"

TS_IP="$(tailscale ip -4 2>/dev/null | head -1 || true)"
TS_NAME="$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))' 2>/dev/null || true)"
say "Tailscale address: ${TS_IP:-unknown}   name: ${TS_NAME:-unknown}"
[[ -n "$TS_IP" ]] || stop "could not read this machine's Tailscale address (is Tailscale up?). Nothing changed."

listener="$(ss -ltnpH "sport = :${PORT}" 2>/dev/null || true)"
holder=""
if [[ -n "$listener" ]]; then
  say "Port ${PORT}: $listener"
  listener_pid="$(grep -oE 'pid=[0-9]+' <<<"$listener" | head -1 | cut -d= -f2 || true)"
  if [[ -n "$listener_pid" ]]; then
    holder="$(unit_of_pid "$listener_pid")"
    say "  held by: ${holder:-unknown}"
  fi
else
  say "Port ${PORT}: nothing listening"
fi

old_active=0
old_scope=""
if systemctl is-active --quiet "$OLD_SERVICE" 2>/dev/null; then
  old_active=1; old_scope="system"
elif user_systemctl is-active --quiet "$OLD_SERVICE" 2>/dev/null; then
  old_active=1; old_scope="user"
fi
if [[ $old_active -eq 1 ]]; then
  say "Old service ${OLD_SERVICE}: active (${old_scope} service)"
else
  say "Old service ${OLD_SERVICE}: not active"
fi
if [[ "$holder" == "${OLD_SERVICE}.service" && $old_active -eq 0 ]]; then
  say "  cgroup: $(cat "/proc/${listener_pid}/cgroup" 2>/dev/null)"
  stop "port ${PORT} belongs to ${OLD_SERVICE}, but it could not be found as a system or user service, so it cannot be stopped safely. Nothing changed."
fi

lxc_running=0
if command -v lxc >/dev/null 2>&1 && lxc info "$LXC_NAME" >/dev/null 2>&1; then
  state="$(lxc info "$LXC_NAME" 2>/dev/null | awk -F': *' '/^Status/ {print $2}')"
  say "Old LXC container ${LXC_NAME}: ${state:-unknown}"
  [[ "${state^^}" == "RUNNING" ]] && lxc_running=1
else
  say "Old LXC container ${LXC_NAME}: not found"
fi

app_port_listener="$(ss -ltnpH "sport = :${APP_HTTPS_PORT}" 2>/dev/null || true)"
serve_status="$(tailscale serve status 2>&1 || true)"
say "Tailscale serve now:"
while IFS= read -r line; do say "  $line"; done <<<"${serve_status:-nothing configured}"
serve_ours=0
serve_clash=0
if grep -q ":${APP_HTTPS_PORT}" <<<"$serve_status"; then
  if grep -qE "http://${TS_IP//./\\.}:${PORT}" <<<"$serve_status"; then
    serve_ours=1
  else
    serve_clash=1
  fi
fi

orient_name=""
if [[ -f "$OLD_MAIN" ]]; then
  orient_name="$(grep -oE '"orient": *MEMORY_DIR / "[^"]+"' "$OLD_MAIN" | sed -E 's/.*"([^"]+)"$/\1/' | head -1 || true)"
fi

# ---------------------------------------------------------------- DIFF
head1 "What --apply would change"

for f in "${FILES[@]}"; do
  [[ -f "$SRC_DIR/$f" ]] || stop "missing $SRC_DIR/$f — run this from the waiting-room folder of the new version"
  if [[ ! -f "$APP_DIR/$f" ]]; then
    say "  new file:  $APP_DIR/$f"
  elif ! cmp -s "$SRC_DIR/$f" "$APP_DIR/$f"; then
    say "  update:    $APP_DIR/$f"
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
say "  .env: WAITING_ROOM_HOST = ${TS_IP} (Tailscale only, off the marina network)"
if [[ -n "$(env_value MEMORY_ORIENT_FILE)" ]]; then
  say "  .env: MEMORY_ORIENT_FILE kept as is"
elif [[ -n "$orient_name" ]]; then
  say "  .env: MEMORY_ORIENT_FILE carried over from the old main.py"
else
  say "  .env: MEMORY_ORIENT_FILE not found in the old main.py — the 'orient' tier will answer 404"
fi
memdir="$(env_value MEMORY_DIR)"; memdir="${memdir:-/mnt/patricia-memory/memory}"
if sudo -u "$RUN_USER" test -r "$memdir"; then
  say "  memory folder: $memdir readable by $RUN_USER"
else
  say "  memory folder: $memdir NOT readable by $RUN_USER — /memory will answer 404"
fi
if [[ $old_active -eq 1 ]]; then
  if [[ "$old_scope" == "user" ]]; then
    say "  stop and disable: ${OLD_SERVICE}.service, ${RUN_USER}'s own service (kept; start again with: systemctl --user enable --now ${OLD_SERVICE})"
  else
    say "  stop and disable: ${OLD_SERVICE}.service (kept; start again with: sudo systemctl enable --now ${OLD_SERVICE})"
  fi
fi
[[ $lxc_running -eq 1 ]] && say "  stop: LXC container ${LXC_NAME} (kept; start again with: sudo lxc start ${LXC_NAME})"
say "  service: $UNIT (runs as $RUN_USER, listens on ${TS_IP}:${PORT})"
say "  tailscale: serve https://${TS_NAME:-<name>.ts.net}:${APP_HTTPS_PORT} -> http://${TS_IP}:${PORT}"

# ---------------------------------------------------------------- SAFETY STOPS
if [[ -n "$holder" && "$holder" != "${SERVICE}.service" && "$holder" != "${OLD_SERVICE}.service" ]]; then
  stop "port ${PORT} is held by ${holder}, which is not a Waiting Room service. Nothing changed."
fi
if [[ ($old_active -eq 1 || $lxc_running -eq 1) && $REPLACE_OLD -eq 0 ]]; then
  stop "the old Waiting Room is still running. When ready, re-run with: sudo bash $0 --apply --replace-old"
fi
if [[ $serve_clash -eq 1 ]]; then
  stop "tailscale serve already uses port ${APP_HTTPS_PORT} for something else (shown above). Nothing changed."
fi
if [[ -n "$app_port_listener" && $serve_ours -eq 0 ]] && ! grep -q '"tailscaled"' <<<"$app_port_listener"; then
  say "Port ${APP_HTTPS_PORT}: $app_port_listener"
  stop "port ${APP_HTTPS_PORT} is already used by another program. Nothing changed."
fi

if [[ $APPLY -eq 0 ]]; then
  head1 "Check only — nothing was changed"
  say "To make these changes: sudo bash $0 --apply --replace-old"
  exit 0
fi

# ---------------------------------------------------------------- WRITE
head1 "Applying"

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
set_env WAITING_ROOM_HOST "$TS_IP"
set_env WAITING_ROOM_PORT "$PORT"
if [[ -z "$(env_value MEMORY_ORIENT_FILE)" && -n "$orient_name" ]]; then
  set_env MEMORY_ORIENT_FILE "$orient_name"
  say ".env: MEMORY_ORIENT_FILE carried over"
fi
chown -R "$RUN_USER":"$RUN_USER" "$APP_DIR"

UV="$(sudo -u "$RUN_USER" bash -lc 'command -v uv' || true)"
if [[ -z "$UV" ]]; then
  say "Installing uv for $RUN_USER"
  sudo -u "$RUN_USER" bash -lc 'curl -LsSf https://astral.sh/uv/install.sh | sh'
  UV="$RUN_HOME/.local/bin/uv"
fi
if ! sudo -u "$RUN_USER" bash -c "cd '$APP_DIR' && '$UV' sync --no-dev"; then
  stop "installing the Python packages failed (shown above). The old Waiting Room was not touched."
fi
say "Python packages installed"

cat > "$UNIT" <<EOF
[Unit]
Description=Lighthouse Waiting Room
After=network-online.target tailscaled.service ollama.service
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

old_ctl() { if [[ "$old_scope" == "user" ]]; then user_systemctl "$@"; else systemctl "$@"; fi; }
if [[ $old_active -eq 1 ]]; then
  old_ctl disable --now "$OLD_SERVICE" >/dev/null 2>&1 || old_ctl stop "$OLD_SERVICE"
  say "Stopped and disabled ${OLD_SERVICE} (${old_scope} service)"
fi
if [[ $lxc_running -eq 1 ]]; then
  lxc stop "$LXC_NAME"
  say "Stopped LXC container ${LXC_NAME}"
fi

restore_old() {
  systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true
  if [[ $old_active -eq 1 ]]; then
    old_ctl enable --now "$OLD_SERVICE" >/dev/null 2>&1 || true
    say "ROLLED BACK: the old ${OLD_SERVICE} service is running again."
  fi
}

for _ in $(seq 1 10); do
  [[ -z "$(ss -ltnH "sport = :${PORT}" 2>/dev/null)" ]] && break
  sleep 1
done
if [[ -n "$(ss -ltnH "sport = :${PORT}" 2>/dev/null)" ]]; then
  restore_old
  stop "port ${PORT} was still in use after stopping the old service. Nothing new was started."
fi

systemctl enable "$SERVICE" >/dev/null
systemctl restart "$SERVICE"
say "New service started"

healthy=0
for _ in $(seq 1 45); do
  now="$(ss -ltnpH "sport = :${PORT}" 2>/dev/null || true)"
  pid="$(grep -oE 'pid=[0-9]+' <<<"$now" | head -1 | cut -d= -f2 || true)"
  if [[ -n "$pid" && "$(unit_of_pid "$pid")" == "${SERVICE}.service" ]] \
     && curl -fsS "http://${TS_IP}:${PORT}/health" >/dev/null 2>&1; then
    healthy=1; break
  fi
  sleep 1
done
if [[ $healthy -eq 0 ]]; then
  journalctl -u "$SERVICE" -n 30 --no-pager || true
  restore_old
  stop "the new service did not answer. Log shown above. Backup at ${APP_DIR}.bak-${STAMP}"
fi
curl -fsS "http://${TS_IP}:${PORT}/health"; echo

tailscale serve --bg --https="${APP_HTTPS_PORT}" "http://${TS_IP}:${PORT}"
say "Published for the app on port ${APP_HTTPS_PORT}"

head1 "Verify"
listener="$(ss -ltnH "sport = :${PORT}" || true)"
say "Port ${PORT} now: $listener"
if grep -qE '0\.0\.0\.0:|\[::\]:|\*:' <<<"$listener"; then
  say "WARNING: still listening on all addresses"
else
  say "OK: listening on the Tailscale address only"
fi
if [[ -n "$TS_NAME" ]]; then
  curl -fsS "https://${TS_NAME}:${APP_HTTPS_PORT}/health" && echo && say "OK: app address works"
fi

head1 "For the Patricia app"
say "Server address: https://${TS_NAME:-<name>.ts.net}:${APP_HTTPS_PORT}"
say "Shared password: sudo grep '^SPRING_TOKEN=' ${APP_DIR}/.env | cut -d= -f2-"
say "Agents keep using: http://${TS_IP}:${PORT}"
say ""
say "Undo: sudo systemctl disable --now ${SERVICE}; sudo tailscale serve --https=${APP_HTTPS_PORT} off;"
if [[ "$old_scope" == "user" ]]; then
  say "      systemctl --user enable --now ${OLD_SERVICE}"
else
  say "      sudo systemctl enable --now ${OLD_SERVICE}"
fi
