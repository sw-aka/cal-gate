# Releasing

Releases are built by the **Release** workflow and published on GitHub. Each has the app as a ZIP, its SHA-256 checksum, and `appcast.xml`, the signed feed that installed copies read to find updates.

## Build it yourself

You need macOS 14 or later and a recent Xcode; the Command Line Tools alone are not enough. No keys are needed.

```sh
sh scripts/build-app.sh
open dist
```

This makes `dist/cal-gate.app` for this Mac only. It has an ad hoc signature and does not look for updates. macOS asks for calendar access again after each build, because the signature changes.

## Once: create the keys

Two keys sign a release:

- a self-signed code signing certificate. macOS ties the Calendars and Reminders permission to it, so it must stay the same;
- an Ed25519 key for updates. The app accepts only updates and an `appcast.xml` signed with it.

Create both in a folder outside this repository:

```sh
sh scripts/create-signing-keys.sh ~/cal-gate-keys
```

Back that folder up somewhere safe. If the keys are lost, people have to install the next version by hand and allow calendar access again.

The script also writes the public parts to `Config/update-public-key.txt` and `Config/signing-certificate.sha1`. Commit those two files to `main` before the first release.

The commit you release must contain both files with their keys. While they say `not-set`, the workflow stops. People also compare their download with `Config/signing-certificate.sha1`, as the README describes.

## Once: set up GitHub

In the repository's settings, create an environment named `release`, let only the `main` branch use it, and add yourself as a required reviewer. Give it three secrets from the key folder:

| Secret | File |
|---|---|
| `CAL_GATE_SIGNING_P12_BASE64` | `cal-gate-signing.p12.base64` |
| `CAL_GATE_SIGNING_P12_PASSWORD` | `cal-gate-signing-password.txt` |
| `SPARKLE_PRIVATE_KEY` | `sparkle-private-key.txt` |

Anyone who holds a token of yours with administration rights can switch off these protections and publish a signed update. Keep no long-lived token with such rights, and do not let administrators bypass the reviewer.

As soon as the repository is public, switch on **Private vulnerability reporting** under **Settings > Advanced Security**: [SECURITY.md](SECURITY.md) sends people there.

## Each release

1. Merge everything into `main`. Check that neither of the two key files in `Config/` says `not-set`.
2. Choose **Actions > Release > Run workflow** on `main` and enter a version higher than every earlier one, such as `1.2.0`.
3. Approve the `release` job within a day. After that the built app is deleted and the job fails, so start a new run; the same version can be used again.

The first job compiles the app and has no access to the keys. It uses the Xcode named in the workflow, the one cal-gate is tested with; change it there when you move to a new one. The second signs what the first one built, checks the signatures against `Config/`, and publishes.

With **immutable releases** switched on in the repository settings, the files of a release can never be replaced; its notes can. Mend a bad release with a higher version.

Do not edit `appcast.xml` in a release: the signature covers every byte. Installed copies ignore a feed that is changed or unsigned. **Check for updates** then shows an error and the daily check stays silent, until a correctly signed feed is back.

## Test a release build locally

With throwaway keys, in a copy of the repository:

```sh
echo not-set > Config/update-public-key.txt
echo not-set > Config/signing-certificate.sha1
sh scripts/create-signing-keys.sh /tmp/test-keys
CAL_GATE_REPOSITORY=owner/name sh scripts/build-app.sh 0.0.1
```

This checks the build job. Never commit the throwaway `Config/` files. `scripts/import-signing-certificate.sh` is for a GitHub runner: it adds a keychain to your search list, which you would have to take out again.

## Moving to an Apple Developer ID

1. Put the Developer ID certificate in the two signing secrets, and its SHA-1 in `Config/signing-certificate.sha1`.
2. Copy `Config/cal-gate.entitlements` to `Config/developer-id.entitlements` and remove `com.apple.security.cs.disable-library-validation` from the copy. In `scripts/sign-app.sh`, use the copy only when signing with the Developer ID. Local builds have no team and do not start without that entitlement, so they keep the original.
3. Create an App Store Connect API key, add it to the `release` environment as secrets (the key file, its key ID and the issuer ID), and pass them to the **Sign and package** step in the workflow.
4. In `scripts/package-release.sh`, right after the first signature check and before the ZIP is made, zip the app, send it with `xcrun notarytool submit ZIP --key FILE --key-id ID --issuer ID --wait`, and run `xcrun stapler staple` on the app. The steps after that package the stapled app.

Signing adds Apple's timestamp by itself when the certificate is a Developer ID.

The update key stays the same, so installed copies can update across the change. macOS then asks for calendar access once more, because the certificate is different.
