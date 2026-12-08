#!/usr/bin/env bash
set -euo pipefail
umask 022

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: $0 <version> [output-directory]" >&2
    exit 2
fi

version=${1#v}
output_dir=${2:-build/linux}
if [[ ! "$version" =~ ^[0-9][0-9A-Za-z.+-]*$ || "$version" == *- ]]; then
    echo "Invalid release version: $1" >&2
    exit 2
fi
# The Debian revision keeps any hyphens after the first one in the upstream version.
prerelease_separator='~'
debian_version="${version/-/$prerelease_separator}-1"

if [[ "$(uname -s)" != Linux ]]; then
    echo "Build the Debian package on Ubuntu 26.04 amd64." >&2
    exit 1
fi
source /etc/os-release
if [[ "$ID" != ubuntu || "$VERSION_ID" != 26.04 || "$(dpkg --print-architecture)" != amd64 ]]; then
    echo "Build the Debian package on Ubuntu 26.04 amd64." >&2
    exit 1
fi
dpkg --validate-version "$debian_version"

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
build_options=(--package-path "$root" --disable-automatic-resolution
    --scratch-path "${SWIFT_SCRATCH_PATH:-$root/.build}"
    --configuration release --static-swift-stdlib --product SlurmMonitorLinux)
swift build "${build_options[@]}"
binary="$(swift build "${build_options[@]}" --show-bin-path)/SlurmMonitorLinux"
stage="$(mktemp -d "$output_dir/.slurm-monitor.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
package="$stage/package"
app_id=org.slurmmonitor.SlurmMonitor
install -d "$package/DEBIAN"
sed "s/@VERSION@/$debian_version/" "$root/packaging/linux/control" > "$package/DEBIAN/control"
install -D -m 755 "$binary" "$package/usr/bin/SlurmMonitorLinux"
strip --strip-debug "$package/usr/bin/SlurmMonitorLinux"
# Static Swift keeps the package independent of the build toolchain.
dependencies="$(ldd "$package/usr/bin/SlurmMonitorLinux")"
if grep -E 'not found|libswift' <<< "$dependencies"; then
    echo "The release binary has unresolved or dynamic Swift dependencies." >&2
    exit 1
fi

install -D -m 644 "$root/packaging/linux/$app_id.desktop" \
    "$package/usr/share/applications/$app_id.desktop"
install -D -m 644 "$root/docs/images/app-icon.png" \
    "$package/usr/share/icons/hicolor/256x256/apps/$app_id.png"

artifact="SlurmMonitor-$version-ubuntu26.04-amd64.deb"
dpkg-deb --root-owner-group --build "$package" "$stage/$artifact"
mv -f "$stage/$artifact" "$output_dir/$artifact"
printf '%s\n' "$output_dir/$artifact"
