#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'Slurm Monitor installer: %s\n' "$*" >&2
    exit 1
}

usage() {
    printf 'Usage: bash install.sh [vVERSION]\n'
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
esac
[[ $# -le 1 ]] || fail "Expected at most one release tag."
tag=${1:-}
if [[ -n "$tag" ]]; then
    [[ "$tag" == v* ]] || tag="v$tag"
    [[ "$tag" =~ ^v[0-9][0-9A-Za-z.+-]*$ ]] || fail "Invalid release tag: $tag"
fi

system=$(uname -s)
case "$system" in
    Linux)
        arch=$(uname -m)
        [[ "$arch" == x86_64 ]] || fail "Unsupported Linux architecture: $arch. The Ubuntu package requires amd64."
        command -v apt >/dev/null || fail "APT is required to install the Ubuntu package."
        if [[ $(dpkg --print-architecture) != amd64 ]]; then
            fail "The Ubuntu package requires an amd64 APT installation."
        fi
        distro=$(awk -F= '$1 == "ID" {gsub(/"/, "", $2); print $2}' /etc/os-release 2>/dev/null || :)
        version=$(awk -F= '$1 == "VERSION_ID" {gsub(/"/, "", $2); print $2}' /etc/os-release 2>/dev/null || :)
        if [[ "$distro" != ubuntu || "$version" != 26.04 ]]; then
            printf 'Warning: this package targets Ubuntu 26.04, found %s %s. Continuing with APT.\n' \
                "${distro:-unknown}" "${version:-unknown}" >&2
        fi
        suffix='ubuntu26[.]04-amd64[.]deb'
        ;;
    Darwin) suffix='macOS[.]dmg' ;;
    *) fail "Unsupported operating system: $system." ;;
esac

command -v curl >/dev/null || fail "curl is required."
if command -v sha256sum >/dev/null; then
    hash=(sha256sum)
elif command -v shasum >/dev/null; then
    hash=(shasum -a 256)
else
    fail "sha256sum or shasum is required."
fi

as_admin() {
    if [[ $(id -u) == 0 ]]; then
        "$@"
    else
        command -v sudo >/dev/null || fail "sudo is required to install into this location."
        sudo "$@"
    fi
}

mac_write() {
    if [[ -w "$install_dir" ]]; then
        "$@"
    else
        as_admin "$@"
    fi
}

work=$(mktemp -d "${TMPDIR:-/tmp}/slurm-monitor-install.XXXXXXXX") || fail "Could not create a temporary directory."
mountpoint="$work/mount"
mounted=false
stage=''
destination=''
cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n "$stage" ]]; then
        if { mac_write /bin/test -e "$stage/previous.app" || mac_write /bin/test -L "$stage/previous.app"; } &&
           [[ ! -e "$destination" && ! -L "$destination" ]]; then
            if ! mac_write mv "$stage/previous.app" "$destination"; then
                printf 'Could not restore the previous app. Its backup is at %s/previous.app\n' "$stage" >&2
                stage=''
                status=1
            fi
        fi
        if [[ -n "$stage" ]]; then
            mac_write rm -rf "$stage" || status=1
        fi
    fi
    if "$mounted" && ! hdiutil detach "$mountpoint" >/dev/null; then
        printf 'Could not detach the disk image at %s\n' "$mountpoint" >&2
        exit 1
    fi
    rm -rf "$work" || status=1
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

