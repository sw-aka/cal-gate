#!/bin/sh
# Create the two keys that sign releases, once.
#
#   sh scripts/create-signing-keys.sh FOLDER
#
# FOLDER must be outside this repository. It receives the private keys; keep a backup of it. The matching public
# parts go into Config/, to be committed. Losing the keys, or changing them later, means people must install the
# next version by hand and allow calendar access again.
set -eu
umask 077
folder=${1:?usage: create-signing-keys.sh FOLDER}
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$folder"
folder=$(cd "$folder" && pwd)
case "$folder/" in "$root"/*) echo "Choose a folder outside the repository." >&2; exit 2 ;; esac
for file in cal-gate-signing.p12 cal-gate-signing.p12.base64 cal-gate-signing-password.txt sparkle-private-key.txt; do
    [ ! -e "$folder/$file" ] || { echo "$folder/$file already exists; not replacing it." >&2; exit 1; }
done
for file in update-public-key.txt signing-certificate.sha1; do
    [ "$(cat "$root/Config/$file")" = not-set ] || { echo "Config/$file already has a key; not replacing it." >&2; exit 1; }
done
# In FOLDER and not in the shared temporary folder: the certificate's key is in there unencrypted for a moment.
tmp=$(mktemp -d "$folder/.tmp.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/cert.cnf" <<'CNF'
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = cal-gate release signing
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
openssl rand -hex 24 > "$folder/cal-gate-signing-password.txt"
openssl req -x509 -newkey rsa:3072 -nodes -days 7300 -config "$tmp/cert.cnf" -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
# macOS `security import` rejects the newer PKCS#12 defaults; OpenSSL 3 needs -legacy for the old ones, LibreSSL does not know it.
legacy=
if openssl version | grep -q '^OpenSSL [3-9]'; then legacy=-legacy; fi
# shellcheck disable=SC2086
openssl pkcs12 -export $legacy -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -name "cal-gate release signing" \
    -passout "file:$folder/cal-gate-signing-password.txt" -out "$folder/cal-gate-signing.p12" \
    -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1
base64 -i "$folder/cal-gate-signing.p12" | tr -d '\n' > "$folder/cal-gate-signing.p12.base64"
public=$(swift "$root/scripts/update-signature.swift" create "$folder/sparkle-private-key.txt")
umask 022
printf '%s\n' "$public" > "$root/Config/update-public-key.txt"
openssl x509 -in "$tmp/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' > "$root/Config/signing-certificate.sha1"
cat <<TEXT
Private keys: $folder (keep a backup, never commit them)
Public parts: Config/update-public-key.txt and Config/signing-certificate.sha1 (commit these)

GitHub secrets for the "release" environment:
  CAL_GATE_SIGNING_P12_BASE64    from cal-gate-signing.p12.base64
  CAL_GATE_SIGNING_P12_PASSWORD  from cal-gate-signing-password.txt
  SPARKLE_PRIVATE_KEY            from sparkle-private-key.txt
TEXT
