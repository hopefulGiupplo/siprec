#!/usr/bin/env bash
#
# Upgrade an existing IZI SIPREC installation on Oracle Linux 10 from a tar of
# the repository, without internet access.
#
# The host must already have been set up by OL10_build_call-recording_server.sh:
# Go, the build prerequisites and the Go module cache are reused. Only the
# siprec and siprecctl binaries are replaced; config, env file, service unit,
# firewall and recordings are left as they are. The one exception: if the new
# release splits out SIPREC_ALLOW_MISSING_PARTICIPANTS and the env file enables
# SIPREC_FILL_MISSING_METADATA without it, the variable is added, so calls the
# old build accepted are not rejected after the upgrade.
#
# Run it as the account that owns the service:
#   ./OL10_upgrade_call-recording_server.sh siprec-<version>.tar.gz
#   ./OL10_upgrade_call-recording_server.sh --rollback
#
set -Eeuo pipefail
trap 'printf "\033[1;31mERROR:\033[0m failed at line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

usage() {
	cat <<'EOF'
Usage: ./OL10_upgrade_call-recording_server.sh [options] TARBALL
       ./OL10_upgrade_call-recording_server.sh [options] --rollback

Builds siprec from TARBALL (a tar of the repository, optionally compressed)
without network access, swaps in the new binaries and restarts the service.
If the new version does not become healthy, the previous binaries are put
back automatically. --rollback restores the binaries saved by the last upgrade.

If TARBALL.sha256 exists next to the tarball, the tarball is verified first.
If the new version needs Go modules that are not in this host's module cache,
run `go mod vendor` in the repository before creating the tar.

Options:
      --rollback   Restore the binaries that were running before the last upgrade
  -f, --force      Restart even if calls are being recorded (they will be cut)
      --keep N     Number of extracted releases to keep (default: 3)
  -h, --help       Show this help
EOF
}

ROLLBACK=false
FORCE=false
KEEP_RELEASES=3
TARBALL=""

while [[ $# -gt 0 ]]; do
	case "$1" in
	--rollback) ROLLBACK=true ;;
	-f | --force) FORCE=true ;;
	--keep)
		KEEP_RELEASES="${2:?--keep needs a number}"
		[[ $KEEP_RELEASES =~ ^[1-9][0-9]*$ ]] || {
			echo "--keep needs a positive number" >&2
			exit 2
		}
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	-*)
		echo "Unknown option: $1" >&2
		usage >&2
		exit 2
		;;
	*) TARBALL="$1" ;;
	esac
	shift
done

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die() {
	printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2
	exit 1
}

# ---------------------------------------------------------------------------
# Preflight: read the existing installation
# ---------------------------------------------------------------------------

[[ $EUID -ne 0 ]] || die "Run this as the account that owns the service, not as root."

UNIT_FILE=/etc/systemd/system/siprec.service
[[ -f $UNIT_FILE ]] || die "siprec is not installed here ($UNIT_FILE is missing). Run OL10_build_call-recording_server.sh first."

unit_value() { sed -n "s/^$1=//p" "$UNIT_FILE" | tail -n 1; }
SIPREC_DIR="$(unit_value WorkingDirectory)"
SERVICE_USER="$(unit_value User)"
ENV_FILE="$(unit_value EnvironmentFile)"
ENV_FILE="${ENV_FILE#-}" # systemd's "optional file" prefix

[[ $SERVICE_USER == "$USER" ]] || die "The service runs as '$SERVICE_USER'; run this script as that user."
[[ -x $SIPREC_DIR/siprec ]] || die "No siprec binary in $SIPREC_DIR."

HTTP_PORT=""
if [[ -n $ENV_FILE && -f $ENV_FILE ]]; then
	HTTP_PORT="$(sed -n 's/^HTTP_PORT=//p' "$ENV_FILE" | tail -n 1)"
fi
HTTP_PORT="${HTTP_PORT:-8080}"

GO_BIN=/usr/local/go/bin
SIPRECCTL_BIN=/usr/local/bin/siprecctl
RELEASES_DIR="$HOME/siprec-releases" # one extracted source tree per upgrade
PREVIOUS_DIR="$RELEASES_DIR/previous" # binaries to roll back to
CURRENT_FILE="$RELEASES_DIR/CURRENT"  # what is deployed now

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

active_calls() {
	curl -s --max-time 5 "http://127.0.0.1:$HTTP_PORT/health" |
		python3 -c 'import json, sys; print(json.load(sys.stdin)["system"]["active_calls"])' 2>/dev/null
}

