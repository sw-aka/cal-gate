#!/bin/sh
# Put the release certificate in a temporary keychain on a GitHub runner and tell the next steps about it.
set -eu
umask 077
: "${CAL_GATE_SIGNING_P12_BASE64:?Set the CAL_GATE_SIGNING_P12_BASE64 secret}"
: "${CAL_GATE_SIGNING_P12_PASSWORD:?Set the CAL_GATE_SIGNING_P12_PASSWORD secret}"
: "${RUNNER_TEMP:?Run this on a GitHub runner}" "${GITHUB_ENV:?Run this on a GitHub runner}"
root=$(cd "$(dirname "$0")/.." && pwd)
keychain="$RUNNER_TEMP/cal-gate-signing.keychain-db"
p12="$RUNNER_TEMP/cal-gate-signing.p12"
password=$(openssl rand -hex 32)
trap 'rm -f "$p12"' EXIT
printf '%s' "$CAL_GATE_SIGNING_P12_BASE64" | base64 --decode > "$p12"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
# -x: the key cannot be exported again. Only Apple's codesign may use it.
security import "$p12" -k "$keychain" -f pkcs12 -P "$CAL_GATE_SIGNING_P12_PASSWORD" -x -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple:,codesign: -s -k "$password" "$keychain" >/dev/null
# codesign only finds identities in keychains on the search list, even with --keychain.
security list-keychains -d user | xargs security list-keychains -d user -s "$keychain"
expected=$(tr -d '[:space:]' < "$root/Config/signing-certificate.sha1")
found=$(security find-identity -p codesigning "$keychain" | grep " $expected " | head -1) || true
[ -n "$found" ] || { echo "The certificate in the secret is not the one in Config/signing-certificate.sha1." >&2; exit 1; }
case "$found" in *'"Developer ID Application'*) echo "CAL_GATE_SIGN_TIMESTAMP=1" >> "$GITHUB_ENV" ;; esac
echo "CAL_GATE_SIGN_IDENTITY=$expected" >> "$GITHUB_ENV"
echo "CAL_GATE_SIGN_KEYCHAIN=$keychain" >> "$GITHUB_ENV"
