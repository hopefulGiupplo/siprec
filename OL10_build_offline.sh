#!/usr/bin/env bash
#
# Build and install the IZI SIPREC call-recording server on Oracle Linux 10.
#
# Run it as the (non-root) account that will own the service; it calls sudo
# where needed. It is safe to re-run: it updates the checkout, rebuilds, and
# restarts the service. Undo it with OL10_uninstall_call-recording_server.sh.
#
set -Eeuo pipefail
trap 'echo "ERROR: failed at line $LINENO: $BASH_COMMAND" >&2' ERR

# --- Settings ----------------------------------------------------------------
SIP_PORTS="5060,5061" # SIP listen ports, opened for UDP and TCP
HTTP_PORT=8080        # REST API and metrics
API_ALLOWED_CIDR=""   # network allowed to reach the API, e.g. "10.0.0.0/8"; empty = this host only
RTP_PORT_MIN=10000
RTP_PORT_MAX=20000

SIPREC_DIR="$HOME/siprec"
CONFIG_DIR=/etc/siprec
LOG_DIR=/var/log/siprec
ENV_FILE="$CONFIG_DIR/siprec.env"
UNIT_FILE=/etc/systemd/system/siprec.service
# -----------------------------------------------------------------------------

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die() {
	printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2
	exit 1
}

[[ $EUID -ne 0 ]] || die "Run this as the account that will own the service, not as root."
GROUP="$(id -gn)"

# --- 1. Source and build -------------------------------------------------------

if [[ -d $SIPREC_DIR/.git ]]; then
	log "Source repo exists, proceeding to install version $(cat "$SIPREC_DIR/VERSION" 2>/dev/null), commit $(git -C "$SIPREC_DIR" rev-parse HEAD 2>/dev/null)"
else
	die "Source repo $SIPREC_DIR does not exist."
fi

log "Building siprec and siprecctl"
cd "$SIPREC_DIR"
# The Opus and G.729 decoders are only compiled with cgo.
export CGO_ENABLED=1
go build -o siprec ./cmd/siprec
go build -o siprecctl ./cmd/siprecctl

for lib in libopus libbcg729; do
	if ! ldd ./siprec | grep -F "$lib" >/dev/null; then
		warn "siprec is not linked against $lib; that codec will not be decoded"
	fi
done

sudo install -m 0755 siprecctl /usr/local/bin/siprecctl
# Earlier versions of this script aliased siprecctl in .bashrc.
if [[ -f ~/.bashrc ]] && grep -E '^alias siprecctl=' ~/.bashrc >/dev/null; then
	sed -i '/^alias siprecctl=/d' ~/.bashrc
fi

mkdir -p "$SIPREC_DIR/recordings"

# --- 2. SELinux ----------------------------------------------------------------

# systemd may only execute binaries labelled bin_t, and files in a home
# directory are labelled user_home_t.
if command -v selinuxenabled >/dev/null && selinuxenabled; then
	log "Labelling the siprec binary for SELinux"
	if sudo semanage fcontext -l -C | grep -F "$SIPREC_DIR/siprec " >/dev/null; then
		sudo semanage fcontext -m -t bin_t "$SIPREC_DIR/siprec"
	else
		sudo semanage fcontext -a -t bin_t "$SIPREC_DIR/siprec"
	fi
	sudo restorecon -v "$SIPREC_DIR/siprec"
fi

# --- 3. Configuration ----------------------------------------------------------

log "Writing configuration to $CONFIG_DIR"
sudo install -d -m 0755 "$CONFIG_DIR"
sudo install -d -m 0755 -o "$USER" -g "$GROUP" "$LOG_DIR"

# Keep local edits to config.yaml across re-runs.
if [[ ! -f $CONFIG_DIR/config.yaml ]]; then
	sudo install -m 0644 config.example.yaml "$CONFIG_DIR/config.yaml"
fi

