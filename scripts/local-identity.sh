#!/usr/bin/env bash
set -euo pipefail

# Creates a self-signed code-signing identity so local rebuilds keep stable macOS TCC permissions.
CERT_NAME="${1:-Glider Local Dev}"

if security find-identity -v -p codesigning | grep -q "\"$CERT_NAME\""; then
  echo "Code-signing identity '$CERT_NAME' already exists:"
  security find-identity -v -p codesigning | grep "\"$CERT_NAME\""
  echo "Build with: SIGN_IDENTITY=\"$CERT_NAME\" ./scripts/build-app.sh"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/cert.cfg" <<EOF
[ req ]
distinguished_name = req_dn
x509_extensions = v3_codesign
prompt = no

[ req_dn ]
CN = $CERT_NAME

[ v3_codesign ]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 1825 \
  -config "$TMP_DIR/cert.cfg" 2>/dev/null

openssl pkcs12 -export \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -out "$TMP_DIR/identity.p12" \
  -passout pass:glider-local-dev

security import "$TMP_DIR/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "glider-local-dev" -T /usr/bin/codesign
echo "Imported '$CERT_NAME' into login keychain."
echo "Trust it for Code Signing in Keychain Access if prompted, then build with:"
echo "  SIGN_IDENTITY=\"$CERT_NAME\" ./scripts/build-app.sh"
