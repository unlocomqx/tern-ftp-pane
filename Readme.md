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
