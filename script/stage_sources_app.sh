#!/bin/bash
set -euo pipefail

usage() {
    echo "Usage: $0 DESTINATION.app [--binary PATH] [--identity IDENTITY] [--strip]" >&2
    exit 2
}

[[ $# -ge 1 && "$1" == *.app ]] || usage
destination=$1
shift
binary=""
identity="-"
strip_binary=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --binary)
            [[ $# -ge 2 ]] || usage
            binary=$2
            shift 2 ;;
        --identity)
            [[ $# -ge 2 ]] || usage
            identity=$2
            shift 2 ;;
        --strip)
            strip_binary=true
            shift ;;
        *) usage ;;
    esac
done

script_directory="$(cd "$(dirname "$0")" && pwd)"
package_directory="$(dirname "$script_directory")"
destination_parent="$(dirname "$destination")"
mkdir -p "$destination_parent"
destination="$(cd "$destination_parent" && pwd)/$(basename "$destination")"
if [[ -e "$destination" || -L "$destination" ]]; then
    echo "Destination already exists: $destination" >&2
    exit 1
fi

if [[ -z "$binary" ]]; then
    swift build --package-path "$package_directory" -c release --product fleetbridge-sources
    binary="$(swift build --package-path "$package_directory" -c release --show-bin-path)/fleetbridge-sources"
    strip_binary=true
fi
[[ -f "$binary" && -x "$binary" ]] || { echo "Executable missing: $binary" >&2; exit 1; }

temporary="$(mktemp -d "$destination.stage.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
staged="$temporary/$(basename "$destination")"
mkdir -p "$staged/Contents/MacOS"
install -m 755 "$binary" "$staged/Contents/MacOS/fleetbridge-sources"
install -m 644 "$script_directory/FleetBridgeSources.Info.plist" "$staged/Contents/Info.plist"
version="$(sed -nE 's/^[[:space:]]*public static let current="([0-9]+\.[0-9]+\.[0-9]+)"[[:space:]]*$/\1/p' \
    "$package_directory/Sources/FleetBridgeCore/ServiceStatus.swift")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Unable to read the FleetBridge version" >&2; exit 1; }
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $version" "$staged/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set CFBundleVersion $version" "$staged/Contents/Info.plist"
if "$strip_binary"; then
    /usr/bin/strip -S "$staged/Contents/MacOS/fleetbridge-sources"
fi

sign_options=(--force --options runtime --sign "$identity")
if [[ "$identity" != "-" ]]; then
    sign_options+=(--timestamp)
fi
codesign "${sign_options[@]}" --entitlements "$script_directory/FleetBridgeSources.entitlements" "$staged"
codesign --verify --strict "$staged"
mv -n "$staged" "$destination"
[[ ! -e "$staged" ]] || { echo "Destination already exists: $destination" >&2; exit 1; }
echo "$destination"
