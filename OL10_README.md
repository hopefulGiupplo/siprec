# IZI SIPREC Server Quick Start on Oracle Linux 10

> An open-source SIPREC recording server written in Go. Point your SBC at it, get recordings out.

This guide adapts the project’s standard quick start for Oracle Linux 10. It assumes a fresh or lightly managed OL10 system with `sudo` access and a working network path from your SIPREC source (Oracle SBC, Cisco CUBE, Avaya, etc.) to the host.

## Overview

IZI SIPREC is a Session Recording Server (SRS) that implements RFC 7865/7866. It accepts SIPREC sessions from SBCs and PBXs, captures RTP media, and writes recordings to disk or cloud storage. It can also transcribe calls in real time, detect PII, encrypt stored recordings, and export analytics to Elasticsearch or message queues.

The server auto-detects which vendor sent the INVITE and extracts vendor-specific metadata such as Oracle UCID, Cisco GUID, and Avaya UCID without any extra configuration.

## Requirements

- Oracle Linux 10
- `sudo` privileges
- Internet access to download dependencies and the project source
- A reachable SIP port (default: 5060 UDP/TCP)
- A usable RTP port range for recorded streams

## Install dependencies

Oracle Linux 10 uses `dnf`. The package name `epel-release` is not the correct Oracle Linux 10 package; the repository package is `oracle-epel-release-el10`. I validated the Oracle package catalog and confirmed that `oracle-epel-release-el10` is the real OL10 package name.

```bash
sudo dnf update -y
sudo dnf install -y oracle-epel-release-el10

sudo dnf install -y \
  git curl wget gcc gcc-c++ make pkgconf-pkg-config \
  libuuid-devel ca-certificates
```

For the codec libraries used by SIPREC builds, try the EPEL packages next:

```bash
sudo dnf install -y opus-devel bcg729-devel
```

If `bcg729-devel` is not available in your mirror, build it from source instead:

```bash
cd /tmp
git clone https://gitlab.linphone.org/BC/public/bcg729.git
cd bcg729
cmake .
make -j"$(nproc)"
sudo make install
sudo ldconfig
```

### Go toolchain

This project’s repo requires Go 1.26+ (`go.mod` is set to `go 1.26.0`). Install the official Go toolchain directly to avoid older distro packages:

```bash
cd /tmp
wget https://go.dev/dl/go1.26.0.linux-amd64.tar.gz
sudo rm -rf /usr/local/go
sudo tar -C /usr/local -xzf go1.26.0.linux-amd64.tar.gz

cat <<'EOF' | sudo tee /etc/profile.d/go.sh
export PATH=/usr/local/go/bin:$PATH
EOF
source /etc/profile.d/go.sh

go version
```

If your OL10 image already has a compatible Go toolchain, you can skip this step; otherwise the tarball install above is the most reliable approach.

## Clone and build

```bash
git clone https://github.com/loreste/siprec.git
cd siprec

go mod tidy

go build -o siprec ./cmd/siprec
```

Or run directly from source:

```bash
go run ./cmd/siprec
```

The default server binds SIP on `0.0.0.0:5060` and HTTP on `:8080` unless overridden by config or environment variables.

## Configure firewall

Oracle Linux 10 typically uses `firewalld`. Open the necessary ports:

```bash
sudo firewall-cmd --permanent --add-port=5060/udp
sudo firewall-cmd --permanent --add-port=5060/tcp
sudo firewall-cmd --permanent --add-port=5061/tcp
sudo firewall-cmd --permanent --add-port=8080/tcp
sudo firewall-cmd --reload
```

If your SIPREC source sends RTP on a custom range, also open the RTP ports you plan to use. For example:

```bash
sudo firewall-cmd --permanent --add-port=16384-32768/udp
sudo firewall-cmd --reload
```

## Start the server

```bash
./siprec
```

To keep it running in the background, use a separate systemd unit or a process supervisor. A minimal systemd service can look like this:

The example below is for a binary kept in your home directory. Replace `your-user` with the actual account name in both the path and the `User`/`Group` settings. Do not use this example with the repository's `/opt/siprec-server/siprec-server` unit; that unit expects the binary and its directories to be installed under `/opt` and runs as the dedicated `siprec` account.

