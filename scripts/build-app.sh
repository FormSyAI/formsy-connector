#!/bin/bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
destination="${1:-$HOME/Applications/FormSy Connector.app}"
parent="$(dirname -- "$destination")"
mkdir -p -- "$parent"
stage="$(mktemp -d "$parent/.formsy-connector.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
app="$stage/FormSy Connector.app"

cd -- "$repo_root"
swift build -c release
binary="$(swift build -c release --show-bin-path)/FormSyConnector"
mkdir -p -- "$app/Contents/MacOS" "$app/Contents/Library/LaunchAgents" "$app/Contents/Resources"
install -m 0755 -- "$binary" "$app/Contents/MacOS/FormSyConnector"
install -m 0644 -- Packaging/Info.plist "$app/Contents/Info.plist"
install -m 0644 -- Packaging/FormSyConnector.icns "$app/Contents/Resources/FormSyConnector.icns"
install -m 0644 -- Packaging/com.formsy.connector.updates.plist "$app/Contents/Library/LaunchAgents/com.formsy.connector.updates.plist"
install -m 0644 -- Packaging/com.formsy.connector.trace-sync.plist "$app/Contents/Library/LaunchAgents/com.formsy.connector.trace-sync.plist"
plutil -lint "$app/Contents/Info.plist" "$app/Contents/Library/LaunchAgents/"*.plist
codesign --force --sign "${FORMSY_CONNECTOR_SIGNING_IDENTITY:--}" "$app"
codesign --verify --strict "$app"

if [[ -e "$destination" ]]; then
  existing_id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$destination/Contents/Info.plist" 2>/dev/null || true)"
  if [[ "$existing_id" != "com.formsy.connector" || -L "$destination" ]]; then
    printf 'Destination is not a FormSy Connector application: %s\n' "$destination" >&2
    exit 1
  fi
  mv -- "$destination" "$stage/previous.app"
  if ! mv -- "$app" "$destination"; then
    mv -- "$stage/previous.app" "$destination"
    exit 1
  fi
else
  mv -- "$app" "$destination"
fi
printf '%s\n' "$destination"