# Environment variables override config.yaml. They are used here because most
# YAML keys with an underscore (combine_legs, output_file, ...) are currently
# not read from the file.
sudo tee "$ENV_FILE" >/dev/null <<EOF
# Managed by OL10_build_call-recording_server.sh and overwritten on every run.
# Put local overrides in a drop-in instead: sudo systemctl edit siprec
CONFIG_FILE=$CONFIG_DIR/config.yaml

# SIP and media
PORTS=$SIP_PORTS
RTP_PORT_MIN=$RTP_PORT_MIN
RTP_PORT_MAX=$RTP_PORT_MAX
HTTP_PORT=$HTTP_PORT

# Recording: one file per leg, kept in the service's working directory
RECORDING_DIR=$SIPREC_DIR/recordings
RECORDING_COMBINE_LEGS=false

# Complete rs-metadata that lacks a session ID (from the SIP Call-ID) or
# participants (from the X-Calling-Participant header) instead of rejecting it
SIPREC_FILL_MISSING_METADATA=true
# Accept calls that still have no participant after that (no usable header)
SIPREC_ALLOW_MISSING_PARTICIPANTS=true

# Logging
LOG_OUTPUT_FILE=$LOG_DIR/siprec.log
EOF
sudo chmod 0644 "$ENV_FILE"

# The server keeps the log file open, so rotate in place.
sudo tee /etc/logrotate.d/siprec >/dev/null <<EOF
$LOG_DIR/*.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    su $USER $GROUP
}
EOF

# --- 6. systemd service --------------------------------------------------------

log "Installing the systemd service"
sudo tee "$UNIT_FILE" >/dev/null <<EOF
[Unit]
Description=IZI SIPREC Recording Server
# The external IP is discovered via STUN at startup.
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=$USER
Group=$GROUP
WorkingDirectory=$SIPREC_DIR
EnvironmentFile=$ENV_FILE
ExecStart=$SIPREC_DIR/siprec
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# --- 7. Firewall ---------------------------------------------------------------

if systemctl is-active --quiet firewalld; then
	log "Configuring the firewall"
	IFS=, read -ra sip_ports <<<"$SIP_PORTS"
	for port in "${sip_ports[@]}"; do
		sudo firewall-cmd -q --permanent --add-port="$port/udp" --add-port="$port/tcp"
	done
	sudo firewall-cmd -q --permanent --add-port="$RTP_PORT_MIN-$RTP_PORT_MAX/udp"

	# The API (config, sessions, pause/resume) must not be open to everyone.
	# siprecctl on this host reaches it over localhost without any rule.
	if sudo firewall-cmd -q --permanent --query-port="$HTTP_PORT/tcp"; then
		sudo firewall-cmd -q --permanent --remove-port="$HTTP_PORT/tcp"
	fi
	if [[ -n $API_ALLOWED_CIDR ]]; then
		sudo firewall-cmd -q --permanent \
			--add-rich-rule="rule family=\"ipv4\" source address=\"$API_ALLOWED_CIDR\" port port=\"$HTTP_PORT\" protocol=\"tcp\" accept"
	fi
	sudo firewall-cmd -q --reload
else
	warn "firewalld is not running; open SIP ($SIP_PORTS udp/tcp) and RTP ($RTP_PORT_MIN-$RTP_PORT_MAX/udp) yourself"
fi

# --- 8. Start ------------------------------------------------------------------

log "Starting siprec"
sudo systemctl daemon-reload
sudo systemctl enable siprec
sudo systemctl restart siprec

for _ in {1..15}; do
	if curl -fsS "http://127.0.0.1:$HTTP_PORT/health/live" >/dev/null 2>&1; then
		log "siprec is up: SIP on $SIP_PORTS, API on 127.0.0.1:$HTTP_PORT, logs in $LOG_DIR/siprec.log"
		exit 0
	fi
	sleep 2
done

sudo systemctl status siprec --no-pager || true
sudo journalctl -u siprec -n 50 --no-pager || true
die "siprec did not become healthy within 30 seconds"