# A restart drops every call being recorded, so refuse unless the server is idle.
check_idle() {
	if $FORCE; then
		return 0
	fi
	local calls
	calls="$(active_calls || true)"
	if [[ -z $calls ]]; then
		warn "Could not read the active call count (is siprec running?); continuing"
	elif ((calls > 0)); then
		die "$calls call(s) are being recorded and a restart would cut them. Retry when idle, or pass --force."
	fi
}

wait_healthy() {
	for _ in {1..15}; do
		if curl -fsS --max-time 2 "http://127.0.0.1:$HTTP_PORT/health/live" >/dev/null 2>&1; then
			return 0
		fi
		sleep 2
	done
	return 1
}

show_failure() {
	sudo systemctl status siprec --no-pager || true
	sudo journalctl -u siprec -n 50 --no-pager || true
}

# install_binaries DIR replaces the running binaries with DIR/siprec and
# DIR/siprecctl. The rename is atomic, so the running process is unaffected
# until the restart.
install_binaries() {
	local src="$1"
	install -m 0755 "$src/siprec" "$SIPREC_DIR/siprec.new"
	mv -f "$SIPREC_DIR/siprec.new" "$SIPREC_DIR/siprec"
	# A new file in a home directory is labelled user_home_t, which systemd
	# may not execute; restorecon applies the installer's bin_t rule.
	if command -v selinuxenabled >/dev/null && selinuxenabled; then
		sudo restorecon "$SIPREC_DIR/siprec"
	fi
	sudo install -m 0755 "$src/siprecctl" "$SIPRECCTL_BIN"
}

# ---------------------------------------------------------------------------
# Rollback
# ---------------------------------------------------------------------------

if $ROLLBACK; then
	[[ -x $PREVIOUS_DIR/siprec && -x $PREVIOUS_DIR/siprecctl ]] || die "No previous release saved in $PREVIOUS_DIR."
	check_idle
	log "Rolling back to: $(cat "$PREVIOUS_DIR/RELEASE" 2>/dev/null || echo 'the previous binaries')"
	install_binaries "$PREVIOUS_DIR"
	sudo systemctl restart siprec
	if ! wait_healthy; then
		show_failure
		die "siprec is not healthy after the rollback."
	fi
	cp -f "$PREVIOUS_DIR/RELEASE" "$CURRENT_FILE" 2>/dev/null || true
	log "Rolled back; siprec is healthy."
	exit 0
fi

# ---------------------------------------------------------------------------
# 1. Verify and extract the tarball
# ---------------------------------------------------------------------------

[[ -n $TARBALL ]] || {
	usage >&2
	exit 2
}
[[ -f $TARBALL ]] || die "Tarball not found: $TARBALL"
[[ -x $GO_BIN/go ]] || die "Go not found in $GO_BIN. Run OL10_build_call-recording_server.sh first."

TARBALL_SHA256="$(sha256sum "$TARBALL" | cut -d' ' -f1)"
if [[ -f $TARBALL.sha256 ]]; then
	expected="$(awk '{ print $1; exit }' "$TARBALL.sha256")"
	[[ $TARBALL_SHA256 == "$expected" ]] || die "Checksum mismatch for $TARBALL (expected $expected, got $TARBALL_SHA256)."
	log "Checksum verified"
else
	warn "No $TARBALL.sha256 found; skipping checksum verification"
fi

# Refuse before building, so a busy server does not cost a build for nothing.
check_idle

release_name="$(basename "$TARBALL")"
release_name="${release_name%.tgz}"
release_name="${release_name%%.tar*}"
stage="$RELEASES_DIR/$(date +%Y%m%d-%H%M%S)-$release_name"

fail_stage() {
	rm -rf "$stage"
	die "$@"
}

log "Extracting $TARBALL to $stage"
mkdir -p "$stage"
tar -xf "$TARBALL" -C "$stage" --no-same-owner || fail_stage "Could not extract $TARBALL."