```bash
sudo tee /etc/systemd/system/siprec.service > /dev/null <<'EOF'
[Unit]
Description=SIPREC Recording Server
After=network.target

[Service]
Type=simple
User=your-user
Group=your-user
WorkingDirectory=/home/your-user/siprec
ExecStart=/home/your-user/siprec/siprec
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now siprec
sudo systemctl status siprec --no-pager
```

## Docker deployment

If you prefer containerized deployment on Oracle Linux 10, use Docker or Podman with the project’s provided compose files.

```bash
cd siprec

docker-compose up -d
```

or:

```bash
docker build -t siprec .
docker run -p 5060:5060/udp -p 8080:8080 siprec
```

For development environments, the repository includes a compose file that adds Redis support:

```bash
cd siprec
docker-compose -f docker-compose.dev.yml up -d
```

## CLI tool

The project includes `siprecctl`, which gives you command-line control over a running server.

```bash
go build -o siprecctl ./cmd/siprecctl

./siprecctl health
./siprecctl sessions list
./siprecctl pause <call-id>
./siprecctl resume <call-id>
./siprecctl resources
```

Useful commands:

```bash
./siprecctl health
./siprecctl stats
./siprecctl sessions list
./siprecctl sessions get <call-id>
./siprecctl sessions terminate <call-id>
./siprecctl pause <call-id>
./siprecctl resume <call-id>
./siprecctl config generate -f yaml -o config.yaml
```

To connect to a non-local server:

```bash
./siprecctl -s http://192.168.1.100:8080 health
```

## Configuration

Configuration is layered, with later sources overriding earlier ones:

1. Built-in defaults
2. `.env` file
3. YAML or JSON config file
4. Environment variables

### Copy example config

```bash
cp config.example.yaml config.yaml
```

Then start the server:

```bash
./siprec
```

You can also point to a config location explicitly:

```bash
export CONFIG_FILE=/etc/siprec/config.yaml
./siprec
```

The server checks for config files in this order:

- `$CONFIG_FILE`
- `./config.yaml` or `./config.yml` or `./config.json`
- `/etc/siprec/config.yaml`
- `$HOME/.siprec/config.yaml`

### Common environment variables

```bash
export SIP_HOST=0.0.0.0
export PORTS=5060,5061
export HTTP_PORT=8080
export RECORDING_DIR=./recordings
```

The project also supports STT and cloud integrations through environment variables such as:

```bash
export DEEPGRAM_API_KEY=your-api-key
export GOOGLE_APPLICATION_CREDENTIALS=/path/to/credentials.json
export REDIS_PASSWORD=your-password
```

## Typical first test

After the server is running, start a SIPREC call from an SBC or test tool and verify the service is listening:

```bash
curl -s http://127.0.0.1:8080/health
```

You should see a health response if the server is running. For a more complete operational check, use:

```bash
./siprecctl health
./siprecctl stats
```

## Notes for Oracle Linux 10

- `dnf` is the package manager you will use for installs and maintenance.
- `firewalld` is the default choice for open ports.
- SELinux may block certain services or file paths depending on your deployment; if needed, add the proper `http_port_t` / `sip_port_t` policy adjustments or set the service to run in a permissive environment during initial validation.
- For production deployments, store the server config under `/etc/siprec/` and run the binary as a dedicated service user instead of directly from a developer shell.

## Next steps

- Review the full project documentation in the repository.
- Read [docs/vendor-integration.md](docs/vendor-integration.md) for Oracle, Cisco, Avaya, and other vendor metadata behavior.
- Review [docs/installation.md](docs/installation.md) for platform-specific deployment guidance.
- Use [config.example.yaml](config.example.yaml) as the starting point for production configuration.

## Summary

On Oracle Linux 10, the project is straightforward to build from source with `dnf`, `gcc`, `pkgconf`, and a recent Go toolchain. Once the binary is built, the server is started in the same way as on other Linux platforms: configure ports, run the binary, and point your SIPREC-capable SBC at it.
