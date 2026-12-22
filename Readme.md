# FTP Pane for Tern

A side panel for SFTP, FTP and FTPS, a bit like WebStorm's Remote Host / Deployment panel.

<img src="docs/browse.png" width="624" alt="Browsing a server, four files selected">

- Saved hosts (name, protocol, host, port, user, remote folder, local folder, excludes)
- Passwords in the macOS Keychain (service `tern-ftp-pane`), never in plugin files
- Browse remote folders; double-click a folder to enter it, a file to edit it in Tern
- Select several rows (⌘-click, ⇧-click, ⌘A) and download, upload or delete them in one go
- Upload new files from your Mac into the open folder, create files and folders, and rename
- Transfers show progress (current file, file count, time, and a percentage for single-file downloads) with a Stop button. Downloads go to a temp file first, so a stopped one never replaces your local copy
- Filter the open folder as you type (⌘F)
- Compare a file with its local copy: opens a unified diff in Tern
- SSH session in this folder (SFTP hosts): opens a split below that logs in and `cd`s there
- Warns before an upload replaces a file that changed on the server since you downloaded it
- Upload local copy sends your local version of the selected items (from the mapped local folder) to the server, replacing it there
- Click a column header to sort; click again to reverse. Folders stay on top, and the choice is remembered
- Hosts show when you last connected and list the most recent first
- Right-click a row: open, edit local file, download, upload local copy, compare with local, rename, copy path, delete (deletes ask first)
- Right-click empty space: new file, new folder, upload files, refresh, copy folder path
- Pick the remote folder by browsing the server, and the local folder with the macOS folder dialog
- Map a remote folder to a local folder: Download all, Upload all, Compare (dry run both ways)
- Upload on save (a host setting): watches the mapped local folder (and files opened from the panel) and uploads changes

<img src="docs/hosts-edit.png" alt="Host list and edit host form">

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

<details>
<summary>Prompt: install</summary>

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

</details>

## Try it locally

`test.rebex.net` (user `demo`, password `password`) is read-only. For a server you can write to, run a throwaway SFTP container:

```sh
docker run -d --name ftp-pane-demo -p 2222:22 atmoz/sftp demo:demo:::upload
```

Then add a host: SFTP, host `localhost`, port `2222`, user `demo`, password `demo`, remote folder `/upload`, and any local folder. Remove it with `docker rm -f ftp-pane-demo`.

### Test with an agent

Paste this into a coding agent on your Mac to set up the test server and check it works:

<details>
<summary>Prompt: set up a local test server</summary>

```text
Set up a local, writable SFTP server for testing the FTP Pane plugin for Tern
(https://github.com/unlocomqx/tern-ftp-pane).
1. Check that Docker works (`docker info`). If it doesn't, start the runtime I already have
   (Colima: `colima start`; OrbStack or Docker Desktop: open the app). If none is installed,
   stop and ask me before installing anything.
2. Run: docker run -d --name ftp-pane-demo -p 2222:22 atmoz/sftp demo:demo:::upload
   (if a container with that name exists, reuse it).
3. Add sample files, owned by the demo user:
   docker exec ftp-pane-demo sh -c 'mkdir -p /home/demo/upload/site &&
     echo "<h1>Hello</h1>" > /home/demo/upload/site/index.html &&
     echo "Edit me" > /home/demo/upload/readme.txt && chown -R 1000:100 /home/demo/upload'
4. Check uploads work with lftp (install it with Homebrew if missing). Put the commands on stdin:
   set sftp:auto-confirm yes; open sftp://localhost:2222; user demo demo;
   cd /upload; put a local temp file; cls -l; rm that file.
   Show me the listing.
5. Create ~/Sites/ftp-pane-demo as the local folder.
6. Tell me to add this host in the panel (command palette, "FTP: Open panel", then Add host):
   SFTP, host localhost, port 2222, user demo, password demo, remote folder /upload,
   local folder ~/Sites/ftp-pane-demo. Then try: connect, Download all, edit a file with Upload on save
   turned on in the host's settings, save, Refresh.
Don't touch my other hosts or Keychain items. When I'm done, I can run:
docker rm -f ftp-pane-demo
```

</details>

## Keys

The form uses real text fields, so the usual macOS editing shortcuts (⌥←, ⌘A, ⇧-arrows…) work.

| Screen | Keys |
| --- | --- |
| Hosts | ↑/↓ select, Return connect, ⌘⌫ delete, Esc clear selection |
| Edit | Return save, Esc cancel |
| Browse | ↑/↓ select, Return open, ⌘↓ edit local copy, ⌃⌘D download, ⌃⌘U upload local copy, ⇧⌘C copy path, F2 or ⇧F6 rename, ⌥⌘N new file, ⇧⌘N new folder, ⌘F filter (Esc clears), ⌫ up, `r` refresh, ⌘⌫ delete, Esc clear selection, then back to hosts |
| Remote folder picker | ↑/↓ select, Return open, ⌫ up, Esc cancel |
| Address bar (browser and picker) | ⌘L focus, Return go, Esc back to the list. ⌃Space lists subfolders that filter as you type; ↑/↓ move, Tab or Return fills in the highlighted folder and shows its subfolders, Return right after that goes there, Esc closes |

Hosts and files take multiple selection like Tern's Files pane: ⌘-click toggles a row, ⇧-click or ⇧↑/↓ extends, ⌘A selects all. Download, Upload, Delete and Copy path act on the whole selection in one batch.

## Notes

- Transfers run through `lftp`; the password goes in on its standard input, not its arguments.
  Saving a password passes it to `security` as an argument for a moment.
- SFTP checks host keys. A new key shows its fingerprint and asks before trusting it; a changed key is refused. Trusted keys go in `known_hosts` in the plugin's data folder, and keys in `~/.ssh/known_hosts` count too.
- File names from the server with `/`, `..` or control characters are skipped.
- Blank password with SFTP uses your SSH keys.
- Upload all uses `mirror -R --only-newer`; nothing is ever deleted by sync.
- Excludes default to `.git/, .idea/, .vscode/, node_modules/, .DS_Store`.

## License

MIT. See [LICENSE](LICENSE).
