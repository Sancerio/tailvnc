#!/bin/zsh
# Archives TailVNC and uploads it to TestFlight.
#
# Needs ASC_KEY_ID and ASC_ISSUER_ID with a matching AuthKey_<id>.p8, an Apple
# Distribution certificate, and an App Store profile named "TailVNC App Store".
# Set SKIP_UPLOAD=1 to stop after signing.
#
# This signs with codesign rather than `xcodebuild -exportArchive`, which picks
# the certificate from whichever keychain is first and can stall on a prompt.
set -euo pipefail
cd "${0:A:h}/.."
: "${ASC_KEY_ID:?Set ASC_KEY_ID}" "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID}"
key="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"
keychain="${SIGNING_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
build="${BUILD_DIR:-build/testflight}"
work="$build/ipa"
app="$work/Payload/TailVNC.app"

profile=""
for candidate in "$HOME/Library/MobileDevice/Provisioning Profiles"/*.mobileprovision(N); do
  plist="$(security cms -D -i "$candidate" 2>/dev/null)" || continue
  if [[ "$(plutil -extract Name raw -o - - <<< "$plist")" == "TailVNC App Store" ]]; then
    profile="$candidate"
    break
  fi
done
[[ -n "$profile" ]] || { echo "No 'TailVNC App Store' profile installed" >&2; exit 1; }

xcodegen generate --quiet
xcodebuild -project TailVNC.xcodeproj -scheme TailVNC -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$build/TailVNC.xcarchive" \
  -allowProvisioningUpdates -authenticationKeyPath "$key" \
  -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
  -quiet archive

rm -rf "$work"
mkdir -p "$work/Payload"
ditto "$build/TailVNC.xcarchive/Products/Applications/TailVNC.app" "$app"
cp "$profile" "$app/embedded.mobileprovision"
security cms -D -i "$profile" | plutil -extract Entitlements xml1 -o "$build/entitlements.plist" -
# The profile allows a wildcard group; the app uses only its own default one.
plutil -remove keychain-access-groups "$build/entitlements.plist"

identity="$(security find-identity -v -p codesigning "$keychain" \
  | awk '/Apple Distribution/ { print $2; exit }')"
[[ -n "$identity" ]] || { echo "No Apple Distribution certificate in $keychain" >&2; exit 1; }
codesign -f --timestamp --generate-entitlement-der -s "$identity" --keychain "$keychain" \
  --entitlements "$build/entitlements.plist" "$app"
codesign --verify --strict --deep "$app"

version="$(plutil -extract CFBundleVersion raw "$app/Info.plist")"
ipa="${build:A}/TailVNC-$version.ipa"
rm -f "$ipa"
(cd "$work" && zip -qry "$ipa" Payload)
echo "Signed $ipa"
[[ -z "${SKIP_UPLOAD:-}" ]] || exit 0
xcrun altool --upload-app -f "$ipa" -t ios --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
