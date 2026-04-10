#!/usr/bin/env bash
#
# claude-session-transfer.sh
#
# Transfers Claude Code OAuth session from local macOS machine to a remote
# Linux server via SSH. Works for first-time setup and session renewal.
#
# Usage:
#   ./claude-session-transfer.sh <ssh-alias>
#   ./claude-session-transfer.sh <ssh-alias> --install  # also install Claude Code if missing
#   ./claude-session-transfer.sh <ssh-alias> --check    # only check remote status
#

set -euo pipefail

# --- Colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# --- Helpers ---
info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()   { err "$@"; exit 1; }

usage() {
    cat <<'EOF'
Usage: claude-session-transfer.sh <ssh-alias> [options]

Transfer your local Claude Code OAuth session to a remote server via SSH.

Arguments:
  ssh-alias     SSH host alias (from ~/.ssh/config) or user@host

Options:
  --install     Install Claude Code on remote if not found
  --check       Only check remote status (no transfer)
  --force       Skip confirmation prompt
  -h, --help    Show this help

Examples:
  claude-session-transfer.sh myserver
  claude-session-transfer.sh myserver --install
  claude-session-transfer.sh user@192.168.1.100 --install --force
EOF
    exit 0
}

# --- Parse args ---
SSH_ALIAS=""
DO_INSTALL=false
CHECK_ONLY=false
FORCE=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)    usage ;;
        --install)    DO_INSTALL=true; shift ;;
        --check)      CHECK_ONLY=true; shift ;;
        --force)      FORCE=true; shift ;;
        -*)           die "Unknown option: $1" ;;
        *)
            if [[ -z "$SSH_ALIAS" ]]; then
                SSH_ALIAS="$1"
            else
                die "Unexpected argument: $1"
            fi
            shift
            ;;
    esac
done

[[ -z "$SSH_ALIAS" ]] && die "Missing required argument: ssh-alias. Run with --help for usage."

# --- Step 1: Extract local credentials ---
extract_local_credentials() {
    info "Extracting Claude Code credentials from local machine..."

    local os_type
    os_type="$(uname -s)"

    case "$os_type" in
        Darwin)
            # macOS: extract from Keychain
            local raw
            raw="$(security find-generic-password -s "Claude Code-credentials" -g 2>&1)" || \
                die "Failed to read credentials from macOS Keychain. Are you logged into Claude Code locally?"

            CREDENTIALS="$(echo "$raw" | grep '^password:' | sed 's/^password: "//' | sed 's/"$//')"
            [[ -z "$CREDENTIALS" ]] && die "Could not parse credentials from Keychain."
            ;;
        Linux)
            # Linux: try secret-tool (libsecret)
            if command -v secret-tool &>/dev/null; then
                CREDENTIALS="$(secret-tool lookup service "Claude Code-credentials" 2>/dev/null)" || true
            fi

            if [[ -z "${CREDENTIALS:-}" ]]; then
                die "Could not extract credentials on Linux. Ensure gnome-keyring or secret-tool is available."
            fi
            ;;
        *)
            die "Unsupported local OS: $os_type"
            ;;
    esac

    # Validate it looks like JSON with OAuth data
    if ! echo "$CREDENTIALS" | python3 -c "import sys,json; d=json.load(sys.stdin); assert 'claudeAiOauth' in d" 2>/dev/null; then
        die "Credentials do not contain expected OAuth data."
    fi

    ok "Local credentials extracted successfully."

    # Show non-sensitive info
    local email sub_type expires_at
    email="$(echo "$CREDENTIALS" | python3 -c "import sys,json; print(json.load(sys.stdin).get('claudeAiOauth',{}).get('email','unknown'))" 2>/dev/null || echo "unknown")"
    sub_type="$(echo "$CREDENTIALS" | python3 -c "import sys,json; print(json.load(sys.stdin).get('claudeAiOauth',{}).get('subscriptionType','unknown'))" 2>/dev/null || echo "unknown")"
    expires_at="$(echo "$CREDENTIALS" | python3 -c "
import sys,json,datetime
ts = json.load(sys.stdin).get('claudeAiOauth',{}).get('expiresAt',0)
if ts: print(datetime.datetime.fromtimestamp(ts/1000).strftime('%Y-%m-%d %H:%M:%S'))
else: print('unknown')
" 2>/dev/null || echo "unknown")"

    info "  Subscription: ${sub_type}"
    info "  Expires at:   ${expires_at}"
}

