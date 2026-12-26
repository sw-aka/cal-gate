#!/bin/sh
# Check the files in dist/release as an installed copy will: the feed's signature first, then the ZIP it offers.
# It needs no private key.
#
#   sh scripts/check-release.sh VERSION OWNER/NAME
set -eu
cd "$(dirname "$0")/.."
version=${1:?version} repository=${2:?owner/name}
out=dist/release zip="cal-gate-$version.zip"
public=$(tr -d '[:space:]' < Config/update-public-key.txt)
swift scripts/update-signature.swift verify-feed "$public" "$out/appcast.xml"
enclosure() { xmllint --xpath "string(/rss/channel/item/enclosure/@*[local-name()='$1'])" "$out/appcast.xml"; }
[ "$(enclosure url)" = "https://github.com/$repository/releases/download/v$version/$zip" ] || { echo "The feed offers another file" >&2; exit 1; }
[ "$(enclosure length)" = "$(stat -f %z "$out/$zip")" ] || { echo "The feed has the wrong size for $zip" >&2; exit 1; }
swift scripts/update-signature.swift verify "$public" "$(enclosure edSignature)" "$out/$zip"
(cd "$out" && shasum -a 256 -c "$zip.sha256")
