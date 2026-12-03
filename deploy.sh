#!/usr/bin/env bash
# Upload pi-web source to 172.168.2.40 / 172.168.2.41 over SSH, using sshpass for password auth.
#
# Prereqs:
#   - sshpass installed (e.g. apt install sshpass / brew install sshpass / pacman -S sshpass)
#   - ssh and scp available
#
# Usage:
#   ./deploy.sh                       # interactive host selection
#   ./deploy.sh 172.168.2.41          # skip host selection
#   SSHPASS=yourpass ./deploy.sh ...  # skip the password prompt
#
# The password is read silently and passed via the SSHPASS environment variable
# (sshpass -e), so it never appears in the process list or on the command line.

set -uo pipefail

SSHPASS="${SSHPASS:-oracle999}"                         # SSH password -- export before running
export SSHPASS

# --- Preflight ---
for cmd in sshpass ssh scp; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: '$cmd' not found. Install sshpass (e.g. apt install sshpass)." >&2
    exit 1
  fi
done

# --- Select target host (first positional arg skips the prompt) ---
HOST_IP="${1:-}"
if [[ -z "${HOST_IP//[[:space:]]/}" ]]; then
  echo "Select target host:"
  echo "  1) 172.168.2.41"
  echo "  2) 172.168.2.40"
  read -r -p "Target host (1/2, default 1): " host_choice
  if [[ "$host_choice" == "2" ]]; then
    HOST_IP="172.168.2.40"
  else
    HOST_IP="172.168.2.41"
  fi
fi

# --- Collect connection parameters ---
read -r -p "Target server username (default: kaka): " user
user="${user:-kaka}"
if [[ -z "${user//[[:space:]]/}" ]]; then
  echo "Error: username cannot be empty." >&2
  exit 1
fi

