#!/bin/zsh
# Creates a self-signed code-signing identity "MeetRecorder Local Signing" in the login keychain.
# build_app.sh signs with it when present, so rebuilt apps keep the same designated requirement
# and macOS keeps the Screen Recording / Microphone permissions across builds.
set -euo pipefail

IDENTITY="MeetRecorder Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning "$KEYCHAIN" | grep -qF "\"$IDENTITY\""; then
    echo "Already exists: $IDENTITY"
    exit 0
fi

WORK_DIR="$(mktemp -d -t meetrecorder-cert-XXXXXX)"
trap 'rm -rf -- "$WORK_DIR"' EXIT INT TERM

cat > "$WORK_DIR/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -config "$WORK_DIR/cert.cnf" \
    -keyout "$WORK_DIR/key.pem" -out "$WORK_DIR/cert.pem" 2>/dev/null

# The PKCS#12 password only protects the file during import; it is discarded with WORK_DIR.
P12_PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$WORK_DIR/key.pem" -in "$WORK_DIR/cert.pem" \
    -name "$IDENTITY" -passout "pass:$P12_PASS" -out "$WORK_DIR/identity.p12"

security import "$WORK_DIR/identity.p12" -k "$KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign
# No trust setting is needed: codesign accepts the untrusted identity, and macOS privacy permissions
# match the app by its designated requirement (bundle identifier + this certificate's hash).

echo "Created: $IDENTITY"
