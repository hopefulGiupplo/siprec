#!/usr/bin/env bash
#
# Uninstall the IZI SIPREC call-recording server from Oracle Linux 10.
# Reverses OL10_build_call-recording_server.sh.
#
# Run it with sudo from the account that ran the installer:
#   sudo ./OL10_uninstall_call-recording_server.sh --dry-run   # preview
#   sudo ./OL10_uninstall_call-recording_server.sh
#
set -Eeuo pipefail
trap 'printf "\033[1;31mERROR:\033[0m failed at line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

# The script may be run from inside the source tree it deletes.
cd /

usage() {
	cat <<'EOF'
Usage: sudo ./OL10_uninstall_call-recording_server.sh [options]

Removes everything OL10_build_call-recording_server.sh set up: the siprec systemd
service, the source tree and binaries, /usr/local/bin/siprecctl, /etc/siprec,
/var/log/siprec and its logrotate rule, the firewall ports and API rule, the
SELinux file context, the siprecctl alias left by older installers, the
temporary OL9 repo and the Go toolchain.

Recordings, encryption keys, certificates, config and logs are archived to a
tarball before anything is deleted, unless --no-backup is given.

Options:
  -n, --dry-run          Show what would be done without changing anything
  -y, --yes              Do not ask for confirmation
  -u, --user NAME        Account siprec was installed for (default: $SUDO_USER)
      --backup-dir DIR   Where to write the backup archive (default: that user's home)
      --no-backup        Delete recordings, keys, config and logs without archiving them
      --keep-go          Leave Go (/usr/local/go) and the Go caches installed
      --remove-packages  Also remove the build toolchain, codec headers, network
                         utils, EPEL and the CodeReady repo installed for siprec
  -h, --help             Show this help
EOF
}

DRY_RUN=false
ASSUME_YES=false
TARGET_USER="${SUDO_USER:-}"
BACKUP=true
BACKUP_DIR=""
KEEP_GO=false
REMOVE_PACKAGES=false

while [[ $# -gt 0 ]]; do
	case "$1" in
	-n | --dry-run) DRY_RUN=true ;;
	-y | --yes) ASSUME_YES=true ;;
	-u | --user)
		TARGET_USER="${2:?--user needs a name}"
		shift
		;;
	--backup-dir)
		BACKUP_DIR="${2:?--backup-dir needs a path}"
		shift
		;;
	--no-backup) BACKUP=false ;;
	--keep-go) KEEP_GO=true ;;
	--remove-packages) REMOVE_PACKAGES=true ;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		echo "Unknown option: $1" >&2
		usage >&2
		exit 2
		;;
	esac
	shift
done

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die() {
	printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2
	exit 1
}

# run prints the command instead of executing it in dry-run mode.
run() {
	if $DRY_RUN; then
		printf '  [dry-run] %s\n' "$*"
	else
		"$@"
	fi
}

as_user() { run sudo -u "$TARGET_USER" -H "$@"; }

confirm() {
	if $ASSUME_YES; then
		return 0
	fi
	local reply
	read -r -p "$1 [y/N] " reply
	[[ $reply =~ ^[Yy]([Ee][Ss])?$ ]]
}

# safe_rm deletes a path, refusing anything that would take a home or / with it.
safe_rm() {
	local path="$1"
	case "$path" in
	"" | / | /home | /home/ | "$TARGET_HOME" | "$TARGET_HOME/") die "Refusing to delete '$path'" ;;
	esac
	if [[ -e $path || -L $path ]]; then
		run rm -rf -- "$path"
	fi
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

[[ $EUID -eq 0 ]] || die "Run this script with sudo: sudo $0"
[[ -n $TARGET_USER ]] || die "Cannot tell which account siprec was installed for. Pass --user NAME."
id "$TARGET_USER" &>/dev/null || die "User '$TARGET_USER' does not exist."

TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
TARGET_GROUP="$(id -gn "$TARGET_USER")"
[[ -d $TARGET_HOME ]] || die "Home directory of '$TARGET_USER' ($TARGET_HOME) not found."