# Accept both a tar of the repository root and one with a top-level folder.
# Check the root first: the repository has nested modules (test_tls/go.mod).
src=""
for candidate in "$stage" "$stage"/*/; do
	candidate="${candidate%/}"
	if [[ -f $candidate/go.mod ]] && grep -E '^module siprec-server$' "$candidate/go.mod" >/dev/null; then
		src="$candidate"
		break
	fi
done
[[ -n $src ]] || fail_stage "$TARBALL does not contain the siprec repository (no go.mod for module siprec-server)."
if [[ ! -f $src/vendor/modules.txt ]]; then
	warn "The tarball has no vendor/ folder; building from this host's Go module cache. Create tarballs with OL10_package_release.sh to include the modules."
fi

version="$(cat "$src/VERSION" 2>/dev/null || true)"
commit="$(git -C "$src" rev-parse --short HEAD 2>/dev/null || true)"

# ---------------------------------------------------------------------------
# 2. Build offline
# ---------------------------------------------------------------------------

# GOPROXY=off makes a missing module fail at once instead of trying the
# network; GOTOOLCHAIN=local stops Go from downloading a newer toolchain.
# A vendor/ directory in the tar is used automatically.
export PATH="$GO_BIN:$PATH" CGO_ENABLED=1 GOPROXY=off GOTOOLCHAIN=local

log "Building ${version:+v$version }${commit:+($commit) }with $(go env GOVERSION)"
if ! (cd "$src" && go build -o siprec ./cmd/siprec && go build -o siprecctl ./cmd/siprecctl); then
	fail_stage "Build failed. If it reports 'module lookup disabled by GOPROXY=off', this release needs Go modules that are not cached here: run 'go mod vendor' in the repository before creating the tar. If it reports that go.mod requires a newer Go, install that Go version first."
fi

# Without these libraries the server still runs but cannot decode the codec,
# so refuse rather than silently lose it.
for lib in libopus libbcg729; do
	if ! ldd "$src/siprec" | grep -F "$lib" >/dev/null; then
		fail_stage "The new build is not linked against $lib; the codec would not be decoded."
	fi
done

# Upstream builds no longer accept calls without participants just because
# SIPREC_FILL_MISSING_METADATA is on; that takes a separate variable. Older
# builds ignore it, so adding it is safe for --rollback too.
if [[ -n $ENV_FILE && -f $ENV_FILE ]] &&
	grep -F 'SIPREC_ALLOW_MISSING_PARTICIPANTS' "$src/pkg/config/config.go" >/dev/null 2>&1 &&
	grep -E '^SIPREC_FILL_MISSING_METADATA=true$' "$ENV_FILE" >/dev/null &&
	! grep -E '^SIPREC_ALLOW_MISSING_PARTICIPANTS=' "$ENV_FILE" >/dev/null; then
	log "Adding SIPREC_ALLOW_MISSING_PARTICIPANTS=true to $ENV_FILE"
	printf '%s\n' '# Accept calls that still have no participant after filling (no usable header)' \
		'SIPREC_ALLOW_MISSING_PARTICIPANTS=true' | sudo tee -a "$ENV_FILE" >/dev/null
fi

# ---------------------------------------------------------------------------
# 3. Swap binaries and restart, rolling back if unhealthy
# ---------------------------------------------------------------------------

log "Saving the running binaries to $PREVIOUS_DIR"
mkdir -p "$PREVIOUS_DIR"
cp -f "$SIPREC_DIR/siprec" "$PREVIOUS_DIR/siprec"
if [[ -x $SIPRECCTL_BIN ]]; then
	cp -f "$SIPRECCTL_BIN" "$PREVIOUS_DIR/siprecctl"
else
	# Older installers left siprecctl in the source tree.
	cp -f "$SIPREC_DIR/siprecctl" "$PREVIOUS_DIR/siprecctl"
fi
if [[ -f $CURRENT_FILE ]]; then
	cp -f "$CURRENT_FILE" "$PREVIOUS_DIR/RELEASE"
else
	echo "built by OL10_build_call-recording_server.sh" >"$PREVIOUS_DIR/RELEASE"
fi

check_idle # calls may have started during the build
log "Installing the new binaries and restarting siprec"
install_binaries "$src"
sudo systemctl restart siprec

if ! wait_healthy; then
	show_failure
	warn "The new version did not become healthy; restoring the previous binaries"
	install_binaries "$PREVIOUS_DIR"
	sudo systemctl restart siprec
	if wait_healthy; then
		die "Upgrade failed; the previous version is running again. The failed release is kept in $stage."
	fi
	show_failure
	die "Upgrade failed and the previous version is not healthy either; see the logs above."
fi

printf '%s%s%s sha256:%s deployed:%s\n' \
	"$(basename "$TARBALL")" "${version:+ v$version}" "${commit:+ ($commit)}" \
	"$TARBALL_SHA256" "$(date -Is)" >"$CURRENT_FILE"

# ---------------------------------------------------------------------------
# 4. Prune old releases (directory names start with a timestamp)
# ---------------------------------------------------------------------------

mapfile -t old_releases < <(find "$RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -name previous -printf '%f\n' |
	sort -r | tail -n +$((KEEP_RELEASES + 1)))
for dir in "${old_releases[@]}"; do
	rm -rf "${RELEASES_DIR:?}/$dir"
done

log "Upgrade complete: $(cat "$CURRENT_FILE")"
echo "  Roll back with: $0 --rollback"
