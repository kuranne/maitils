#!/usr/bin/env bash
set -euo pipefail

# One-time local/maintainer setup for a self-signed macOS Code Signing certificate.
# Stores the key + cert in the login keychain and optionally trusts it for codeSign
# in System.keychain so TCC Accessibility/Screen Recording permissions persist across builds.
# Never run this on end-user machines; end users should use Developer ID or quarantine removal.

CERT_NAME="${MAITILS_LOCAL_CERT_NAME:-Maitils Signing}"
DAYS="3650"
EXPORT_P12=""
COPY_BASE64="0"
DO_TRUST="1"
FORCE="0"
P12_PASSWORD="${P12_PASSWORD:-}"
LOGIN_KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
OPENSSL_BIN="/usr/bin/openssl"

usage() {
    cat <<EOF
Usage: $0 [options]

Creates a self-signed macOS Code Signing certificate in the login keychain,
trusts it for code signing in System.keychain (requires sudo once), and
optionally exports an encrypted .p12 or copies its base64 for GitHub Secrets.

Options:
  --name <name>           Certificate common name (default: "$CERT_NAME")
  --days <n>              Validity period in days (default: $DAYS)
  --export-p12 <path>     Save encrypted .p12 bundle to <path> (chmod 600)
  --copy-base64           Copy base64-encoded .p12 to clipboard via pbcopy
  --p12-password <pass>   Password for exported .p12 (prefer env P12_PASSWORD or prompt)
  --no-trust              Skip sudo System.keychain trust step
  --force                 Create a new certificate even if one with --name exists
  -h, --help              Show this help message

Example (create, trust, and copy base64 for MACOS_CERT_P12_BASE64):
  $0 --copy-base64
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --name)
            CERT_NAME="${2:-}"
            shift 2
            ;;
        --days)
            DAYS="${2:-}"
            shift 2
            ;;
        --export-p12)
            EXPORT_P12="${2:-}"
            shift 2
            ;;
        --copy-base64)
            COPY_BASE64="1"
            shift
            ;;
        --p12-password)
            P12_PASSWORD="${2:-}"
            shift 2
            ;;
        --no-trust)
            DO_TRUST="0"
            shift
            ;;
        --force)
            FORCE="1"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'." >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ -z "$CERT_NAME" ]]; then
    echo "Error: Certificate name must not be empty." >&2
    exit 1
fi

if ! [[ "$DAYS" =~ ^[0-9]+$ ]] || (( DAYS < 1 )); then
    echo "Error: --days must be a positive integer." >&2
    exit 1
fi

if [[ ! -x "$OPENSSL_BIN" ]]; then
    OPENSSL_BIN="$(command -v openssl)"
fi

EXISTING_ID="$(security find-identity -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null \
    | awk -v name="\"${CERT_NAME}\"" 'index($0, name) > 0 {print $2; exit}' || true)"

if [[ -n "$EXISTING_ID" && "$FORCE" != "1" ]]; then
    echo "Certificate '${CERT_NAME}' already exists in login keychain (${EXISTING_ID})."
    if [[ -n "$EXPORT_P12" || "$COPY_BASE64" == "1" ]]; then
        echo "To re-create and export a fresh .p12, re-run with --force." >&2
        exit 1
    fi
    if [[ "$DO_TRUST" == "1" ]]; then
        echo "Checking trust status..."
        TRUSTED_ID="$(security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null \
            | awk -v name="\"${CERT_NAME}\"" 'index($0, name) > 0 {print $2; exit}' || true)"
        if [[ -n "$TRUSTED_ID" ]]; then
            echo "Already trusted and valid for code signing (${TRUSTED_ID})."
        else
            echo "Certificate exists but is not yet trusted. Re-run with --force or trust it in Keychain Access." >&2
            exit 1
        fi
    fi
    exit 0
fi

