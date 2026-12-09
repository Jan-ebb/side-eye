#!/bin/bash
# Side Eye's own signing certificate. Every build signed with it is the same app to macOS, so what a
# person allowed once stays allowed after an update: the Keychain items Usage reads, Accessibility
# for Antigravity, Automation for terminals. Builds signed ad-hoc look like a new app each time.
#
#   ./Scripts/signing.sh create <folder>
#       Makes a self-signed certificate, valid 20 years, for code signing only. Writes
#       <folder>/side-eye-signing.p12 and <folder>/password. Keep both safe and private: a new
#       certificate makes macOS ask everyone once more. No Apple account is involved.
#
#   ./Scripts/signing.sh keychain <p12> <password> <keychain path>
#       Imports the certificate into a keychain of its own, made for one build, and prints the
#       identity to sign with. package.sh does this itself when given SIDE_EYE_SIGNING_P12.
#
# For a release, the certificate goes to GitHub as two secrets: SIDE_EYE_SIGNING_P12 (the file in
# base64) and SIDE_EYE_SIGNING_PASSWORD.
set -euo pipefail

# The system's LibreSSL writes a .p12 that `security import` reads without extra options.
openssl=/usr/bin/openssl

case "${1:-}" in
create)
  folder="${2:?folder}"
  mkdir -p "$folder"
  chmod 700 "$folder"
  if [[ -e "$folder/side-eye-signing.p12" ]]; then
    echo "$folder/side-eye-signing.p12 exists; keep using it" >&2
    exit 1
  fi
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  cat > "$work/cert.cnf" <<'CNF'
[req]
distinguished_name = name
x509_extensions = codesign
prompt = no
[name]
CN = Side Eye Signing
O = Side Eye
[codesign]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF
  "$openssl" req -x509 -newkey rsa:3072 -nodes -days 7305 -sha256 \
    -config "$work/cert.cnf" -keyout "$work/key.pem" -out "$work/cert.pem" 2> /dev/null
  "$openssl" rand -base64 24 | tr -d '\n' > "$folder/password"
  chmod 600 "$folder/password"
  "$openssl" pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -name "Side Eye Signing" \
    -out "$folder/side-eye-signing.p12" -passout "file:$folder/password"
  chmod 600 "$folder/side-eye-signing.p12"
  "$openssl" x509 -in "$work/cert.pem" -noout -subject -enddate -fingerprint -sha1
  ;;
keychain)
  p12="${2:?p12}"
  password="${3:?password}"
  keychain="${4:?keychain path}"
  keychain_password="$("$openssl" rand -base64 24)"
  rm -f "$keychain"
  /usr/bin/security create-keychain -p "$keychain_password" "$keychain"
  /usr/bin/security set-keychain-settings "$keychain"
  /usr/bin/security unlock-keychain -p "$keychain_password" "$keychain"
  /usr/bin/security import "$p12" -k "$keychain" -P "$password" -T /usr/bin/codesign > /dev/null
  # Lets codesign use the key without a dialog.
  /usr/bin/security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$keychain" > /dev/null
  /usr/bin/security find-certificate -c "Side Eye Signing" -Z "$keychain" | awk '/SHA-1 hash/ {print $3; exit}'
  ;;
*)
  sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
  ;;
esac
