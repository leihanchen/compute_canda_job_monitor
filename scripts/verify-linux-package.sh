#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 || ! -f "$1" ]]; then
    echo "Usage: $0 <package.deb> (in a clean Ubuntu 26.04 container)" >&2
    exit 2
fi
if command -v swift >/dev/null; then
    echo "Run the install check without a Swift toolchain." >&2
    exit 1
fi

package="$(realpath "$1")"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends "$package" dbus-daemon desktop-file-utils xauth xvfb

app=/usr/bin/SlurmMonitorLinux
app_id=org.slurmmonitor.SlurmMonitor
desktop-file-validate "/usr/share/applications/$app_id.desktop"
test -s "/usr/share/icons/hicolor/256x256/apps/$app_id.png"
dependencies="$(ldd "$app")"
printf '%s\n' "$dependencies"
if grep -E 'not found|libswift' <<< "$dependencies"; then
    echo "The installed binary has unresolved or dynamic Swift dependencies." >&2
    exit 1
fi

GTK_A11Y=none GSK_RENDERER=cairo dbus-run-session -- xvfb-run -a \
    timeout --kill-after=5s 60s "$app" --smoke-test