NEEDS_EXPORT_PASS="0"
if [[ -n "$EXPORT_P12" || "$COPY_BASE64" == "1" ]]; then
    NEEDS_EXPORT_PASS="1"
    if [[ -z "$P12_PASSWORD" ]]; then
        read -r -s -p "Enter password for exported .p12: " P12_PASSWORD
        echo
        read -r -s -p "Confirm password: " P12_PASSWORD_CONFIRM
        echo
        if [[ "$P12_PASSWORD" != "$P12_PASSWORD_CONFIRM" ]]; then
            echo "Error: Passwords do not match." >&2
            exit 1
        fi
        unset P12_PASSWORD_CONFIRM
    fi
    if [[ -z "$P12_PASSWORD" ]]; then
        echo "Error: .p12 password must not be empty." >&2
        exit 1
    fi
fi

TMP_DIR="$(mktemp -d -t maitils-sign.XXXXXX)"
chmod 700 "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT
umask 077

OPENSSL_CNF="$TMP_DIR/openssl.cnf"
KEY_PEM="$TMP_DIR/key.pem"
CERT_PEM="$TMP_DIR/cert.pem"
TEMP_P12="$TMP_DIR/cert.p12"

# Escape backslash and double quotes? Keep config minimal and pass CN via -subj after stripping slashes.
SAFE_CN="${CERT_NAME//\//-}"
cat > "$OPENSSL_CNF" <<EOF
[req]
distinguished_name = dn
x509_extensions = codesign_ext
prompt = no

[dn]
CN = ${SAFE_CN}

[codesign_ext]
basicConstraints = critical, CA:true
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

IMPORT_PASS="$P12_PASSWORD"
if [[ -z "$IMPORT_PASS" ]]; then
    IMPORT_PASS="$("$OPENSSL_BIN" rand -hex 24)"
fi

echo "Generating self-signed Code Signing certificate '${CERT_NAME}' (${DAYS} days)..."
"$OPENSSL_BIN" req -x509 -newkey rsa:2048 -nodes \
    -keyout "$KEY_PEM" \
    -out "$CERT_PEM" \
    -days "$DAYS" \
    -sha256 \
    -config "$OPENSSL_CNF" \
    -extensions codesign_ext >/dev/null 2>&1

"$OPENSSL_BIN" pkcs12 -export \
    -inkey "$KEY_PEM" \
    -in "$CERT_PEM" \
    -name "$CERT_NAME" \
    -passout "pass:${IMPORT_PASS}" \
    -out "$TEMP_P12"

echo "Importing certificate into login keychain..."
security import "$TEMP_P12" \
    -k "$LOGIN_KEYCHAIN" \
    -P "$IMPORT_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null

if [[ "$DO_TRUST" == "1" ]]; then
    echo "Trusting certificate for code signing in System.keychain (sudo prompt may appear)..."
    sudo security add-trusted-cert -d -r trustRoot -p codeSign \
        -k /Library/Keychains/System.keychain \
        "$CERT_PEM"
fi

if [[ -n "$EXPORT_P12" ]]; then
    mkdir -p "$(dirname "$EXPORT_P12")"
    cp "$TEMP_P12" "$EXPORT_P12"
    chmod 600 "$EXPORT_P12"
    echo "Exported encrypted .p12 to: $EXPORT_P12 (mode 600)"
fi

if [[ "$COPY_BASE64" == "1" ]]; then
    base64 -i "$TEMP_P12" | tr -d '\n' | pbcopy
    echo "Copied base64-encoded .p12 to clipboard (paste into GitHub Secret MACOS_CERT_P12_BASE64)."
    echo "Also set GitHub Secret MACOS_CERT_PASSWORD to the password you entered."
fi

echo
echo "Verifying code-signing identities:"
security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" | awk -v name="\"${CERT_NAME}\"" 'index($0, name) > 0 || /valid identities found/'
echo
echo "Done! Local builds via build-app.sh will auto-detect '${CERT_NAME}'."
if [[ "$NEEDS_EXPORT_PASS" == "1" ]]; then
    echo "Remember: never commit .p12 files or passwords to Git."
fi
