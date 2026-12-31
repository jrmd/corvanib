#!/bin/bash
# Build and notarize a release locally; pass --publish to upload it to R2.
# Pass --channel experimental from the experimental branch to publish to Sparkle's
# experimental channel without touching stable users or Corvanib-latest.zip.
# Overridable from the environment: DEVELOPMENT_TEAM, DEVELOPER_ID (signing identity),
# NOTARY_PROFILE, SPARKLE_ACCOUNT, R2_BUCKET, RELEASE_BASE_URL, and ALLOW_ANY_BRANCH=1.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUCKET="${R2_BUCKET:-murmur-releases}"
BASE_URL="${RELEASE_BASE_URL:-https://updates.corvanib.com}"
PROFILE="${NOTARY_PROFILE:-murmur}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-murmur}"
TEAM="${DEVELOPMENT_TEAM:-DQG6RVCCWV}"
IDENTITY="${DEVELOPER_ID:-Developer ID Application: Jerome Duncan (DQG6RVCCWV)}"
PUBLISH=false
CHANNEL="stable"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --publish) PUBLISH=true; shift ;;
        --channel)
            [[ $# -ge 2 ]] || { echo 'Usage: Packaging/release.sh [--channel stable|experimental] [--publish]' >&2; exit 1; }
            CHANNEL="$2"; shift 2 ;;
        --channel=*)
            CHANNEL="${1#--channel=}"; shift ;;
        *) echo 'Usage: Packaging/release.sh [--channel stable|experimental] [--publish]' >&2; exit 1 ;;
    esac
done
case "$CHANNEL" in
    stable|experimental) ;;
    *) echo "Invalid channel '$CHANNEL' (expected 'stable' or 'experimental')." >&2; exit 1 ;;
esac
BRANCH=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)
if [[ "${ALLOW_ANY_BRANCH:-0}" != 1 ]]; then
    if [[ "$CHANNEL" == stable && "$BRANCH" != main ]]; then
        echo "Refusing to build a stable release from branch '$BRANCH'. Switch to 'main' or pass --channel experimental." >&2
        exit 1
    fi
    if [[ "$CHANNEL" == experimental && "$BRANCH" != experimental ]]; then
        echo "Refusing to build an experimental release from branch '$BRANCH'. Switch to 'experimental'." >&2
        exit 1
    fi
fi
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$ROOT/project/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$ROOT/project/Info.plist")
if [[ "$CHANNEL" == experimental ]]; then
    [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+-exp\.[0-9]+$ && "$BUILD" =~ ^[0-9]+$ ]] || {
        echo 'Experimental releases must use CFBundleShortVersionString like 0.13.0-exp.1 and a numeric CFBundleVersion in project/Info.plist.' >&2
        exit 1
    }
else
    [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$BUILD" =~ ^[0-9]+$ ]] || {
        echo 'Set a numeric version (X.Y.Z) and build in project/Info.plist.' >&2
        exit 1
    }
fi
# Translations and core unit tests must pass before anything is archived.
python3 "$ROOT/Packaging/l10n.py" check
swift test --package-path "$ROOT"
OUT="$ROOT/build/releases/$VERSION-$BUILD"
[[ ! -e "$OUT" ]] || { echo "Release directory already exists: $OUT" >&2; exit 1; }
command -v xcodegen >/dev/null
command -v wrangler >/dev/null
xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null
mkdir -p "$OUT"
ARCHIVE="$OUT/Corvanib.xcarchive"
APP="$ARCHIVE/Products/Applications/Corvanib.app"
ZIP="Corvanib-$VERSION-$BUILD.zip"
xcodegen generate --spec "$ROOT/project.yml"
xcodebuild -project "$ROOT/Corvanib.xcodeproj" -scheme Corvanib -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$ROOT/build/DerivedData" \
    -archivePath "$ARCHIVE" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" \
    DEVELOPMENT_TEAM="$TEAM" archive
