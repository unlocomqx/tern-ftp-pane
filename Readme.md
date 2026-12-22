# FTP Pane for Tern

A side panel for SFTP, FTP and FTPS, a bit like WebStorm's Remote Host / Deployment panel.

- Saved hosts (name, protocol, host, port, user, remote folder, local folder, excludes)
- Passwords in the macOS Keychain (service `tern-ftp-pane`), never in plugin files
- Browse remote folders; double-click a folder to enter it, a file to edit it in Tern
- Right-click a row: open, download, upload, copy path, delete
- Map a remote folder to a local folder: Download all, Upload all, Compare (dry run both ways)
- Upload on save: watches the mapped local folder (and files opened from the panel) and uploads changes

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/unlocomqx/tern-ftp-pane/main/install.sh | sh
```

The script checks for macOS and Tern, installs `lftp` with Homebrew if it's missing, then runs
`tern plugin install github.com/unlocomqx/tern-ftp-pane`. From a clone, `./install.sh --link`
links the folder instead, for development.

Open it from the command palette: **FTP: Open panel** (or **New FTP block**).

### Install with an agent

Paste this into Claude Code, Codex or another coding agent running on your Mac:

```text
Install the FTP Pane plugin for the Tern terminal from https://github.com/unlocomqx/tern-ftp-pane.
1. Check this is macOS and that `tern` is on PATH; stop and tell me if not.
2. Read https://raw.githubusercontent.com/unlocomqx/tern-ftp-pane/main/install.sh before running it,
   then run: curl -fsSL https://raw.githubusercontent.com/unlocomqx/tern-ftp-pane/main/install.sh | sh
   (it installs lftp with Homebrew if missing, then runs `tern plugin install`).
3. Confirm with `tern plugin list` that `ftp-pane` shows as ready, and show me any error.
4. Tell me to open it from Tern's command palette with "FTP: Open panel".
Don't ask me for FTP passwords or add hosts yourself: I'll add hosts in the panel, which keeps
passwords in the macOS Keychain.
```

## Keys

| Screen | Keys |
| --- | --- |
| Hosts | ↑/↓ select, Enter connect, `e` edit, `n` new |
| Edit | Tab / ↑↓ next field, Enter save, Esc cancel |
| Browse | ↑/↓ select, Enter or → open, ⌫ or ← up, `r` refresh, Esc back to hosts |

## Notes

- Transfers run through `lftp`; the password goes in on its standard input, not its arguments.
  Saving a password passes it to `security` as an argument for a moment.
- SFTP accepts a new host key the first time (`sftp:auto-confirm`).
- Blank password with SFTP uses your SSH keys.
- Upload all uses `mirror -R --only-newer`; nothing is ever deleted by sync.
- Excludes default to `.git/, .idea/, .vscode/, node_modules/, .DS_Store`.
