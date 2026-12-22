# Ideas

Features not built yet, roughly by value.

## Safety

- **Host key check.** SFTP runs with `sftp:auto-confirm yes`, so any host key is accepted silently. Ask on first connect, remember the key, warn when it changes.

## Transfers

- **Progress and cancel.** Big transfers only show a spinner. Show bytes or a percentage, and allow stopping a job.
- **Compare one file with its local version** in Tern's diff view (WebStorm: Compare With Local Version).
- **Sync with delete.** Download all / Upload all never remove files missing on the other side. Offer it as an option, with a dry run first.

## Browsing

- **Drag files from Finder** onto the list. Tern doesn't give plugins the dropped paths yet (the drop event's value is just `1`); revisit if it does. The Upload files button covers it for now.
- **SSH session in this folder.** Open a Tern split running `ssh` that lands in the current remote folder.
- **Filter as you type** in the file list.
- **Permissions (chmod)** from the right-click menu.
- **Exclude path** from the right-click menu (adds it to the host's excludes).

## Hosts

- **SSH key file** setting per host (now only default keys and ssh-agent).
- **Import hosts** from `~/.ssh/config` or WebStorm's deployment settings.

## Housekeeping

- **Browse screenshot** in the README predates the address bar and the gear.
- **Tests.** A few checks of the path logic and the listing parser against the Docker SFTP server from the README.
