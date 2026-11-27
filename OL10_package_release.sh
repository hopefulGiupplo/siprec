#!/usr/bin/env bash
#
# Create an offline release tarball for OL10_upgrade_call-recording_server.sh.
#
# Run it from inside a clone of the siprec repository (https://github.com/loreste/siprec)
# on a machine with internet access and Go; the script itself can live
# anywhere. The tarball holds the committed source of REF plus every Go module
# it needs (vendor/), so the offline server does not depend on its module
# cache. A .sha256 file is written next to it.
#
#   cd ~/src/siprec && /path/to/OL10_package_release.sh [REF] [OUTPUT_DIR]   # defaults: HEAD, current directory
#
set -Eeuo pipefail
trap 'echo "ERROR: failed at line $LINENO: $BASH_COMMAND" >&2' ERR

ref="${1:-HEAD}"
out_dir="$(realpath "${2:-$PWD}")"

repo="$(git rev-parse --show-toplevel)"
if ! git -C "$repo" show "$ref:go.mod" 2>/dev/null | grep -E '^module siprec-server$' >/dev/null; then
	echo "ERROR: $repo at $ref is not the siprec repository; run this from inside a siprec clone" >&2
	exit 1
fi
commit="$(git -C "$repo" rev-parse --short "$ref^{commit}")"
version="$(git -C "$repo" show "$ref:VERSION" 2>/dev/null | tr -d '[:space:]' || true)"
name="siprec-${version:-dev}-$commit"
tarball="$out_dir/$name.tar.gz"

# git archive packs commits only; say so rather than silently leave changes out.
if [[ $ref == HEAD ]] && ! git -C "$repo" diff --quiet HEAD; then
	echo "WARN: uncommitted changes are not included; commit them first to ship them" >&2
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git -C "$repo" archive --prefix="$name/" "$ref" | tar -x -C "$work"
(cd "$work/$name" && go mod vendor)

mkdir -p "$out_dir"
tar -czf "$tarball" -C "$work" "$name"
(cd "$out_dir" && sha256sum "$name.tar.gz" >"$name.tar.gz.sha256")

echo "Created $tarball ($(du -h "$tarball" | cut -f1)) and $name.tar.gz.sha256"
echo "Copy both to the server and run: ./OL10_upgrade_call-recording_server.sh $name.tar.gz"
