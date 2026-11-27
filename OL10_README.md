# IZI SIPREC on Oracle Linux 10

How to install, upgrade and remove our build of the IZI SIPREC recording server on Oracle Linux 10.

The scripts build the upstream code from [loreste/siprec](https://github.com/loreste/siprec), unmodified. Our missing-metadata feature was merged upstream in v1.3.5: with `SIPREC_FILL_MISSING_METADATA=true` and `SIPREC_ALLOW_MISSING_PARTICIPANTS=true`, an INVITE whose SIPREC metadata lacks a session ID or participants is completed or accepted instead of rejected (details in [Missing metadata](#missing-metadata)). Don't deploy an upstream ref older than v1.3.5: it ignores both variables. Upstream's own manual guide for this platform is [docs/oracle-linux-10.md](https://github.com/loreste/siprec/blob/main/docs/oracle-linux-10.md).

## Scripts

| Script | Runs on | Needs internet | Purpose |
|---|---|---|---|
| `OL10_build_call-recording_server.sh` | the server, as the service user | yes | First install. Re-run it to update an online server. |
| `OL10_package_release.sh` | any connected machine with git and Go | yes | Builds the release tarball for offline upgrades. |
| `OL10_upgrade_call-recording_server.sh` | the server, as the service user | no | Upgrades an installed server from that tarball, or rolls back. |
| `OL10_uninstall_call-recording_server.sh` | the server, with `sudo` | no | Removes the installation. Backs up recordings first. |

## Install

Needs internet access to the OL10, EPEL, CodeReady and OL9 developer EPEL repos, go.dev, GitHub and proxy.golang.org.

1. Log in as the account that will own the service. Don't use root: the service runs as this user from `~/siprec`.
2. Review the settings block at the top of `OL10_build_call-recording_server.sh`:
   - `SIPREC_REF`: the branch or tag to build. The default is `main`, which follows upstream as it moves; set a release tag (e.g. `v1.3.5`) to get the same build on every server and every re-run. Re-running the installer on a server first installed from the hopefulGiupplo fork switches its checkout to `SIPREC_REPO`.
   - `API_ALLOWED_CIDR`: the network allowed to reach the REST API, e.g. `10.0.0.0/8`. Leave it empty to reach the API only from the server itself.
   - `SIP_PORTS`, `HTTP_PORT`, `RTP_PORT_MIN`/`RTP_PORT_MAX`: change these only if the defaults (5060/5061, 8080, 10000–20000) clash with something.
3. Run it:
   ```bash
   ./OL10_build_call-recording_server.sh
   ```
   It installs the packages and Go, builds `siprec` and `siprecctl`, writes the config, opens the firewall, and starts the service. It finishes by checking `/health/live`, and prints the service logs if that check fails.
4. Check that it's running:
   ```bash
   siprecctl health
   tail -f /var/log/siprec/siprec.log
   ```
5. Point the SBC's SIPREC recording destination at the server, on UDP or TCP 5060.

## Configure

Settings come from environment variables in `/etc/siprec/siprec.env`. They override `/etc/siprec/config.yaml`, and many YAML keys with an underscore in their name (`combine_legs`, `output_file`, …) are currently not read from the file at all. So configure through environment variables, not YAML.

| Variable | Our value | Meaning |
|---|---|---|
| `SIPREC_FILL_MISSING_METADATA` | `true` | Complete incomplete SIPREC metadata instead of rejecting the call |
| `SIPREC_ALLOW_MISSING_PARTICIPANTS` | `true` | Accept a call that still has no participant after that |
| `RECORDING_COMBINE_LEGS` | `false` | One recording file per call leg |
| `RECORDING_DIR` | `~/siprec/recordings` | Where recordings are written |
| `LOG_OUTPUT_FILE` | `/var/log/siprec/siprec.log` | Log file, rotated daily and kept 14 days |
| `PORTS`, `HTTP_PORT`, `RTP_PORT_MIN/MAX` | from the installer settings | SIP, API and media ports |

The installer rewrites `siprec.env` on every run. Put lasting changes in a systemd drop-in instead; they survive re-installs and upgrades:

```bash
sudo systemctl edit siprec     # add e.g.:  [Service]  Environment=LOG_LEVEL=debug
sudo systemctl restart siprec
```

All variables are listed in upstream's [docs/configuration.md](https://github.com/loreste/siprec/blob/main/docs/configuration.md).

### Missing metadata

With `SIPREC_FILL_MISSING_METADATA=true`, the server fills gaps instead of rejecting the call. It never overwrites values that are present.

- **Missing session ID:** the SIP `Call-ID` is used. It stays the same for the whole call, including re-INVITEs and UPDATEs. If the metadata has several `<session>` elements and none has an ID, nothing is filled and the call is rejected, because the server can't tell which one is being recorded.
- **No participants:** a participant is taken from the `X-Calling-Participant` header. The header must appear exactly once and hold one SIP address or a global phone number, e.g. `"Alice" <sip:alice@example.com>`, `sip:1001@pbx.example.com` or `tel:+15551234567`. A bare extension (`1001`), a local number (`tel:1001`) or a repeated header is ignored. `From` and `P-Asserted-Identity` usually identify the SBC rather than a call party, so they aren't used. If you need a participant, set the header with an SBC header-manipulation rule.
- **Still no participant:** with `SIPREC_ALLOW_MISSING_PARTICIPANTS=true`, the call is recorded with no participants. Without it, the call is rejected with `400`. The two variables are independent: this one also applies when filling is off.

Calls completed this way are logged with the warning `Completed incomplete SIPREC metadata from SIP signalling`, and their session metadata carries `metadata_filled_fields` (e.g. `session_id,participant`). A participant taken from the header is marked as not recording-aware and without consent, since the SRC didn't vouch for it.

## Upgrade (offline)

For servers without internet access. Only the `siprec` and `siprecctl` binaries change; config, the service unit, the firewall and recordings stay as they are. The one exception: if `siprec.env` has `SIPREC_FILL_MISSING_METADATA=true` but no `SIPREC_ALLOW_MISSING_PARTICIPANTS` line, and the new release supports that variable, the upgrade adds `SIPREC_ALLOW_MISSING_PARTICIPANTS=true`. Servers installed before the move to upstream would otherwise start rejecting calls without participants.

1. **On a connected machine**, inside a clone of [loreste/siprec](https://github.com/loreste/siprec), package the ref to deploy:
   ```bash
   git clone https://github.com/loreste/siprec.git && cd siprec
   /path/to/OL10_package_release.sh v1.3.5    # or any ref; produces siprec-<version>-<commit>.tar.gz and .sha256
   ```
   The script packages the repository in the current directory and refuses to run anywhere else. The tarball contains the source plus every Go module it needs, so the server doesn't need any modules cached. Only committed changes are included.
2. Copy both files to the server, into the same directory.
3. **On the server**, as the service user, wait for an idle moment and run:
   ```bash
   ./OL10_upgrade_call-recording_server.sh siprec-<version>-<commit>.tar.gz
   ```
   The script then:
   - verifies the checksum;
   - refuses while calls are being recorded, because a restart cuts them;
   - builds offline;
   - swaps the binaries and restarts the service.

   If the new version doesn't become healthy within 30 seconds, it puts the old binaries back by itself.
4. Check `siprecctl health`. The deployed release is recorded in `~/siprec-releases/CURRENT`.

To go back to the previous version:
```bash
./OL10_upgrade_call-recording_server.sh --rollback
```

| Option | Effect |
|---|---|
| `--force` | Restart even while calls are being recorded (they are cut) |
| `--keep N` | Keep N extracted releases in `~/siprec-releases` (default 3) |

The server must have been installed once with the online installer, because the upgrade reuses its Go toolchain and build packages. If a release needs a newer Go than the server has, the build stops and says so; install that Go version first.

Servers **with** internet access can simply re-run `OL10_build_call-recording_server.sh`.

## Uninstall

1. Preview what will be removed:
   ```bash
   sudo ./OL10_uninstall_call-recording_server.sh --dry-run
   ```
2. Run it and confirm:
   ```bash
   sudo ./OL10_uninstall_call-recording_server.sh
   ```
   Before anything is deleted, it saves recordings, encryption keys, certificates, config and logs to `~/siprec-backup-<timestamp>.tar.gz`. That file is readable only by you, and the script checks there's enough disk space first. It then removes the service, binaries, `~/siprec`, `~/siprec-releases`, `/etc/siprec`, `/var/log/siprec`, the firewall rules, the SELinux label, the temporary OL9 repo file and Go.

| Option | Effect |
|---|---|
| `--keep-go` | Keep Go. Combined with the default (no `--remove-packages`), only siprec itself is removed. |
| `--remove-packages` | Also remove the build tools, codec headers, EPEL and the CodeReady repo. `git`, `curl`, `tar`, `vim` and `ca-certificates` are always kept. |
| `--backup-dir DIR` | Write the backup somewhere other than your home directory |
| `--no-backup` | Delete recordings without a backup |
| `-y` | Don't ask for confirmation |

Keep the backup: encrypted recordings can't be read without the keys inside it.

## Where things are

| Path | Contents |
|---|---|
| `~/siprec/` | Source checkout, the `siprec` binary, and the service's working directory |
| `~/siprec/recordings/`, `~/siprec/keys/` | Recordings, and encryption keys if encryption is enabled |
| `~/siprec-releases/` | Extracted offline releases, `CURRENT`, and `previous/` (rollback binaries) |
| `/usr/local/bin/siprecctl` | Admin CLI |
| `/etc/siprec/siprec.env`, `/etc/siprec/config.yaml` | Configuration |
| `/etc/systemd/system/siprec.service` | Service unit; local overrides go in `siprec.service.d/` |
| `/var/log/siprec/siprec.log` | Log file (rotation rule: `/etc/logrotate.d/siprec`) |

## Troubleshooting

| Symptom | Check |
|---|---|
| Service doesn't start | `sudo journalctl -u siprec -n 50`. If it says "Permission denied" on the binary, SELinux lost the label: `sudo restorecon -v ~/siprec/siprec` |
| Calls rejected with `400 Invalid SIPREC metadata` | The log shows which field failed and the raw XML. Check that `siprec.env` has both `SIPREC_FILL_MISSING_METADATA=true` and `SIPREC_ALLOW_MISSING_PARTICIPANTS=true`, and that the build is v1.3.5 or later: `git -C ~/siprec describe --tags` after an online install, `cat ~/siprec-releases/CURRENT` after an offline upgrade |
| API unreachable from another host | That's intended; set `API_ALLOWED_CIDR` in the installer and re-run it |
| Upgrade build fails with `module lookup disabled by GOPROXY=off` | The tarball wasn't made with `OL10_package_release.sh` and lacks `vendor/` |
| Upgrade refuses: calls are being recorded | Retry when idle, or pass `--force` |
| A `config.yaml` change has no effect | The key isn't read from YAML; set the matching environment variable instead (see [Configure](#configure)) |
