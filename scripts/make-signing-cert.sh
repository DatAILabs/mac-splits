#!/bin/bash
# Creates a self-signed code-signing certificate named "Splits Dev" in the login keychain.
# Signing builds with it keeps the app's identity stable, so the Accessibility grant
# survives rebuilds. macOS asks for your login password once to trust the certificate.
set -euo pipefail

NAME="Splits Dev"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning "$KEYCHAIN" | grep -q "$NAME"; then
    echo "Certificate '$NAME' already exists."
    exit 0
fi

WORK="$(mktemp -d)"
P12_PASSWORD="$(openssl rand -hex 16)"  # only wraps the temporary import file
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/cert.conf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$WORK/cert.conf" \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem"
# macOS cannot import the AES/SHA-256 PKCS12 that OpenSSL 3+ writes by default, so ask for the older algorithms.
openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
    -macalg sha1 -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES \
    -out "$WORK/identity.p12" -passout "pass:$P12_PASSWORD"
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$P12_PASSWORD" -T /usr/bin/codesign
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$WORK/cert.pem"

echo "Created '$NAME'. Rebuild with scripts/build-app.sh; it signs with it automatically."
