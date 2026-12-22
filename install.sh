#!/bin/sh
# Install FTP Pane for Tern.
#   curl -fsSL https://raw.githubusercontent.com/unlocomqx/tern-ftp-pane/main/install.sh | sh
#   ./install.sh --link    # from a clone: use this folder in place (for development)
set -eu

REPO="github.com/unlocomqx/tern-ftp-pane"
MODE="install"

for arg in "$@"; do
	case "$arg" in
	--link) MODE="link" ;;
	-h | --help)
		echo "usage: install.sh [--link]"
		echo "  --link  link this clone instead of installing from GitHub"
		exit 0
		;;
	*)
		echo "unknown option: $arg" >&2
		exit 2
		;;
	esac
done

say() { printf '\033[1m==>\033[0m %s\n' "$1"; }
die() {
	printf '\033[31merror:\033[0m %s\n' "$1" >&2
	exit 1
}

[ "$(uname -s)" = "Darwin" ] || die "FTP Pane needs macOS (it keeps passwords in the Keychain)."

command -v tern >/dev/null 2>&1 || die "tern not found. Install Tern first and make sure 'tern' is on your PATH."

if command -v lftp >/dev/null 2>&1 || [ -x /opt/homebrew/bin/lftp ] || [ -x /usr/local/bin/lftp ]; then
	say "lftp found"
elif command -v brew >/dev/null 2>&1; then
	say "Installing lftp with Homebrew"
	brew install lftp
else
	die "lftp not found and Homebrew is missing. Install lftp, then run this again."
fi

if [ "$MODE" = "link" ]; then
	DIR=$(cd "$(dirname "$0")" && pwd)
	[ -f "$DIR/plugin.toml" ] || die "--link must run from a clone of the plugin (no plugin.toml in $DIR)."
	say "Linking $DIR"
	tern plugin link "$DIR"
else
	say "Installing from $REPO"
	tern plugin install "$REPO" --force
fi

say "Done. In Tern, open the command palette and run: FTP: Open panel"
