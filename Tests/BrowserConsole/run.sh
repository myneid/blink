#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
: "${SIMULATOR_UDID:?Select a booted iPad simulator}"
tmp=$(mktemp -d); app="$tmp/Probe.app"; mkdir -p "$app/Plugins" "$tmp/site"
cp -R Resources/Plugins/org.blink.browser "$app/Plugins/"
cat > "$tmp/site/index.html" <<'HTML'
<title>FixtureTitle</title><script>console.log("fixture-ready")</script>
HTML
python3 -u - "$tmp/site" "$tmp/port" <<'PY' &
import functools,http.server,pathlib,sys
s=http.server.HTTPServer(('127.0.0.1',0),functools.partial(http.server.SimpleHTTPRequestHandler,directory=sys.argv[1]))
pathlib.Path(sys.argv[2]).write_text(str(s.server_port));s.serve_forever()
PY
server=$!; trap 'kill "$server" 2>/dev/null || true' EXIT
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0"?><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.blink.tests.browserconsole</string>
<key>CFBundleExecutable</key><string>Probe</string><key>CFBundleName</key><string>Probe</string>
<key>CFBundleVersion</key><string>1</string><key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundlePackageType</key><string>APPL</string><key>UIDeviceFamily</key><array><integer>2</integer></array>
<key>UILaunchScreen</key><dict/><key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -target "$(uname -m)-apple-ios17.0-simulator" -parse-as-library Blink/PluginPackage.swift Blink/PluginWebView.swift Tests/BrowserConsole/Probe.swift -o "$app/Probe"
codesign -s - "$app"; xcrun simctl install "$SIMULATOR_UDID" "$app"
SIMCTL_CHILD_TEST_URL="http://127.0.0.1:$(cat "$tmp/port")/" xcrun simctl launch --terminate-running-process "$SIMULATOR_UDID" org.blink.tests.browserconsole
data=$(xcrun simctl get_app_container "$SIMULATOR_UDID" org.blink.tests.browserconsole data)
for i in {1..45}; do
  if [[ "$data/Documents/result" -nt "$app/Probe" ]]; then cat "$data/Documents/result"; echo; grep -q '^PASS' "$data/Documents/result"; exit; fi; sleep 1
done
echo "No recent probe result" >&2; exit 1