# --- Step 2: Check SSH connectivity ---
check_ssh() {
    info "Testing SSH connection to '${SSH_ALIAS}'..."

    if ! ssh -o ConnectTimeout=10 -o BatchMode=yes "$SSH_ALIAS" "echo ok" &>/dev/null; then
        die "Cannot connect to '${SSH_ALIAS}' via SSH. Check your SSH config and keys."
    fi

    ok "SSH connection successful."

    REMOTE_USER="$(ssh "$SSH_ALIAS" "whoami")"
    REMOTE_HOST="$(ssh "$SSH_ALIAS" "hostname")"
    info "  Remote: ${REMOTE_USER}@${REMOTE_HOST}"
}

# --- Step 3: Check Claude Code on remote ---
check_remote_claude() {
    info "Checking Claude Code installation on remote..."

    REMOTE_CLAUDE_STATUS="$(ssh "$SSH_ALIAS" bash -s <<'REMOTESCRIPT'
# Source nvm if available (claude may be installed via npm/nvm)
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"

# Check if claude is installed
CLAUDE_BIN=""
for p in "$HOME/.local/bin/claude" "$HOME/.claude/local/claude" "/usr/local/bin/claude"; do
    if [[ -x "$p" ]]; then
        CLAUDE_BIN="$p"
        break
    fi
done

# Also check PATH
if [[ -z "$CLAUDE_BIN" ]] && command -v claude &>/dev/null; then
    CLAUDE_BIN="$(command -v claude)"
fi

if [[ -z "$CLAUDE_BIN" ]]; then
    echo "NOT_INSTALLED"
    exit 0
fi

# Get version
VERSION="$("$CLAUDE_BIN" --version 2>/dev/null || echo "unknown")"

# Check if already authenticated
AUTH="$("$CLAUDE_BIN" auth status 2>/dev/null || echo "{}")"
LOGGED_IN="$(echo "$AUTH" | python3 -c "import sys,json; print(json.load(sys.stdin).get('loggedIn', False))" 2>/dev/null || echo "false")"

echo "INSTALLED|${CLAUDE_BIN}|${VERSION}|${LOGGED_IN}"
REMOTESCRIPT
    )"

    case "$REMOTE_CLAUDE_STATUS" in
        NOT_INSTALLED)
            warn "Claude Code is NOT installed on remote."
            if [[ "$CHECK_ONLY" == true ]]; then
                return
            fi
            if [[ "$DO_INSTALL" == true ]]; then
                install_remote_claude
            else
                die "Claude Code not found on remote. Run with --install to install it."
            fi
            ;;
        INSTALLED*)
            IFS='|' read -r _ claude_bin claude_ver claude_auth <<< "$REMOTE_CLAUDE_STATUS"
            ok "Claude Code found: ${claude_bin}"
            info "  Version: ${claude_ver}"
            if [[ "$claude_auth" == "True" ]]; then
                info "  Auth: already logged in (will be renewed)"
            else
                info "  Auth: not logged in"
            fi
            ;;
        *)
            warn "Unexpected response: ${REMOTE_CLAUDE_STATUS}"
            ;;
    esac
}

