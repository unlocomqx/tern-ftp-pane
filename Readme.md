# FTP Pane for Tern

A side panel for SFTP, FTP and FTPS, a bit like WebStorm's Remote Host / Deployment panel.

<img src="docs/browse.png" width="624" alt="Browsing a server, four files selected">

- Saved hosts (name, protocol, host, port, user, remote folder, local folder, excludes)
- Passwords in the macOS Keychain (service `tern-ftp-pane`), never in plugin files
- Browse remote folders; double-click a folder to enter it, a file to edit it in Tern
- Select several rows (⌘-click, ⇧-click, ⌘A) and download, upload or delete them in one go
- Click a column header to sort; click again to reverse. Folders stay on top, and the choice is remembered
- Hosts show when you last connected and list the most recent first
- Right-click a row: open, download, upload, copy path, delete (deletes ask first)
- Pick the remote folder by browsing the server, and the local folder with the macOS folder dialog
- Map a remote folder to a local folder: Download all, Upload all, Compare (dry run both ways)
- Upload on save: watches the mapped local folder (and files opened from the panel) and uploads changes

<img src="docs/hosts.png" width="420" alt="Host list"> <img src="docs/edit.png" width="420" alt="Edit host form">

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

## Try it locally

`test.rebex.net` (user `demo`, password `password`) is read-only. For a server you can write to, run a throwaway SFTP container:

```sh
docker run -d --name ftp-pane-demo -p 2222:22 atmoz/sftp demo:demo:::upload
```

Then add a host: SFTP, host `localhost`, port `2222`, user `demo`, password `demo`, remote folder `/upload`, and any local folder. Remove it with `docker rm -f ftp-pane-demo`.

## Keys

The form uses real text fields, so the usual macOS editing shortcuts (⌥←, ⌘A, ⇧-arrows…) work.

| Screen | Keys |
| --- | --- |
| Hosts | ↑/↓ select, Return connect, ⌘⌫ delete, Esc clear selection |
| Edit | Return save, Esc cancel |
| Browse | ↑/↓ select, Return open, ⌫ up, `r` refresh, ⌘⌫ delete, Esc clear selection, then back to hosts |
| Remote folder picker | ↑/↓ select, Return open, ⌫ up, Esc cancel |
| Address bar (browser and picker) | ⌘L focus, Return go, Esc back to the list. ⌃Space lists subfolders that filter as you type; ↑/↓ move, Tab or Return fills in the highlighted folder and shows its subfolders, Return right after that goes there, Esc closes |

Hosts and files take multiple selection like Tern's Files pane: ⌘-click toggles a row, ⇧-click or ⇧↑/↓ extends, ⌘A selects all. Download, Upload, Delete and Copy path act on the whole selection in one batch.

## Notes

- Transfers run through `lftp`; the password goes in on its standard input, not its arguments.
  Saving a password passes it to `security` as an argument for a moment.
- SFTP accepts a new host key the first time (`sftp:auto-confirm`).
- Blank password with SFTP uses your SSH keys.
- Upload all uses `mirror -R --only-newer`; nothing is ever deleted by sync.
- Excludes default to `.git/, .idea/, .vscode/, node_modules/, .DS_Store`.