if [[ -r /etc/os-release ]]; then
	# shellcheck disable=SC1091
	. /etc/os-release
fi
os_major="${VERSION_ID:-}"
os_major="${os_major%%.*}"
if [[ ${ID:-} != ol || $os_major != 10 ]]; then
	warn "This script targets Oracle Linux 10; detected ${PRETTY_NAME:-an unknown OS}."
	confirm "Continue anyway?" || exit 1
fi

# Paths created by OL10_build_call-recording_server.sh
SERVICE=siprec
UNIT_FILE=/etc/systemd/system/siprec.service
DROPIN_DIR=/etc/systemd/system/siprec.service.d # created by `systemctl edit siprec`
SIPREC_DIR="$TARGET_HOME/siprec"
RELEASES_DIR="$TARGET_HOME/siprec-releases" # created by OL10_upgrade_call-recording_server.sh
SELINUX_PATH="$SIPREC_DIR/siprec"
SIPRECCTL_BIN=/usr/local/bin/siprecctl
CONFIG_DIR=/etc/siprec
ENV_FILE="$CONFIG_DIR/siprec.env"
LOG_DIR=/var/log/siprec
LOGROTATE_FILE=/etc/logrotate.d/siprec
TEMP_REPO=/etc/yum.repos.d/ol9-temp.repo
GO_ROOT=/usr/local/go
GO_PROFILE=/etc/profile.d/go.sh
GO_TARBALL=/tmp/go1.26.0.linux-amd64.tar.gz # left behind by older installer versions
BASHRC="$TARGET_HOME/.bashrc"

