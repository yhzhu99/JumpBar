#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${1:-JumpBar Local Codesign}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" | grep -Fq "\"$CERT_NAME\""; then
    echo "Code signing identity \"$CERT_NAME\" already exists in login keychain."
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/cert.cfg" <<EOF
[ req ]
distinguished_name = req_dn
x509_extensions = codesign_ext
prompt = no

[ req_dn ]
CN = $CERT_NAME

[ codesign_ext ]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

if ! openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP_DIR/key.pem" \
    -out "$TMP_DIR/cert.pem" \
    -days 3650 \
    -config "$TMP_DIR/cert.cfg" \
    >"$TMP_DIR/openssl.log" 2>&1; then
    echo "Error: Failed to generate self-signed code signing certificate:" >&2
    cat "$TMP_DIR/openssl.log" >&2
    exit 1
fi

PKCS12_ARGS=(-export -inkey "$TMP_DIR/key.pem" -in "$TMP_DIR/cert.pem" -out "$TMP_DIR/identity.p12" -passout pass:jumpbar-local)
if openssl version 2>/dev/null | grep -q '^OpenSSL 3'; then
    PKCS12_ARGS+=(-legacy)
fi

if ! openssl pkcs12 "${PKCS12_ARGS[@]}" >"$TMP_DIR/openssl.log" 2>&1; then
    echo "Error: Failed to export PKCS#12 code signing bundle:" >&2
    cat "$TMP_DIR/openssl.log" >&2
    exit 1
fi

security import "$TMP_DIR/identity.p12" \
    -k "$KEYCHAIN" \
    -P jumpbar-local \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null

security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem"

if ! security find-identity -v -p codesigning "$KEYCHAIN" | grep -Fq "\"$CERT_NAME\""; then
    echo "Error: Imported certificate \"$CERT_NAME\" was not verified as a valid codesigning identity in $KEYCHAIN." >&2
    exit 1
fi

echo "Created and trusted local code signing identity: \"$CERT_NAME\""
echo "macOS Accessibility permissions will now persist across local rebuilds."
