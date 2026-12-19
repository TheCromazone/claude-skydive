#!/bin/zsh
# Makes a signing certificate called "Claude Skydive Local Signing" that stays on this Mac. scripts/build-app.sh
# finds it by name and signs every build with it, so macOS keeps the permissions you gave instead of forgetting
# them at each build. Run it once.
#
# No other Mac trusts this certificate, and it can sign nothing for anyone else. To take it back, delete
# "Claude Skydive Local Signing" in Keychain Access. The first build after this asks to use the key: choose Always Allow.
#
# Usage: scripts/local-identity.sh            KEYCHAIN=<file> puts it in another keychain than your login keychain.
set -euo pipefail

name="Claude Skydive Local Signing"
keychain="${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

if security find-identity -p codesigning "$keychain" | grep -q "\"$name\""; then
  echo "“$name” is already in $keychain. Nothing to do."
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat > "$work/cert.conf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

# The private key exists outside the keychain only for these few lines, in a folder that is deleted on the way out.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/cert.conf" \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
pass="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -name "$name" \
  -out "$work/identity.p12" -passout "pass:$pass"
# -x: the key can be used to sign, but not copied out again.
security import "$work/identity.p12" -k "$keychain" -P "$pass" -x -T /usr/bin/codesign >/dev/null

if ! security find-identity -p codesigning "$keychain" | grep -q "\"$name\""; then
  echo "The certificate was added, but macOS does not list it for signing. Nothing else was changed." >&2
  exit 1
fi
echo "Added “$name” to $keychain."
echo "Build again with scripts/build-app.sh --install. Then give the permissions once more: they stay from then on."