# Ports and paths come from the installer's env file, falling back to the defaults.
env_value() {
	if [[ -f $ENV_FILE ]]; then
		sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1
	fi
}
sip_ports="$(env_value PORTS)"
HTTP_PORT="$(env_value HTTP_PORT)"
HTTP_PORT="${HTTP_PORT:-8080}"
rtp_min="$(env_value RTP_PORT_MIN)"
rtp_max="$(env_value RTP_PORT_MAX)"
FIREWALL_PORTS=()
for port in ${sip_ports//,/ }; do
	FIREWALL_PORTS+=("$port/udp" "$port/tcp")
done
if ((${#FIREWALL_PORTS[@]} == 0)); then
	FIREWALL_PORTS=(5060/udp 5060/tcp 5061/udp 5061/tcp)
fi
# The API port is listed only to undo older installers that opened it to everyone.
FIREWALL_PORTS+=("$HTTP_PORT/tcp" "${rtp_min:-10000}-${rtp_max:-20000}/udp")

# Removed only with --remove-packages. git, curl, wget, tar, vim,
# ca-certificates and policycoreutils-python-utils are left alone: the system
# and dnf itself commonly depend on them.
BUILD_PACKAGES=(opus-devel bcg729-devel libuuid-devel gcc-c++ gcc make pkgconf-pkg-config traceroute tcpdump)

# Recordings go to ./recordings in the server's working directory unless
# RECORDING_DIR (env file) or the config points elsewhere. Encryption keys
# (./keys) and certificates (./certs) also live in the source tree; encrypted
# recordings are unreadable without them.
RECORDINGS_DIR="$SIPREC_DIR/recordings"
EXTERNAL_RECORDINGS=""
configured="$(env_value RECORDING_DIR)"
if [[ -z $configured && -f $CONFIG_DIR/config.yaml ]]; then
	configured="$(awk '
		/^recording:/ { in_rec = 1; next }
		/^[^[:space:]#]/ { in_rec = 0 }
		in_rec && $1 == "directory:" { gsub(/["'\'']/, "", $2); print $2; exit }
	' "$CONFIG_DIR/config.yaml")"
fi
case "$configured" in
"") ;;
/*)
	case "$configured" in
	"$SIPREC_DIR"/*) RECORDINGS_DIR="$configured" ;;
	*) EXTERNAL_RECORDINGS="$configured" ;;
	esac
	;;
*) RECORDINGS_DIR="$SIPREC_DIR/${configured#./}" ;;
esac

backup_candidates=("$RECORDINGS_DIR" "$SIPREC_DIR/keys" "$SIPREC_DIR/certs" "$CONFIG_DIR" "$LOG_DIR")
if [[ -n $EXTERNAL_RECORDINGS ]]; then
	backup_candidates+=("$EXTERNAL_RECORDINGS")
fi
backup_paths=()
for path in "${backup_candidates[@]}"; do
	if [[ -e $path ]]; then
		backup_paths+=("$path")
	fi
done

# ---------------------------------------------------------------------------
# Plan
# ---------------------------------------------------------------------------

log "IZI SIPREC uninstall plan for user '$TARGET_USER'$($DRY_RUN && echo ' (dry run)')"
echo "  - stop, disable and remove the '$SERVICE' systemd service"
if $BACKUP && ((${#backup_paths[@]})); then
	echo "  - archive to ${BACKUP_DIR:-$TARGET_HOME}/siprec-backup-<timestamp>.tar.gz:"
	for path in "${backup_paths[@]}"; do
		echo "      $path ($(du -sh "$path" 2>/dev/null | cut -f1))"
	done
elif ! $BACKUP && ((${#backup_paths[@]})); then
	echo "  - NO BACKUP: recordings, keys, config and logs will be lost"
fi
echo "  - delete $SIPREC_DIR, $RELEASES_DIR, $CONFIG_DIR, $LOG_DIR, $SIPRECCTL_BIN and $LOGROTATE_FILE"
echo "  - remove the SELinux file context for $SELINUX_PATH"
echo "  - close firewall ports ${FIREWALL_PORTS[*]} and rich rules for port $HTTP_PORT"
echo "    (check nothing else on this host uses them)"
echo "  - remove the siprecctl alias from $BASHRC, if an older installer added one"
echo "  - remove $TEMP_REPO"
if ! $KEEP_GO; then
	echo "  - remove Go ($GO_ROOT, $GO_PROFILE) and $TARGET_USER's Go module and build caches"
fi
if $REMOVE_PACKAGES; then
	echo "  - dnf remove: ${BUILD_PACKAGES[*]} (only those installed)"
	echo "  - remove oracle-epel-release-el10 and disable ol10_codeready_builder"
fi
if [[ -n $EXTERNAL_RECORDINGS ]]; then
	echo "  - recordings in $EXTERNAL_RECORDINGS are backed up but NOT deleted"
fi

if [[ -d $SIPREC_DIR/.git ]]; then
	changes="$(sudo -u "$TARGET_USER" git -C "$SIPREC_DIR" status --porcelain 2>/dev/null | grep -v -E '(^| )recordings/' || true)"
	if [[ -n $changes ]]; then
		warn "$SIPREC_DIR has local changes that will be lost (older installers changed go.mod/go.sum with 'go mod tidy'):"
		printf '%s\n' "$changes" | head -n 20 | sed 's/^/      /' >&2
	fi
fi

if pgrep -x siprec >/dev/null; then
	warn "siprec is running (PIDs: $(pgrep -x siprec | tr '\n' ' '))"
fi

echo
confirm "Proceed with the uninstall?" || {
	echo "Aborted, nothing changed."
	exit 1
}

# ---------------------------------------------------------------------------
# 1. Service
# ---------------------------------------------------------------------------

log "Stopping and removing the systemd service"
if systemctl is-active --quiet "$SERVICE"; then
	run systemctl stop "$SERVICE"
fi
if systemctl is-enabled --quiet "$SERVICE" 2>/dev/null; then
	run systemctl disable "$SERVICE"
fi
if [[ -f $UNIT_FILE ]]; then
	run rm -f "$UNIT_FILE"
fi
safe_rm "$DROPIN_DIR"
run systemctl daemon-reload
run systemctl reset-failed "$SERVICE" 2>/dev/null || true

if ! $DRY_RUN && pgrep -x siprec >/dev/null; then
	warn "siprec processes still running outside systemd: $(pgrep -x siprec | tr '\n' ' ')"
	if confirm "Terminate them?"; then
		pkill -x siprec || true
	fi
fi

# ---------------------------------------------------------------------------
# 2. Backup (before anything is deleted)
# ---------------------------------------------------------------------------

if $BACKUP && ((${#backup_paths[@]})); then
	BACKUP_DIR="${BACKUP_DIR:-$TARGET_HOME}"
	case "$BACKUP_DIR/" in
	"$SIPREC_DIR"/* | "$RELEASES_DIR"/* | "$CONFIG_DIR"/* | "$LOG_DIR"/*) die "--backup-dir must not be inside a directory this script deletes" ;;
	esac
	archive="$BACKUP_DIR/siprec-backup-$(date +%Y%m%d-%H%M%S).tar.gz"

	needed_kb="$(du -sck "${backup_paths[@]}" | tail -n1 | cut -f1)"
	if [[ -d $BACKUP_DIR ]]; then
		avail_kb="$(df -Pk "$BACKUP_DIR" | awk 'NR == 2 { print $4 }')"
		if ((avail_kb < needed_kb)); then
			die "Not enough space in $BACKUP_DIR for the backup (${needed_kb} KB needed, ${avail_kb} KB free). Use --backup-dir."
		fi
	fi

	log "Archiving recordings, keys, config and logs to $archive"
	relative_paths=()
	for path in "${backup_paths[@]}"; do
		relative_paths+=("${path#/}")
	done
	run mkdir -p "$BACKUP_DIR"
	run tar -czf "$archive" -C / "${relative_paths[@]}"
	run chown "$TARGET_USER:$TARGET_GROUP" "$archive"
	run chmod 600 "$archive" # recordings and keys are sensitive
fi

# ---------------------------------------------------------------------------
# 3. SELinux file context
# ---------------------------------------------------------------------------

log "Removing the SELinux file context"
# No `grep -q` here: it exits early and, with pipefail, the SIGPIPE it causes
# in semanage would make the test fail.
if command -v semanage &>/dev/null &&
	semanage fcontext -l -C 2>/dev/null | grep -F "$SELINUX_PATH" >/dev/null; then
	run semanage fcontext -d "$SELINUX_PATH"
else
	echo "  no local file context for $SELINUX_PATH"
fi

# ---------------------------------------------------------------------------
# 4. Firewall
# ---------------------------------------------------------------------------

log "Closing firewall ports"
firewall=()
if systemctl is-active --quiet firewalld; then
	firewall=(firewall-cmd --permanent)
elif command -v firewall-offline-cmd &>/dev/null; then
	firewall=(firewall-offline-cmd)
fi
if ((${#firewall[@]})); then
	for port in "${FIREWALL_PORTS[@]}"; do
		if "${firewall[@]}" --query-port="$port" &>/dev/null; then
			run "${firewall[@]}" --remove-port="$port"
		fi
	done
	# The installer opens the API to API_ALLOWED_CIDR with a rich rule.
	while IFS= read -r rule; do
		if [[ $rule == *"port=\"$HTTP_PORT\""* ]]; then
			run "${firewall[@]}" --remove-rich-rule="$rule"
		fi
	done < <("${firewall[@]}" --list-rich-rules 2>/dev/null || true)
	if [[ ${firewall[0]} == firewall-cmd ]]; then
		run firewall-cmd --reload
	fi
else
	warn "firewalld not found; skipping firewall cleanup"
fi

# ---------------------------------------------------------------------------
# 5. Files and directories
# ---------------------------------------------------------------------------

log "Deleting siprec files"
safe_rm "$SIPREC_DIR"
safe_rm "$RELEASES_DIR"
safe_rm "$CONFIG_DIR"
safe_rm "$LOG_DIR"
safe_rm "$SIPRECCTL_BIN"
safe_rm "$LOGROTATE_FILE"

# ---------------------------------------------------------------------------
# 6. siprecctl alias
# ---------------------------------------------------------------------------

log "Removing the siprecctl alias"
if [[ -f $BASHRC ]]; then
	if grep -E '^alias siprecctl=' "$BASHRC" >/dev/null; then
		run sed -i '/^alias siprecctl=/d' "$BASHRC"
	fi
	# The installer edited .bashrc with `sudo sed -i`, which leaves the file
	# owned by root; sed -i above does the same. Give it back to its owner.
	if $DRY_RUN || [[ $(stat -c %U "$BASHRC") != "$TARGET_USER" ]]; then
		run chown "$TARGET_USER:$TARGET_GROUP" "$BASHRC"
	fi
fi

# ---------------------------------------------------------------------------
# 7. Temporary OL9 repo
# ---------------------------------------------------------------------------

log "Removing the temporary OL9 repo"
safe_rm "$TEMP_REPO"

# ---------------------------------------------------------------------------
# 8. Go toolchain
# ---------------------------------------------------------------------------

if ! $KEEP_GO; then
	log "Removing Go and its caches"
	if [[ -x $GO_ROOT/bin/go ]]; then
		go_env() { sudo -u "$TARGET_USER" -H env PATH="$GO_ROOT/bin:/usr/bin:/bin" go env "$1"; }
		gopath="$(go_env GOPATH)"
		# The module cache is read-only on disk, so let go remove it.
		as_user env PATH="$GO_ROOT/bin:/usr/bin:/bin" go clean -modcache || warn "go clean -modcache failed"
		as_user env PATH="$GO_ROOT/bin:/usr/bin:/bin" go clean -cache || warn "go clean -cache failed"
		# Only remove GOPATH directories that are now empty: the user may keep
		# other Go work there.
		if [[ -n $gopath && $gopath == /* ]]; then
			safe_rm "$gopath/pkg/sumdb"
			for dir in "$gopath/pkg" "$gopath"; do
				if [[ -d $dir ]]; then
					run rmdir --ignore-fail-on-non-empty "$dir"
				fi
			done
		fi
	fi
	safe_rm "$GO_ROOT"
	safe_rm "$GO_PROFILE"
	safe_rm "$GO_TARBALL"
fi

# ---------------------------------------------------------------------------
# 9. Packages (opt-in)
# ---------------------------------------------------------------------------

if $REMOVE_PACKAGES; then
	log "Removing packages installed for siprec"
	dnf_flags=()
	if $ASSUME_YES; then
		dnf_flags+=(-y)
	fi

	installed=()
	for pkg in "${BUILD_PACKAGES[@]}"; do
		if rpm -q "$pkg" &>/dev/null; then
			installed+=("$pkg")
		fi
	done
	if ((${#installed[@]})); then
		run dnf remove "${dnf_flags[@]}" "${installed[@]}"
	fi

	if rpm -q oracle-epel-release-el10 &>/dev/null; then
		run dnf remove "${dnf_flags[@]}" oracle-epel-release-el10
	fi
	if dnf repolist --enabled 2>/dev/null | grep -E '^ol10_codeready_builder[[:space:]]' >/dev/null; then
		run dnf config-manager --disable ol10_codeready_builder
	fi
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------

echo
if $DRY_RUN; then
	log "Dry run finished; nothing was changed."
	exit 0
fi

log "IZI SIPREC has been uninstalled."
if [[ -n ${archive:-} ]]; then
	echo "  Backup: $archive"
fi
if [[ -n $EXTERNAL_RECORDINGS ]]; then
	echo "  Recordings left in place: $EXTERNAL_RECORDINGS"
fi
if ! $REMOVE_PACKAGES; then
	echo "  Packages were kept; rerun with --remove-packages to remove the build toolchain and codecs."
fi
echo "  Open a new shell (or run 'unalias siprecctl; hash -r') to drop the old alias and Go from the current session."
