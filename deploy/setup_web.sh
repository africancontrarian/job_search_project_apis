#!/usr/bin/env bash
set -Eeuo pipefail

# Root-level deploy.sh: run with `sudo bash deploy.sh`.
# Deploys this app and a local Nginx reverse proxy on the current Ubuntu server.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$SCRIPT_DIR"
ENV_FILE="$APP_DIR/.env"

say() {
  printf '\n==> %s\n' "$*"
}

die() {
  printf '\nERROR: %s\n' "$*" >&2
  exit 1
}

# Re-run as root if needed. Resolve the script path first so sudo does not
# change which directory the deployment uses.
SCRIPT_PATH="$SCRIPT_DIR/$(basename -- "${BASH_SOURCE[0]}")"
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || die "Run this with root privileges, for example: sudo bash deploy.sh"
  exec sudo bash "$SCRIPT_PATH" "$@"
fi

# This script installs packages using Ubuntu's package manager.
command -v apt-get >/dev/null 2>&1 || die "This script currently supports Ubuntu/Debian servers with apt-get."

# Preserve the normal login user when invoked through sudo.
RUN_USER="${SUDO_USER:-root}"
id "$RUN_USER" >/dev/null 2>&1 || die "Could not find the user '$RUN_USER'."

# Install only packages whose required commands are missing.
PACKAGES=()
require_command() {
  local command_name="$1"
  local package_name="$2"

  if ! command -v "$command_name" >/dev/null 2>&1; then
    PACKAGES+=("$package_name")
  fi
}

require_command git git
require_command python3 python3
require_command curl curl
require_command nginx nginx
require_command service init-system-helpers
require_command update-rc.d init-system-helpers
require_command runuser util-linux

if [ "${#PACKAGES[@]}" -gt 0 ]; then
  say "Installing missing components: ${PACKAGES[*]}"
  apt-get update
  apt-get install -y "${PACKAGES[@]}"
fi

# Fail early if this directory isn't the checked-out project.
[ -f "$APP_DIR/server.py" ] || die "Could not find server.py in $APP_DIR. Put deploy.sh in the project root."
[ -d "$APP_DIR/frontend" ] || die "Could not find the frontend directory in $APP_DIR."
git -C "$APP_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || die "$APP_DIR is not a Git checkout."

run_as_app_user() {
  if [ "$RUN_USER" = root ]; then
    "$@"
  else
    runuser -u "$RUN_USER" -- "$@"
  fi
}

say "Pulling the latest code"
run_as_app_user git -C "$APP_DIR" pull --ff-only

existing_value() {
  local key="$1"
  if [ -f "$ENV_FILE" ]; then
    awk -v key="$key" 'index($0, key "=") == 1 {
      print substr($0, length(key) + 2)
      exit
    }' "$ENV_FILE"
  fi
}

prompt_secret() {
  local label="$1"
  local saved_value="$2"
  local answer

  if [ -n "$saved_value" ]; then
    read -r -s -p "$label (press Enter to keep the saved value): " answer
  else
    read -r -s -p "$label: " answer
  fi
  printf '\n' >&2

  if [ -z "$answer" ]; then
    answer="$saved_value"
  fi
  [ -n "$answer" ] || die "$label is required."
  REPLY="$answer"
}

prompt_value() {
  local label="$1"
  local default_value="$2"
  local answer

  read -r -p "$label [$default_value]: " answer
  REPLY="${answer:-$default_value}"
}

say "API credentials"
echo "Paste the keys for this app. Input is hidden. Press Enter to reuse saved values."

prompt_secret "Groq API key" "$(existing_value GROQ_API_KEY)"
GROQ_API_KEY="$REPLY"

prompt_secret "Adzuna app ID" "$(existing_value ADZUNA_APP_ID)"
ADZUNA_APP_ID="$REPLY"

prompt_secret "Adzuna app key" "$(existing_value ADZUNA_APP_KEY)"
ADZUNA_APP_KEY="$REPLY"

prompt_secret "APILayer API key" "$(existing_value APILAYER_API_KEY)"
APILAYER_API_KEY="$REPLY"

DEFAULT_SERVER_NAME="$(existing_value SERVER_NAME)"
if [ -z "$DEFAULT_SERVER_NAME" ]; then
  DEFAULT_SERVER_NAME="$(hostname -s 2>/dev/null || hostname)"
fi
prompt_value "Name for this server (for example web01)" "$DEFAULT_SERVER_NAME"
SERVER_NAME="$REPLY"

DEFAULT_PORT="$(existing_value PORT)"
DEFAULT_PORT="${DEFAULT_PORT:-8000}"
prompt_value "App port" "$DEFAULT_PORT"
PORT="$REPLY"

[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] \
  || die "Port must be a number from 1 to 65535."