# The archive contains Sparkle's ad-hoc signed helpers. Sign nested code inside-out
# before signing the framework and host app for notarization.
SPARKLE_FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
SPARKLE_VERSION="$SPARKLE_FRAMEWORK/Versions/B"
for XPC in "$SPARKLE_VERSION"/XPCServices/*.xpc; do
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$XPC"
done
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPARKLE_VERSION/Updater.app"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPARKLE_VERSION/Autoupdate"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPARKLE_FRAMEWORK"
if [[ -d "$APP/Contents/Helpers" ]]; then
    for HELPER in "$APP"/Contents/Helpers/*.app; do
        [[ -d "$HELPER" ]] || continue
        if [[ -d "$HELPER/Contents/Frameworks" ]]; then
            for FW in "$HELPER"/Contents/Frameworks/*.framework; do
                [[ -d "$FW" ]] || continue
                codesign --force --options runtime --timestamp --sign "$IDENTITY" "$FW"
            done
        fi
        codesign --force --options runtime --timestamp --sign "$IDENTITY" "$HELPER"
    done
fi
codesign --force --options runtime --timestamp --entitlements "$ROOT/Packaging/Corvanib.entitlements" --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/notary.zip"
xcrun notarytool submit "$OUT/notary.zip" --keychain-profile "$PROFILE" --wait --output-format json > "$OUT/notary-result.json"
python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print("Notarization:", r.get("status"), "submission", r.get("id")); sys.exit(0 if r.get("status") == "Accepted" else 1)' "$OUT/notary-result.json"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
mkdir "$OUT/feed"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/feed/$ZIP"
rm "$OUT/notary.zip"
SPARKLE="$ROOT/build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast"
# Fetch the existing feed when present, and fail on network/server errors.
HTTP_CODE=$(curl -sS -L -o "$OUT/existing-appcast.xml" -w '%{http_code}' "$BASE_URL/appcast.xml")
case "$HTTP_CODE" in
    200) cp "$OUT/existing-appcast.xml" "$OUT/feed/appcast.xml" ;;
    404) rm "$OUT/existing-appcast.xml" ;;
    *) echo "Cannot retrieve current appcast (HTTP $HTTP_CODE)" >&2; exit 1 ;;
esac
if [[ -f "$OUT/feed/appcast.xml" ]]; then
    python3 - "$OUT/feed/appcast.xml" "$BUILD" <<'PY'
import sys, xml.etree.ElementTree as ET
NS = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
tree = ET.parse(sys.argv[1])
target = int(sys.argv[2])
versions = []
for item in tree.findall("./channel/item"):
    v = item.findtext("sparkle:version", namespaces=NS)
    if v is None:
        enc = item.find("enclosure")
        if enc is not None:
            v = enc.attrib.get(f"{{{NS['sparkle']}}}version")
    if v is not None and v.isdigit():
        versions.append(int(v))
if target in versions:
    sys.exit(f"Build {target} is already in the appcast; increment CFBundleVersion.")
if versions and target <= max(versions):
    sys.exit(f"Build {target} must be greater than the highest build ({max(versions)}) already in the appcast; increment CFBundleVersion.")
PY
fi
CHANNEL_ARGS=()
if [[ "$CHANNEL" == experimental ]]; then
    CHANNEL_ARGS=(--channel experimental)
fi
"$SPARKLE" --account "$SPARKLE_ACCOUNT" --download-url-prefix "$BASE_URL/" --versions "$BUILD" --maximum-versions 0 --maximum-deltas 0 ${CHANNEL_ARGS[@]+"${CHANNEL_ARGS[@]}"} "$OUT/feed"
# Verify the generated item landed in the expected Sparkle channel before anything can be uploaded.
python3 - "$OUT/feed/appcast.xml" "$BUILD" "$CHANNEL" <<'PY'
import sys, xml.etree.ElementTree as ET
NS = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
tree = ET.parse(sys.argv[1])
target, expected_channel = sys.argv[2], sys.argv[3]
matched = None
for item in tree.findall("./channel/item"):
    v = item.findtext("sparkle:version", namespaces=NS)
    if v is None:
        enc = item.find("enclosure")
        if enc is not None:
            v = enc.attrib.get(f"{{{NS['sparkle']}}}version")
    if v == target:
        matched = item
        break
if matched is None:
    sys.exit(f"Generated appcast is missing build {target}.")
actual_channel = matched.findtext("sparkle:channel", namespaces=NS)
if expected_channel == "experimental" and actual_channel != "experimental":
    sys.exit(f"Expected <sparkle:channel>experimental</sparkle:channel> for build {target}, got {actual_channel!r}.")
if expected_channel == "stable" and actual_channel is not None:
    sys.exit(f"Expected no <sparkle:channel> for stable build {target}, got {actual_channel!r}.")
PY
echo "Release prepared in $OUT/feed (channel: $CHANNEL)"
echo "Versioned archive: $BASE_URL/$ZIP"
if $PUBLISH; then
    # Use a separate cache key: checking a missing archive can otherwise cache
    # a 404 at the URL that Sparkle will subsequently use.
    HTTP_CODE=$(curl -sS -L -o /dev/null -w '%{http_code}' "$BASE_URL/$ZIP?preflight=$(date +%s)-$$")
    [[ "$HTTP_CODE" == 404 ]] || { echo "Refusing to overwrite release archive (HTTP $HTTP_CODE)." >&2; exit 1; }
    wrangler r2 object put "$BUCKET/$ZIP" --remote --file "$OUT/feed/$ZIP" --content-type application/zip --cache-control 'public, max-age=31536000, immutable'
    if [[ "$CHANNEL" == stable ]]; then
        wrangler r2 object put "$BUCKET/Corvanib-latest.zip" --remote --file "$OUT/feed/$ZIP" --content-type application/zip --cache-control 'no-cache, max-age=0, must-revalidate'
        wrangler r2 object put "$BUCKET/Murmur-latest.zip" --remote --file "$OUT/feed/$ZIP" --content-type application/zip --cache-control 'no-cache, max-age=0, must-revalidate'
    else
        wrangler r2 object put "$BUCKET/Corvanib-experimental-latest.zip" --remote --file "$OUT/feed/$ZIP" --content-type application/zip --cache-control 'no-cache, max-age=0, must-revalidate'
    fi
    wrangler r2 object put "$BUCKET/appcast.xml" --remote --file "$OUT/feed/appcast.xml" --content-type 'application/xml; charset=utf-8' --cache-control 'no-cache, max-age=0, must-revalidate'
    echo "Published $BASE_URL/appcast.xml (channel: $CHANNEL)"
fi