read -r -p "Remote deploy directory (default: /home/kaka/byg-web): " deploy_dir
deploy_dir="${deploy_dir:-/home/kaka/byg-web}"
while [[ "$deploy_dir" != /* ]]; do
  read -r -p "Deploy directory must be absolute (start with /), try again: " deploy_dir
done
case "$deploy_dir" in
  *"'"*|*'"'*|*'$'*|*'`'*|*'|'*|*'&'*|*';'*|*'\'*)
    echo "Error: deploy directory contains unsupported shell characters." >&2
    exit 1
    ;;
esac

if [[ -z "${SSHPASS:-}" ]]; then
  read -r -s -p "SSH password: " SSHPASS
  echo
fi

TARGET="${user}@${HOST_IP}"

# --- Stage source locally (exclude node_modules/.next/.git and local-only files) ---
echo "==> Staging source (excluding node_modules/.next/.git)..." >&2
leaf="$(basename "$deploy_dir")"
staging="${TMPDIR:-/tmp}/${leaf}"
if [[ -d "$staging" ]]; then
  rm -rf "$staging"
fi
mkdir -p "$staging"

tar \
  --exclude='./node_modules' --exclude='node_modules' \
  --exclude='./.next' --exclude='.next' \
  --exclude='./.git' --exclude='.git' \
  --exclude='./deploy.ps1' --exclude='deploy.ps1' \
  --exclude='./deploy.sh' --exclude='deploy.sh' \
  --exclude='./deploy-remote.sh' --exclude='deploy-remote.sh' \
  --exclude='./.env' --exclude='.env' \
  --exclude='./.env.*' --exclude='.env.*' \
  --exclude='./nul' --exclude='nul' \
  --exclude='./*.log' --exclude='*.log' \
  -cf - . | tar -xf - -C "$staging"

# --- Stop any running old app, then wipe the deploy directory so the upload is clean ---
parent_dir="$(dirname "$deploy_dir")"
echo "==> Connecting to ${TARGET}..." >&2
SSH_OPTS="-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15"

# Bootstrap node/npm in a non-interactive shell (zsh here does not load .zshrc):
# try nvm at common locations, then the user's rc files, then scan for a node binary.
read -r -d '' NODE_BOOTSTRAP <<'BOOTSTRAP' || true
export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
for f in "$NVM_DIR/nvm.sh" "$HOME/.nvm/nvm.sh" "/usr/local/nvm/nvm.sh" "/opt/nvm/nvm.sh"; do
  if [ -s "$f" ]; then . "$f" >/dev/null 2>&1 && break; fi
done
if ! command -v node >/dev/null 2>&1; then
  for rc in "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.profile"; do
    if [ -f "$rc" ]; then . "$rc" >/dev/null 2>&1 || true; fi
  done
fi
if ! command -v node >/dev/null 2>&1; then
  for d in "$HOME"/.nvm/versions/node/*/bin /usr/local/bin /usr/bin /opt/node/bin; do
    if [ -x "$d/node" ]; then export PATH="$d:$PATH"; break; fi
  done
fi
BOOTSTRAP

read -r -d '' PREP_SCRIPT <<EOF || true
$NODE_BOOTSTRAP

echo "==> [prepare 1/3] Checking for a running pi-web process..."
if command -v pm2 >/dev/null 2>&1; then
  if pm2 list | grep -qi 'pi-web'; then
    echo "==> [prepare] Found old pi-web in pm2 -- stopping and deleting it"
    pm2 stop pi-web 2>/dev/null || true
    pm2 delete pi-web 2>/dev/null || true
    echo "==> [prepare] Old pm2 process removed"
  else
    echo "==> [prepare] No pi-web process in pm2"
  fi
else
  echo "==> [prepare] pm2 not installed; skipping pm2 check"
fi

echo "==> [prepare 2/3] Checking for leftover app processes in $deploy_dir..."
if command -v pgrep >/dev/null 2>&1; then
  leftover="\$(pgrep -f 'next|npm' 2>/dev/null || true)"
  killed=0
  for pid in \$leftover; do
    cwd="\$(readlink /proc/\$pid/cwd 2>/dev/null || true)"
    if [ "\$cwd" = "$deploy_dir" ]; then
      echo "==> [prepare] Killing leftover PID \$pid (cwd: \$cwd)"
      kill "\$pid" 2>/dev/null || true
      killed=1
    fi
  done
  [ "\$killed" -eq 1 ] && echo "==> [prepare] Leftover processes stopped" || echo "==> [prepare] No leftover app processes found"
else
  echo "==> [prepare] pgrep unavailable; skipping process check"
fi
if command -v ss >/dev/null 2>&1 && ss -ltnp 2>/dev/null | grep -q ':80 '; then
  echo "==> [prepare] WARNING: port 80 still in use:"
  ss -ltnp 2>/dev/null | grep ':80 ' || true
fi

echo "==> [prepare 3/3] Cleaning old deploy directory: $deploy_dir"
mkdir -p '$parent_dir'
test -w '$parent_dir'
rm -rf '$deploy_dir'
echo "==> [prepare] Old code removed; ready for fresh upload"
EOF

if ! sshpass -e ssh $SSH_OPTS "$TARGET" "$PREP_SCRIPT"; then
  echo "Error: Failed to prepare '$deploy_dir' on the server. Check: (1) SSH/network; (2) the parent '$parent_dir' must be creatable and writable by user '$user' (non-root users should deploy under their home, e.g. /home/$user/byg-web)." >&2
  exit 1
fi

# --- Upload ---
echo "==> Uploading source to ${TARGET}:${deploy_dir} ..." >&2
if ! sshpass -e scp $SSH_OPTS -r "$staging" "${TARGET}:${parent_dir}"; then
  echo "Error: Upload failed." >&2
  exit 1
fi

echo "==> Source uploaded. Now installing / building / starting on the server..." >&2

# --- Remote install, build and start. Stream everything so progress is visible. ---
# Non-interactive ssh does not load nvm, so source it explicitly when present.
read -r -d '' REMOTE_SCRIPT <<EOF || true
set -e
$NODE_BOOTSTRAP

if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  echo "==> [remote] node/npm still not found; PATH=\$PATH" >&2
  exit 1
fi

cd "$deploy_dir"
echo "==> [remote 1/5] node \$(node -v) / npm \$(npm -v)  in \$(pwd)"
echo "==> [remote 2/5] pi update"
pi update
echo "==> [remote 3/5] npm install"
npm install
echo "==> [remote 4/5] npm run build"
npm run build
echo "==> [remote 5/5] pm2 start ecosystem.config.js"
if ! command -v pm2 >/dev/null 2>&1; then
  echo "==> [remote] pm2 not found; installing globally with npm"
  npm install -g pm2
fi
pm2 delete pi-web 2>/dev/null || true
pm2 start ecosystem.config.js
echo
pm2 list
echo "==> Remote deploy finished."
EOF

if ! sshpass -e ssh $SSH_OPTS "$TARGET" "$REMOTE_SCRIPT"; then
  echo "Error: remote install/build/start failed. See the output above." >&2
  echo "Common causes: (1) pm2 not installed on the server (npm i -g pm2); (2) nvm/node not at \$HOME/.nvm; (3) port 80 is privileged -- run pm2 as root or: sudo setcap cap_net_bind_service=+ep \"\$(readlink -f \"\$(which node)\")\"" >&2
  exit 1
fi
