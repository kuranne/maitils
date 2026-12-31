#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-setup}"

export_env() {
    local key="$1"
    local value="$2"
    if [[ -n "${GITHUB_ENV:-}" ]]; then
        printf '%s=%s\n' "$key" "$value" >> "$GITHUB_ENV"
    fi
}

case "$MODE" in
    setup)
        if [[ -n "${MACOS_CERT_P12_BASE64:-}" && -n "${MACOS_CERT_PASSWORD:-}" ]]; then
            TMP_DIR="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
            KEYCHAIN_PATH="$TMP_DIR/maitils-release.keychain-db"
            CERT_PATH="$TMP_DIR/maitils-cert.p12"
            KEYCHAIN_PASSWORD="$(uuidgen)"

            printf '%s' "$MACOS_CERT_P12_BASE64" | base64 --decode > "$CERT_PATH"
            security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
            security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
            security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
            security import "$CERT_PATH" -P "$MACOS_CERT_PASSWORD" -A -t cert -f pkcs12 -k "$KEYCHAIN_PATH"
            security set-key-partition-list -S apple-tool:,apple:,codesign: -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
            # shellcheck disable=SC2046
            security list-keychains -d user -s "$KEYCHAIN_PATH" $(security list-keychains -d user | tr -d '"')

            IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN_PATH" | awk -F'"' '/Developer ID Application:/{print $2; exit}')"
            if [[ -z "$IDENTITY" ]]; then
                echo "Error: No 'Developer ID Application' identity found in imported certificate." >&2
                exit 1
            fi

            export_env "MAITILS_SIGN_IDENTITY" "$IDENTITY"
            export_env "MAITILS_HARDENED_RUNTIME" "1"
            export_env "MAITILS_TEMP_KEYCHAIN" "$KEYCHAIN_PATH"
            export_env "MAITILS_TEMP_CERT" "$CERT_PATH"
            echo "Configured Developer ID signing with Hardened Runtime."
        else
            export_env "MAITILS_SIGN_IDENTITY" "-"
            export_env "MAITILS_HARDENED_RUNTIME" "0"
            echo "Developer ID secrets not configured; falling back to ad-hoc signing."
        fi
        ;;
    cleanup)
        if [[ -n "${MAITILS_TEMP_KEYCHAIN:-}" ]]; then
            security delete-keychain "$MAITILS_TEMP_KEYCHAIN" || true
        fi
        rm -f "${MAITILS_TEMP_CERT:-}" "${MAITILS_TEMP_NOTARY_KEY:-}"
        ;;
    *)
        echo "Usage: $0 [setup|cleanup]" >&2
        exit 1
        ;;
esac
