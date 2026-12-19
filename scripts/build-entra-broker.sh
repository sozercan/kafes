#!/bin/sh
# Build the isolated MSAL check with Kafes's bundle identity and unchanged
# registration settings. The normal Kafes.app and Dock apps do not load MSAL.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --package-path broker
bin=$(swift build -c release --package-path broker --show-bin-path)
out=build/broker
mkdir -p "$out"
tmp=$(mktemp -d "$out/.stage.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
app="$tmp/KafesBroker.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Frameworks" "$contents/Resources"
cp "$bin/KafesBroker" "$contents/MacOS/"
ditto "$bin/MSAL.framework" "$contents/Frameworks/MSAL.framework"
cp broker/MSAL-LICENSE "$contents/Resources/"
cp app/Resources/Kafes.icns "$contents/Resources/"
cp app/Info.plist "$contents/Info.plist"
plutil -replace CFBundleExecutable -string KafesBroker "$contents/Info.plist"
plutil -replace CFBundleName -string 'Kafes Broker Check' "$contents/Info.plist"
plutil -replace LSMinimumSystemVersion -string 14.0 "$contents/Info.plist"
plutil -insert LSUIElement -bool true "$contents/Info.plist"

identity=${KAFES_SIGN_IDENTITY:--}
profile=${KAFES_PROVISIONING_PROFILE:-}
if [ "$identity" != - ] || [ -n "$profile" ]; then
    if [ "$identity" = - ] || [ ! -f "$profile" ]; then
        echo "Provide both KAFES_SIGN_IDENTITY and KAFES_PROVISIONING_PROFILE." >&2
        exit 1
    fi
    cp "$profile" "$contents/embedded.provisionprofile"
    security cms -D -i "$contents/embedded.provisionprofile" -o "$tmp/profile.plist"
    python3 - "$tmp" "$contents/Info.plist" <<'PY'
import datetime, pathlib, plistlib, sys

root = pathlib.Path(sys.argv[1])
bundle = plistlib.loads(pathlib.Path(sys.argv[2]).read_bytes())["CFBundleIdentifier"]
profile = plistlib.loads((root / "profile.plist").read_bytes())
if profile["ExpirationDate"] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None):
    sys.exit("The Kafes provisioning profile expired.")
grants = profile["Entitlements"]
team = profile["TeamIdentifier"][0]
prefix = profile["ApplicationIdentifierPrefix"][0]
app_id = f"{prefix}.{bundle}"
group = f"{prefix}.com.microsoft.identity.universalstorage"
if grants.get("com.apple.application-identifier") not in (app_id, f"{prefix}.*"):
    sys.exit("The profile does not cover the Kafes bundle ID.")
if not {group, f"{prefix}.*"}.intersection(grants.get("keychain-access-groups", [])):
    sys.exit("The profile does not authorize the MSAL Keychain group.")
(root / "broker.plist").write_bytes(plistlib.dumps({
    "com.apple.application-identifier": app_id,
    "com.apple.developer.team-identifier": team,
    "keychain-access-groups": [group],
}))
PY
    set -- --entitlements "$tmp/broker.plist"
else
    echo "Building ad hoc for offline checks only."
    set --
fi
codesign --force --timestamp=none --sign "$identity" "$contents/Frameworks/MSAL.framework"
codesign --force --timestamp=none --sign "$identity" "$@" "$app"
codesign --verify --deep --strict "$app"
if [ "$identity" != - ]; then
    team=$(plutil -extract TeamIdentifier.0 raw "$tmp/profile.plist")
    if ! codesign --display --verbose=2 "$app" 2>&1 | grep -Fxq "TeamIdentifier=$team"; then
        echo "The signing certificate belongs to a different team than the profile." >&2
        exit 1
    fi
    codesign --display --extract-certificates="$tmp/signer" "$app"
    python3 - "$tmp" <<'PY'
import pathlib, plistlib, sys

root = pathlib.Path(sys.argv[1])
profile = plistlib.loads((root / "profile.plist").read_bytes())
if (root / "signer0").read_bytes() not in profile.get("DeveloperCertificates", []):
    sys.exit("The provisioning profile does not authorize the signing certificate.")
PY
fi
rm -rf "$out/KafesBroker.app"
mv "$app" "$out/"
echo "Built $PWD/$out/KafesBroker.app"