say "Writing protected .env file"
umask 077
cat > "$ENV_FILE" <<EOF
GROQ_API_KEY=$GROQ_API_KEY
ADZUNA_APP_ID=$ADZUNA_APP_ID
ADZUNA_APP_KEY=$ADZUNA_APP_KEY
APILAYER_API_KEY=$APILAYER_API_KEY
PORT=$PORT
SERVER_NAME=$SERVER_NAME
EOF
chown "$RUN_USER" "$ENV_FILE"
chmod 600 "$ENV_FILE"

PYTHON_BIN="$(command -v python3)"

say "Installing the jobs service"
cat > /etc/jobs.conf <<EOF
APP_DIR=$(printf '%q' "$APP_DIR")
RUN_USER=$(printf '%q' "$RUN_USER")
PYTHON_BIN=$(printf '%q' "$PYTHON_BIN")
EOF
chmod 644 /etc/jobs.conf

cat > /etc/init.d/jobs <<'INIT_SCRIPT'
#!/usr/bin/env bash
### BEGIN INIT INFO
# Provides:          jobs
# Required-Start:    $network
# Required-Stop:     $network
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Jobs web application
### END INIT INFO

set -u
. /etc/jobs.conf

PID_FILE="/run/jobs.pid"
LOG_FILE="$APP_DIR/server.log"

start_jobs() {
  if [ -f "$PID_FILE" ]; then
    old_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
      echo "Jobs is already running (PID $old_pid)"
      return 0
    fi
    rm -f "$PID_FILE"
  fi

  if [ "$RUN_USER" = root ]; then
    (
      cd "$APP_DIR" || exit 1
      nohup "$PYTHON_BIN" "$APP_DIR/server.py" >>"$LOG_FILE" 2>&1 </dev/null &
      echo "$!" > "$PID_FILE"
    )
  else
    pid="$(
      runuser -u "$RUN_USER" -- bash -c '
        cd "$1" || exit 1
        nohup "$2" "$1/server.py" >>"$1/server.log" 2>&1 </dev/null &
        echo $!
      ' jobs "$APP_DIR" "$PYTHON_BIN"
    )"
    [ -n "$pid" ] || { echo "Could not start Jobs"; return 1; }
    echo "$pid" > "$PID_FILE"
  fi

  sleep 1
  pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    echo "Jobs started (PID $pid)"
  else
    rm -f "$PID_FILE"
    echo "Jobs failed to start. Check $LOG_FILE"
    return 1
  fi
}

stop_jobs() {
  if [ ! -f "$PID_FILE" ]; then
    echo "Jobs is not running"
    return 0
  fi

  pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    for _ in {1..10}; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  fi

  rm -f "$PID_FILE"
  echo "Jobs stopped"
}

status_jobs() {
  if [ -f "$PID_FILE" ]; then
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      echo "Jobs is running (PID $pid)"
      return 0
    fi
  fi
  echo "Jobs is not running"
  return 1
}

case "${1:-}" in
  start)   start_jobs ;;
  stop)    stop_jobs ;;
  restart) stop_jobs; start_jobs ;;
  status)  status_jobs ;;
  *)
    echo "Usage: $0 {start|stop|restart|status}"
    exit 2
    ;;
esac
INIT_SCRIPT

chmod 755 /etc/init.d/jobs
update-rc.d jobs defaults

say "Configuring Nginx to proxy HTTP traffic to the app"
NGINX_CONFIG="/etc/nginx/sites-available/jobs"
NGINX_ENABLED="/etc/nginx/sites-enabled/jobs"

cat > "$NGINX_CONFIG" <<EOF
server {
    listen 80;
    server_name _;

    client_max_body_size 6m;

    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \\\$host;
        proxy_set_header X-Real-IP \\\$remote_addr;
        proxy_set_header X-Forwarded-For \\\$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \\\$scheme;
        proxy_read_timeout 90s;
    }
}
EOF

mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
ln -sfn "$NGINX_CONFIG" "$NGINX_ENABLED"
rm -f /etc/nginx/sites-enabled/default

say "Checking Nginx configuration"
nginx -t

say "Starting the app and Nginx"
service jobs restart
service nginx restart

say "Waiting for the app health check"
APP_HEALTHY=false
for _ in {1..20}; do
  if curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null; then
    APP_HEALTHY=true
    break
  fi
  sleep 1
done

if [ "$APP_HEALTHY" != true ]; then
  echo "The app did not become healthy. Recent app logs:" >&2
  tail -n 40 "$APP_DIR/server.log" 2>/dev/null || true
  exit 1
fi

say "Checking the app through Nginx"
curl -fsS http://127.0.0.1/api/health
printf '\n\nDeployment finished. The app is available on this server at http://localhost/\n'
echo "App logs: $APP_DIR/server.log"
echo "Check status with: sudo service jobs status"
