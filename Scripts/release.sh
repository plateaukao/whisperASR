#!/bin/bash
set -euo pipefail

# Release script: build → sign with Developer ID → notarize → staple
# Usage: bash Scripts/release.sh [--check]

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
APP_NAME="WhisperASR"
APP_BUNDLE="$PROJECT_DIR/$APP_NAME.app"
ZIP_PATH="$PROJECT_DIR/$APP_NAME.zip"
CODESIGN_IDENTITY="Developer ID Application: MAO YUAN KAO (3WD42GF27D)"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--check" ) ]]; then
    echo "Usage: bash Scripts/release.sh [--check]" >&2
    exit 2
fi

# Command Line Tools alone lack stapler and some SwiftUI build plugins.
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == */CommandLineTools ]]; then
    candidates=(/Applications/Xcode*.app/Contents/Developer)
    if [[ ${#candidates[@]} -ne 1 || ! -d "${candidates[0]}" ]]; then
        echo "Set DEVELOPER_DIR to the desired Xcode.app/Contents/Developer." >&2
        exit 1
    fi
    export DEVELOPER_DIR="${candidates[0]}"
fi
xcrun --find stapler >/dev/null

# Keep team identifiers local. Pass only the path to the private key.
if [[ -f "$SCRIPT_DIR/.release.env" ]]; then
    source "$SCRIPT_DIR/.release.env"
fi
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    auth=(--keychain-profile "$NOTARY_PROFILE")
elif [[ -n "${ASC_KEY_ID:-}${ASC_ISSUER_ID:-}${ASC_KEY_PATH:-}" ]]; then
    : "${ASC_KEY_ID:?Set ASC_KEY_ID for the App Store Connect team key}"
    : "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID for the App Store Connect team key}"
    key="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
    if [[ ! -f "$key" || ! -r "$key" ]]; then
        echo "Cannot read the App Store Connect private key. Check ASC_KEY_PATH." >&2
        exit 1
    fi
    auth=(--key "$key" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
else
    auth=(--keychain-profile notarytool)
fi

echo "==> Checking notarization access (${auth[0]})..."
xcrun notarytool history "${auth[@]}" --output-format json >/dev/null
if [[ "${1:-}" == "--check" ]]; then
    echo "    Notarization access verified."
    exit 0
fi

# Step 1: Build release (reuses build_release.sh with signing)
echo "==> Step 1/4: Building signed release..."
CODESIGN_IDENTITY="$CODESIGN_IDENTITY" bash "$SCRIPT_DIR/build_release.sh"

# Step 2: Create zip for notarization
echo ""
echo "==> Step 2/4: Creating zip for notarization..."
workdir=$(mktemp -d "$PROJECT_DIR/.build/notary.XXXXXXXX")
trap 'rm -rf "$workdir"' EXIT
submission="$workdir/submission.zip"
ditto -c -k --keepParent "$APP_BUNDLE" "$submission"

# Step 3: Submit for notarization and wait
echo ""
echo "==> Step 3/4: Submitting to Apple notary service (this may take a few minutes)..."
xcrun notarytool submit "$submission" "${auth[@]}" --wait --output-format json > "$workdir/result.json"
status=$(plutil -extract status raw "$workdir/result.json")
if [[ "$status" != Accepted ]]; then
    cat "$workdir/result.json" >&2
    exit 1
fi

# Step 4: Staple the ticket
echo ""
echo "==> Step 4/4: Stapling notarization ticket..."
xcrun stapler staple "$APP_BUNDLE"

xcrun stapler validate "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"
spctl --assess --type execute "$APP_BUNDLE"

# Replace the previous release only after the new archive passes verification.
ditto -c -k --keepParent "$APP_BUNDLE" "$workdir/$APP_NAME.zip"
unzip -tq "$workdir/$APP_NAME.zip"
mv -f "$workdir/$APP_NAME.zip" "$ZIP_PATH"

echo ""
echo "==> Release complete!"
echo "    App:  $APP_BUNDLE"
echo "    Zip:  $ZIP_PATH"
echo "    Signed with: $CODESIGN_IDENTITY"
echo "    Notarized and stapled."
echo ""
echo "    To install: cp -r $APP_BUNDLE /Applications/"
