#!/bin/sh
# Sign cal-gate.app from the inside out.
#
#   sh scripts/sign-app.sh APP
#
# CAL_GATE_SIGN_IDENTITY  certificate name or SHA-1; default "-" (ad hoc)
# CAL_GATE_SIGN_KEYCHAIN  keychain that holds it (optional)
# CAL_GATE_SIGN_TIMESTAMP 1 adds Apple's secure timestamp, which notarization needs
#
# The hardened runtime stops other programs from loading code into the running cal-gate to borrow its calendar access.
# A self-signed certificate has no team, so loading Sparkle needs the disable-library-validation entitlement. A program
# of the same user could therefore still start a copy of the app with a changed Sparkle.framework. Only an Apple
# Developer ID closes that: sign with entitlements that leave this one out (see RELEASING.md).
set -eu
app=${1:?usage: sign-app.sh APP}
root=$(cd "$(dirname "$0")/.." && pwd)
identity=${CAL_GATE_SIGN_IDENTITY:--}
timestamp=--timestamp=none
[ "${CAL_GATE_SIGN_TIMESTAMP:-0}" != 1 ] || timestamp=--timestamp
sign() {
    if [ -n "${CAL_GATE_SIGN_KEYCHAIN:-}" ]; then
        codesign --force --options runtime "$timestamp" --keychain "$CAL_GATE_SIGN_KEYCHAIN" --sign "$identity" "$@"
    else
        codesign --force --options runtime "$timestamp" --sign "$identity" "$@"
    fi
}
sparkle="$app/Contents/Frameworks/Sparkle.framework"
sign "$sparkle/Versions/B/Autoupdate"
sign "$sparkle/Versions/B/Updater.app"
sign "$sparkle"
sign --identifier com.alldeploy.calgate.cli "$app/Contents/MacOS/cal-gate"
sign --identifier com.alldeploy.calgate.bridge "$app/Contents/MacOS/cal-gate-human-bridge"
sign --entitlements "$root/Config/cal-gate.entitlements" "$app"
codesign --verify --deep --strict "$app"
