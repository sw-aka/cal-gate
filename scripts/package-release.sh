#!/bin/sh
# Sign dist/cal-gate.app and make the files of a release in dist/release: ZIP, SHA-256 and the signed update feed.
#
#   sh scripts/package-release.sh VERSION OWNER/NAME
#
# Needs CAL_GATE_SIGN_IDENTITY (and CAL_GATE_SIGN_KEYCHAIN), and SPARKLE_PRIVATE_KEY.
set -eu
cd "$(dirname "$0")/.."
version=${1:?version} repository=${2:?owner/name}
app=dist/cal-gate.app out=dist/release zip="cal-gate-$version.zip"
: "${CAL_GATE_SIGN_IDENTITY:?}" "${SPARKLE_PRIVATE_KEY:?}"
value() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist"; }
public=$(tr -d '[:space:]' < Config/update-public-key.txt)
[ "$(value CFBundleIdentifier)" = com.alldeploy.calgate ] || { echo "wrong bundle ID" >&2; exit 1; }
[ "$(value CFBundleVersion)" = "$version" ] && [ "$(value CFBundleShortVersionString)" = "$version" ] || { echo "wrong version in the app" >&2; exit 1; }
[ "$(value SUPublicEDKey)" = "$public" ] || { echo "wrong update key in the app" >&2; exit 1; }
[ "$(value SUFeedURL)" = "https://github.com/$repository/releases/latest/download/appcast.xml" ] || { echo "wrong update feed in the app" >&2; exit 1; }
[ "$(value SURequireSignedFeed)" = true ] && [ "$(value SUVerifyUpdateBeforeExtraction)" = true ] &&
    [ "$(value SUSignedFeedFailureExpirationInterval)" = 0 ] || { echo "the app does not insist on a signed update feed" >&2; exit 1; }

# The key signs the update and the feed below; codesign has no use for it.
key=$SPARKLE_PRIVATE_KEY; unset SPARKLE_PRIVATE_KEY
sh scripts/sign-app.sh "$app"
expected=$(tr -d '[:space:]' < Config/signing-certificate.sha1 | tr 'A-F' 'a-f')
signed() { codesign --verify --deep --strict -R="identifier \"com.alldeploy.calgate\" and certificate leaf = H\"$expected\"" "$1"; }
signed "$app" || { echo "The app is not signed with the certificate in Config/signing-certificate.sha1" >&2; exit 1; }

rm -rf "$out"; mkdir -p "$out"
ditto -c -k --norsrc --keepParent "$app" "$out/$zip"
# A published file cannot be replaced, so look at the app as people will unpack it.
unpacked=$(mktemp -d)
trap 'rm -rf "$unpacked"' EXIT
ditto -x -k "$out/$zip" "$unpacked"
signed "$unpacked/cal-gate.app" || { echo "The app in $zip is damaged" >&2; exit 1; }
(cd "$out" && shasum -a 256 "$zip" > "$zip.sha256")
signature=$(SPARKLE_PRIVATE_KEY=$key swift scripts/update-signature.swift sign "$out/$zip")
cat > "$out/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>cal-gate</title>
    <item>
      <title>cal-gate $version</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$version</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$(value LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>https://github.com/$repository/releases</sparkle:fullReleaseNotesLink>
      <enclosure url="https://github.com/$repository/releases/download/v$version/$zip" length="$(stat -f %z "$out/$zip")" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
plutil -lint "$app/Contents/Info.plist" >/dev/null
xmllint --noout "$out/appcast.xml"
# The signature covers these exact bytes, so nothing may change the feed after this.
SPARKLE_PRIVATE_KEY=$key swift scripts/update-signature.swift sign-feed "$out/appcast.xml"
sh scripts/check-release.sh "$version" "$repository"
ls -l "$out"
