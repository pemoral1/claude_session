# claude-session-transfer

Transfer your Claude Code OAuth session to remote Linux servers via SSH.

Works for first-time setup and session renewal when a remote session expires.

## Usage

```bash
# Basic transfer
./claude-session-transfer.sh <ssh-alias>

# Install Claude Code on remote if missing, then transfer
./claude-session-transfer.sh <ssh-alias> --install

# Check remote status without transferring
./claude-session-transfer.sh <ssh-alias> --check

# Skip confirmation prompt
./claude-session-transfer.sh <ssh-alias> --force
```

## How it works

1. Extracts your Claude Code OAuth credentials from the local macOS Keychain (or Linux `secret-tool`)
2. Tests SSH connectivity to the target server
3. Checks if Claude Code is installed on the remote (optionally installs it with `--install`)
4. Transfers credentials to the remote using the best available method:
   - `secret-tool` (libsecret) if available
   - `gnome-keyring-daemon` as fallback
   - File-based storage (`~/.claude/.credentials.json`) for headless servers
5. Verifies the remote session is working

## Requirements

### Local machine
- macOS with Claude Code authenticated (`claude auth login`)
- SSH key-based access to the remote server

### Remote server
- Linux with SSH access
- Node.js/npm (or use `--install` to auto-install via nvm)
- For best experience: `libsecret-1-dev` and `gnome-keyring` packages

## Examples

```bash
# Transfer to a server defined in ~/.ssh/config
./claude-session-transfer.sh prod-server

# Transfer to a server with user@host
./claude-session-transfer.sh root@192.168.1.100 --install

# Renew an expired session
./claude-session-transfer.sh dev-server --force
```

## Security notes

- Credentials are transferred over SSH (encrypted)
- On the remote, credentials are stored with `600` permissions if using file-based storage
- The script never logs tokens or sensitive data
- OAuth tokens have an expiration and can be revoked via `claude auth logout`
