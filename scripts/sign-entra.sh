#!/bin/sh
# Shared by the broker check and the MSAL-enabled Kafes bundle.
set -eu
app=$1
contents="$app/Contents"
entitlements=${2:-}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

identity=${KAFES_SIGN_IDENTITY:--}
profile=${KAFES_PROVISIONING_PROFILE:-}
if [ "$identity" != - ] || [ -n "$profile" ]; then
    if [ "$identity" = - ] || [ ! -f "$profile" ]; then
        echo "Provide both KAFES_SIGN_IDENTITY and KAFES_PROVISIONING_PROFILE." >&2
        exit 1
    fi
    cp "$profile" "$contents/embedded.provisionprofile"
    security cms -D -i "$contents/embedded.provisionprofile" -o "$tmp/profile.plist"
    python3 - "$tmp" "$contents/Info.plist" "$entitlements" <<'PY'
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
groups = set(grants.get("keychain-access-groups", []))
if not {group, f"{prefix}.*"}.intersection(groups):
    sys.exit("The profile does not authorize the MSAL Keychain group.")
# Keep Kafes's own group first for items without an explicit access group.
if sys.argv[3] and not {app_id, f"{prefix}.*"}.intersection(groups):
    sys.exit("The profile does not authorize Kafes's private Keychain group.")
base = plistlib.loads(pathlib.Path(sys.argv[3]).read_bytes()) if sys.argv[3] else {}
(root / "broker.plist").write_bytes(plistlib.dumps({
    **base,
    "com.apple.application-identifier": app_id,
    "com.apple.developer.team-identifier": team,
    "keychain-access-groups": [app_id, group] if sys.argv[3] else [group],
}))
PY
    set -- --entitlements "$tmp/broker.plist"
else
    # Local signing keeps a stable identity without granting broker access.
    identity=$("$(dirname "$0")/signing-identity.sh")
    echo "Building without a provisioning profile for offline checks only."
    set --
    if [ -n "$entitlements" ]; then
        set -- --entitlements "$entitlements"
    fi
fi
codesign --force --timestamp=none --sign "$identity" "$contents/Frameworks/MSAL.framework"
codesign --force --timestamp=none --sign "$identity" "$@" "$app"
codesign --verify --deep --strict "$app"
if [ -n "$profile" ]; then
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