repo=leihanchen/compute_canda_job_monitor
api=${SLURM_MONITOR_RELEASE_API:-https://api.github.com/repos/$repo/releases}
protocols='=https'
if [[ -n "${SLURM_MONITOR_RELEASE_API:-}" ]]; then
    protocols='=https,http'
fi
endpoint=latest
[[ -z "$tag" ]] || endpoint="tags/$tag"

download() {
    local url=$1 output=$2 kind=$3
    curl --fail --silent --show-error --location --proto "$protocols" --proto-redir "$protocols" \
        --connect-timeout 15 --retry 2 --output "$output" "$url" ||
        fail "Could not download $kind. Check the network connection and release availability."
}

download "${api%/}/$endpoint" "$work/release.json" "release metadata ($endpoint)"

# Read JSON string tokens, so whitespace and quoted release notes do not affect matching.
asset_urls() {
    awk '
        { json = json $0 "\n" }
        END {
            while (match(json, /"([^"\\]|\\.)*"/)) {
                token = substr(json, RSTART, RLENGTH)
                json = substr(json, RSTART + RLENGTH)
                if (token == "\"browser_download_url\"" &&
                    match(json, /^[[:space:]]*:[[:space:]]*"[^"\\]*"/)) {
                    value = substr(json, 1, RLENGTH)
                    sub(/^[^"]*"/, "", value)
                    sub(/"$/, "", value)
                    print value
                    json = substr(json, RLENGTH + 1)
                }
            }
        }
    ' "$work/release.json"
}
urls=$(asset_urls)

find_asset() {
    local pattern=$1 description=$2 match
    match=$(awk -v pattern="$pattern" '
        /^https?:\/\// {
            n = split($0, parts, "/")
            if (parts[n] ~ pattern) { url = $0; count++ }
        }
        END { if (count == 1) print url; else if (count > 1) exit 2 }
    ' <<< "$urls") || fail "Multiple matching release assets for $description."
    [[ -n "$match" ]] || fail "No matching release asset for $description ($endpoint)."
    printf '%s\n' "$match"
}

asset_url=$(find_asset "^SlurmMonitor-[0-9][0-9A-Za-z.+-]*-$suffix$" "$system")
sums_url=$(find_asset '^SHA256SUMS[.]txt$' 'SHA256SUMS.txt')
asset=${asset_url##*/}
download "$sums_url" "$work/SHA256SUMS.txt" SHA256SUMS.txt
expected=$(awk -v asset="$asset" '
    { name = $2; sub(/^\*/, "", name); if (name == asset) { count++; digest = $1 } }
    END { if (count == 1 && length(digest) == 64 && digest !~ /[^0-9A-Fa-f]/) print tolower(digest) }
' "$work/SHA256SUMS.txt")
[[ -n "$expected" ]] || fail "Missing or invalid SHA-256 entry for $asset."

download "$asset_url" "$work/$asset" "$asset"
actual=$("${hash[@]}" "$work/$asset") || fail "Could not compute SHA-256 for $asset."
[[ "${actual%% *}" == "$expected" ]] || fail "Checksum mismatch for $asset. Installation aborted."
printf 'Verified SHA-256 for %s\n' "$asset"

if [[ "$system" == Linux ]]; then
    # APT drops privileges to _apt when reading local packages.
    chmod 755 "$work"
    chmod 644 "$work/$asset"
    if ( : </dev/tty ) 2>/dev/null; then
        (cd "$work" && as_admin apt install "./$asset" </dev/tty) || fail "APT installation failed."
    else
        (cd "$work" && as_admin apt install -y "./$asset" </dev/null) || fail "APT installation failed."
    fi
    printf 'Installed Slurm Monitor with APT.\n'
    exit 0
fi

install_dir=${SLURM_MONITOR_APPLICATIONS_DIR:-/Applications}
install_dir=$(cd "$install_dir" && pwd -P) || fail "The applications directory does not exist or is inaccessible."
destination="$install_dir/Slurm Monitor.app"
mkdir "$mountpoint"
hdiutil attach "$work/$asset" -mountpoint "$mountpoint" -readonly -nobrowse >/dev/null ||
    fail "Could not mount $asset."
mounted=true
source_app="$mountpoint/Slurm Monitor.app"
[[ -x "$source_app/Contents/MacOS/SlurmMonitorApp" ]] || fail "The disk image does not contain Slurm Monitor.app."
stage=$(mac_write mktemp -d "$install_dir/.slurm-monitor-install.XXXXXXXX") ||
    fail "Could not stage the app in $install_dir."
mac_write ditto "$source_app" "$stage/new.app" || fail "Could not copy the app from the disk image."

# Only stop a process launched from the destination bundle.
running_app() {
    ps -ax -o pid= -o comm= | awk -v executable="$destination/Contents/MacOS/SlurmMonitorApp" '
        { pid = $1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if ($0 == executable) print pid }
    '
}
pids=$(running_app)
if [[ -n "$pids" ]]; then
    while IFS= read -r pid; do
        if ! kill -TERM "$pid" 2>/dev/null && kill -0 "$pid" 2>/dev/null; then
            fail "Could not quit Slurm Monitor (PID $pid)."
        fi
    done <<< "$pids"
    for ((attempt = 0; attempt < 10; attempt++)); do
        [[ -n $(running_app) ]] || break
        sleep 1
    done
    [[ -z $(running_app) ]] || fail "Slurm Monitor is still running. Quit it and retry."
fi
if [[ -e "$destination" || -L "$destination" ]]; then
    mac_write mv "$destination" "$stage/previous.app" || fail "Could not move the previous app aside."
fi
mac_write mv "$stage/new.app" "$destination" || fail "Could not install the staged app."
hdiutil detach "$mountpoint" >/dev/null || fail "Could not detach $asset."
mounted=false
printf 'Installed %s\n' "$destination"
