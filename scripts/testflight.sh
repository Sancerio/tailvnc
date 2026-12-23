#!/bin/zsh
# Archives TailVNC and uploads it to TestFlight.
# Needs ASC_KEY_ID and ASC_ISSUER_ID, and the matching AuthKey_<id>.p8 file.
set -euo pipefail
cd "${0:A:h}/.."
: "${ASC_KEY_ID:?Set ASC_KEY_ID}" "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID}"
key="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"
build="${BUILD_DIR:-build/testflight}"
auth=(-allowProvisioningUpdates -authenticationKeyPath "$key"
      -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")

xcodegen generate
xcodebuild -project TailVNC.xcodeproj -scheme TailVNC -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$build/TailVNC.xcarchive" \
  "${auth[@]}" -quiet archive
xcodebuild -exportArchive -archivePath "$build/TailVNC.xcarchive" \
  -exportOptionsPlist scripts/ExportOptions.plist -exportPath "$build/export" "${auth[@]}"
