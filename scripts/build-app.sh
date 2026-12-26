#!/bin/sh
# Build dist/cal-gate.app. It installs and opens nothing.
#
#   sh scripts/build-app.sh              a build for this Mac, signed ad hoc, without updates
#   sh scripts/build-app.sh 1.2.3        a release build for Apple silicon and Intel, left unsigned
#
# A release build also needs CAL_GATE_REPOSITORY (owner/name) and Config/update-public-key.txt.
set -eu
cd "$(dirname "$0")/.."
version=${1:-}
app=dist/cal-gate.app
jobs=${CAL_GATE_JOBS:-4}

# Package.resolved pins Sparkle to one commit; a moved tag must not change what is built.
set -- --disable-sandbox --disable-keychain --force-resolved-versions -c release -j "$jobs"
if [ -n "$version" ]; then
    printf '%s\n' "$version" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || { echo "Version must be MAJOR.MINOR.PATCH" >&2; exit 2; }
    key=$(tr -d '[:space:]' < Config/update-public-key.txt)
    [ "$(printf '%s' "$key" | base64 --decode 2>/dev/null | wc -c | tr -d ' ')" = 32 ] || { echo "Config/update-public-key.txt has no valid key; see RELEASING.md" >&2; exit 1; }
    printf '%s\n' "${CAL_GATE_REPOSITORY:?Set CAL_GATE_REPOSITORY to owner/name}" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || { echo "CAL_GATE_REPOSITORY must be owner/name" >&2; exit 2; }
    set -- "$@" --arch arm64 --arch x86_64
fi
swift build "$@"
bin=$(swift build "$@" --show-bin-path)

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp "$bin/CalGate" "$app/Contents/MacOS/cal-gate-app"
cp "$bin/cal-gate" "$bin/cal-gate-human-bridge" "$app/Contents/MacOS/"
# The compiler leaves a search path into this Mac's Xcode, which nobody else needs.
for tool in "$app"/Contents/MacOS/*; do
    otool -l "$tool" | sed -n 's/^ *path \(.*XcodeDefault.xctoolchain.*\) (offset.*/\1/p' | sort -u | while read -r path; do
        install_name_tool -delete_rpath "$path" "$tool"
    done
done
cp Config/Info.plist "$app/Contents/Info.plist"
cp Config/icon/AppIcon.icns skill/cal-gate/SKILL.md LICENSE NOTICE "$app/Contents/Resources/"
framework=$(find .build/artifacts -type d -path '*Sparkle.xcframework/macos*/Sparkle.framework' | head -1)
[ -n "$framework" ] || { echo "Sparkle.framework was not downloaded" >&2; exit 1; }
ditto "$framework" "$app/Contents/Frameworks/Sparkle.framework"
# Sparkle's XPC services are only for sandboxed apps, and headers are only for building.
for extra in XPCServices Headers PrivateHeaders Modules; do
    rm -rf "$app/Contents/Frameworks/Sparkle.framework/$extra" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/$extra"
done

plist() { /usr/libexec/PlistBuddy -c "$1" "$app/Contents/Info.plist"; }
if [ -n "$version" ]; then
    plist "Set :CFBundleShortVersionString $version"
    plist "Set :CFBundleVersion $version"
    plist "Add :SUPublicEDKey string $key"
    plist "Add :SUFeedURL string https://github.com/$CAL_GATE_REPOSITORY/releases/latest/download/appcast.xml"
    plist "Add :SUEnableAutomaticChecks bool true"
    plist "Add :SUAutomaticallyUpdate bool false"
    plist "Add :SUAllowsAutomaticUpdates bool false"
    plist "Add :SUVerifyUpdateBeforeExtraction bool true"
    # Refuse a feed that this key did not sign. 0: never fall back to an unsigned one, which Sparkle does after 20 days.
    plist "Add :SURequireSignedFeed bool true"
    plist "Add :SUSignedFeedFailureExpirationInterval integer 0"
else
    sh scripts/sign-app.sh "$app"
fi
plutil -lint "$app/Contents/Info.plist" >/dev/null
echo "Built $app"
