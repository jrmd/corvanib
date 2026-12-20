#!/bin/bash
# Build the Debug app and launch it. It runs as "Corvanib (dev)" (com.bonusobjective.murmur.dev),
# separate from the released Corvanib: its own permissions, settings and dictionary, and no auto-updates.
# Signs with the team in project.yml by default. Set DEVELOPMENT_TEAM=<your team id> to use yours,
# or CORVANIB_ADHOC=1 to sign ad hoc (no developer account; permissions must be re-granted after each rebuild).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/build/DerivedData-dev"
SIGNING=()
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then SIGNING=(DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM")
elif [[ "${CORVANIB_ADHOC:-${MURMUR_ADHOC:-}}" == 1 ]]; then SIGNING=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=); fi
mkdir -p "$ROOT/build"
xcodegen generate --spec "$ROOT/project.yml" >/dev/null
xcodebuild -project "$ROOT/Corvanib.xcodeproj" -scheme Corvanib -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DERIVED" ${SIGNING[@]+"${SIGNING[@]}"} build >"$ROOT/build/dev-build.log" 2>&1 \
    || { tail -30 "$ROOT/build/dev-build.log"; exit 1; }
APP="$DERIVED/Build/Products/Debug/Corvanib (dev).app"
# Quit a running dev build first; the released Corvanib has a different process name and is left alone.
pkill -x 'Corvanib \(dev\)' 2>/dev/null || true
pkill -x 'Murmur \(dev\)' 2>/dev/null || true
# Wait up to 3s for the previous instance to exit so LaunchServices does not return error -600.
for _ in $(seq 1 30); do
    if ! pgrep -x 'Corvanib \(dev\)' >/dev/null 2>&1 && ! pgrep -x 'Murmur \(dev\)' >/dev/null 2>&1; then
        break
    fi
    sleep 0.1
done
open "$APP"
echo "Launched $APP"
