# Ideas

Features not built yet, roughly by value.

## Transfers

- **Sync with delete.** Download all / Upload all never remove files missing on the other side. Offer it as an option, with a dry run first.

## Browsing

- **Drag files from Finder** onto the list. Tern doesn't give plugins the dropped paths yet (the drop event's value is just `1`); revisit if it does. The Upload files button covers it for now.
- **Permissions (chmod)** from the right-click menu.
- **Exclude path** from the right-click menu (adds it to the host's excludes).

## Hosts

- **SSH key file** setting per host (now only default keys and ssh-agent).
- **Import hosts** from `~/.ssh/config` or WebStorm's deployment settings.

## Housekeeping

- **Browse screenshot** in the README predates the address bar, the gear and the newer toolbar buttons.
- **Upload progress.** Uploads show the current file and time but no percentage; lftp prints nothing mid-upload without a terminal.
- **Tests.** A few checks of the path logic and the listing parser against the Docker SFTP server from the README.