# --- Step 4: Install Claude Code on remote ---
install_remote_claude() {
    info "Installing Claude Code on remote..."

    ssh "$SSH_ALIAS" bash -s <<'REMOTESCRIPT'
set -e

# Check for npm/node
if ! command -v npm &>/dev/null; then
    echo "[INFO] npm not found, trying to install via nvm..."

    # Install nvm if not present
    if [[ ! -d "$HOME/.nvm" ]]; then
        curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash
    fi

    export NVM_DIR="$HOME/.nvm"
    # shellcheck disable=SC1091
    [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"

    if ! command -v nvm &>/dev/null; then
        echo "[ERROR] Failed to setup nvm"
        exit 1
    fi

    nvm install --lts
    nvm use --lts
fi

echo "[INFO] Node: $(node --version), npm: $(npm --version)"

# Install Claude Code globally
npm install -g @anthropic-ai/claude-code

# Verify
if command -v claude &>/dev/null; then
    echo "[OK] Claude Code installed: $(claude --version)"
else
    # Try adding npm global bin to PATH
    NPM_BIN="$(npm config get prefix)/bin"
    if [[ -x "${NPM_BIN}/claude" ]]; then
        echo "[OK] Claude Code installed at ${NPM_BIN}/claude: $("${NPM_BIN}/claude" --version)"
        echo "[WARN] You may need to add ${NPM_BIN} to your PATH"
    else
        echo "[ERROR] Installation completed but claude binary not found"
        exit 1
    fi
fi
REMOTESCRIPT

    ok "Claude Code installed on remote."
}

# --- Step 4.5: Setup remote keyring infrastructure ---
setup_remote_keyring() {
    info "Setting up credential storage (gnome-keyring) on remote..."

    ssh "$SSH_ALIAS" bash -s <<'REMOTESCRIPT'
set -e

# Check what's missing
NEED_INSTALL=()
command -v secret-tool &>/dev/null || NEED_INSTALL+=(libsecret-tools)
command -v gnome-keyring-daemon &>/dev/null || NEED_INSTALL+=(gnome-keyring)
command -v dbus-launch &>/dev/null || NEED_INSTALL+=(dbus-x11)
python3 -c "import dbus" 2>/dev/null || NEED_INSTALL+=(python3-dbus)

if [[ ${#NEED_INSTALL[@]} -gt 0 ]]; then
    echo "[INFO] Installing keyring dependencies: ${NEED_INSTALL[*]}"
    if command -v apt-get &>/dev/null; then
        sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${NEED_INSTALL[@]}"
    elif command -v dnf &>/dev/null; then
        sudo dnf install -y -q "${NEED_INSTALL[@]}"
    elif command -v yum &>/dev/null; then
        sudo yum install -y -q "${NEED_INSTALL[@]}"
    else
        echo "[ERROR] No supported package manager found (apt-get, dnf, yum)"
        exit 1
    fi
    echo "[OK] Packages installed"
else
    echo "[OK] All keyring packages already installed"
fi

# Ensure keyring data directory exists
mkdir -p "$HOME/.local/share/keyrings"

# Add D-Bus + gnome-keyring auto-start to .bashrc for future SSH sessions
MARKER="# claude-session-keyring-autostart"
BASHRC="$HOME/.bashrc"

# Remove old version if present (may have buggy echo -n "")
if grep -q "$MARKER" "$BASHRC" 2>/dev/null; then
    sed -i "/$MARKER/,/^fi$/d" "$BASHRC"
    # Clean up any leftover blank lines
    sed -i '/^$/N;/^\n$/d' "$BASHRC"
fi

cat >> "$BASHRC" << 'PROFILE'

# claude-session-keyring-autostart
# Auto-start D-Bus and gnome-keyring for Claude Code credential access
if [ -z "$DBUS_SESSION_BUS_ADDRESS" ] && command -v dbus-launch >/dev/null 2>&1; then
    eval $(dbus-launch --sh-syntax)
fi
if command -v gnome-keyring-daemon >/dev/null 2>&1; then
    eval $(printf '\n' | gnome-keyring-daemon --start --unlock --components=secrets 2>/dev/null) || true
fi
PROFILE
echo "[OK] Configured keyring auto-start in ~/.bashrc"
REMOTESCRIPT

    ok "Remote keyring infrastructure ready."
}

# --- Step 5: Transfer credentials ---
transfer_credentials() {
    info "Transferring credentials to remote..."

    ssh "$SSH_ALIAS" bash -s -- "$CREDENTIALS" <<'REMOTESCRIPT'
set -e

CREDS="$1"

# --- Phase 1: Start D-Bus + gnome-keyring-daemon ---
# Kill any existing daemon for a clean start
pkill -u "$(whoami)" -f gnome-keyring-daemon 2>/dev/null || true
sleep 0.5

# Start fresh D-Bus session
eval "$(dbus-launch --sh-syntax)"
export DBUS_SESSION_BUS_ADDRESS

# Start gnome-keyring-daemon and try to create/unlock the login keyring
eval "$(printf '\n' | gnome-keyring-daemon --unlock --components=secrets 2>/dev/null)" || true

# --- Phase 2: Ensure the "login" collection exists ---
# Test if secret-tool can write (i.e., the collection exists)
if echo "probe" | secret-tool store --label="probe" service "probe" account "probe" 2>/dev/null; then
    secret-tool clear service "probe" 2>/dev/null || true
    echo "[OK] Keyring collection ready"
else
    echo "[INFO] Login collection missing, creating via D-Bus..."

    # Clean stale keyring state and restart daemon
    pkill -u "$(whoami)" -f gnome-keyring-daemon 2>/dev/null || true
    sleep 0.5
    rm -f "$HOME/.local/share/keyrings"/login.keyring
    rm -f "$HOME/.local/share/keyrings"/default
    mkdir -p "$HOME/.local/share/keyrings"

    eval "$(printf '\n' | gnome-keyring-daemon --unlock --components=secrets 2>/dev/null)" || true

    # If still no collection, create it explicitly via Python + D-Bus
    if ! echo "probe" | secret-tool store --label="probe" service "probe" account "probe" 2>/dev/null; then
        python3 -c "
import dbus, time
bus = dbus.SessionBus()
svc = dbus.Interface(
    bus.get_object('org.freedesktop.secrets', '/org/freedesktop/secrets'),
    'org.freedesktop.Secret.Service')
props = dbus.Dictionary({
    'org.freedesktop.Secret.Collection.Label': dbus.String('Login', variant_level=1)
}, signature='sv')
path, prompt = svc.CreateCollection(props, 'login')
if str(prompt) != '/':
    pi = dbus.Interface(
        bus.get_object('org.freedesktop.secrets', prompt),
        'org.freedesktop.Secret.Prompt')
    pi.Prompt('')
    time.sleep(1)
# Verify
path = svc.ReadAlias('default')
assert path != '/', 'Failed to create collection'
print('[OK] Collection created via D-Bus')
" || { echo "[ERROR] Failed to create keyring collection"; exit 1; }
    else
        secret-tool clear service "probe" 2>/dev/null || true
    fi
fi

# --- Phase 3: Store the credentials ---
echo "$CREDS" | secret-tool store \
    --label="Claude Code-credentials" \
    service "Claude Code-credentials" \
    account "$(whoami)" || {
    echo "[ERROR] Failed to store credentials via secret-tool"
    exit 1
}

echo "[OK] Credentials stored in gnome-keyring via secret-tool"

# Verify read-back
STORED="$(secret-tool lookup service "Claude Code-credentials" 2>/dev/null || true)"
if [[ -n "$STORED" ]]; then
    echo "[OK] Credential read-back verified"
else
    echo "[WARN] Could not read back stored credentials"
fi
REMOTESCRIPT

    ok "Credentials transferred to remote."
}

# --- Step 6: Verify remote session ---
verify_remote() {
    info "Verifying Claude Code session on remote..."

    local result
    result="$(ssh "$SSH_ALIAS" bash -s <<'REMOTESCRIPT'
# Source nvm if available (claude may be installed via npm/nvm)
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"

# Start D-Bus + gnome-keyring (needed for claude to read credentials from keyring)
if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]] && command -v dbus-launch >/dev/null 2>&1; then
    eval "$(dbus-launch --sh-syntax)"
    export DBUS_SESSION_BUS_ADDRESS
fi
if command -v gnome-keyring-daemon >/dev/null 2>&1; then
    eval "$(printf '\n' | gnome-keyring-daemon --start --unlock --components=secrets 2>/dev/null)" || true
fi

# Find claude binary
CLAUDE_BIN=""
for p in "$HOME/.local/bin/claude" "$HOME/.claude/local/claude" "/usr/local/bin/claude"; do
    if [[ -x "$p" ]]; then
        CLAUDE_BIN="$p"
        break
    fi
done
[[ -z "$CLAUDE_BIN" ]] && CLAUDE_BIN="$(command -v claude 2>/dev/null || true)"
[[ -z "$CLAUDE_BIN" ]] && { echo "CLAUDE_NOT_FOUND"; exit 1; }

AUTH="$("$CLAUDE_BIN" auth status 2>/dev/null || echo "{}")"
echo "$AUTH"
REMOTESCRIPT
    )" || true

    if echo "$result" | python3 -c "import sys,json; d=json.load(sys.stdin); assert d.get('loggedIn')==True" 2>/dev/null; then
        ok "Remote session verified! Claude Code is authenticated."
        echo ""
        echo -e "${GREEN}Session transfer complete.${NC}"
        echo -e "You can now SSH to '${SSH_ALIAS}' and use Claude Code."
    else
        warn "Could not verify remote session automatically."
        echo "  Remote response: ${result}"
        echo ""
        echo "Try SSHing to '${SSH_ALIAS}' and running: claude auth status"
    fi
}

# ==========================================================
# Main
# ==========================================================

echo ""
echo -e "${BLUE}======================================${NC}"
echo -e "${BLUE} Claude Code Session Transfer${NC}"
echo -e "${BLUE}======================================${NC}"
echo ""

# Step 1: Extract local credentials
extract_local_credentials

# Step 2: Check SSH
check_ssh

# Step 3: Check Claude Code on remote
check_remote_claude

if [[ "$CHECK_ONLY" == true ]]; then
    echo ""
    info "Check-only mode. No transfer performed."
    exit 0
fi

# Confirm
if [[ "$FORCE" != true ]]; then
    echo ""
    echo -e "${YELLOW}This will transfer your Claude Code OAuth session to '${SSH_ALIAS}'.${NC}"
    echo -e "${YELLOW}The remote server will be able to use Claude Code with your account.${NC}"
    read -rp "Continue? [y/N] " confirm
    case "$confirm" in
        [yY]|[yY][eE][sS]) ;;
        *) die "Aborted." ;;
    esac
fi

# Step 4.5: Setup keyring on remote
setup_remote_keyring

# Step 5: Transfer
transfer_credentials

# Step 6: Verify
verify_remote

echo ""
