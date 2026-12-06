#!/bin/bash
# Validate local Developer ID, notary, and FSKit provisioning files, then upload them
# as GitHub Actions secrets used by .github/workflows/release.yml.
#
# Usage:
#   scripts/configure-github-release-secrets.sh \
#     --app-p12 DeveloperIDApp.p12 --p12-password-env P12_PASSWORD \
#     [--installer-p12 DeveloperIDInstaller.p12] \
#     --notary-key AuthKey_ABC123.p8 --key-id ABC123 --issuer-id <uuid> \
#     --profile MontserratFSKit.provisionprofile \
#     [--repo cwmoriarty/montserrat] [--check | --dry-run]
#
#   --check    Validate files only. Upload nothing.
#   --dry-run  Validate and print the secrets that would be set. Upload nothing.
set -euo pipefail

REPO="cwmoriarty/montserrat"
MODE="upload"
APP_P12="" INST_P12="" P12_PW_ENV="P12_PASSWORD"
NOTARY_KEY="" KEY_ID="" ISSUER_ID="" PROFILE=""
FSKIT_ENTITLEMENT="com.apple.developer.fskit.fsmodule"

die() { echo "error: $*" >&2; exit 1; }
ok() { echo "  [OK] $*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --app-p12) APP_P12="$2"; shift 2 ;;
        --installer-p12) INST_P12="$2"; shift 2 ;;
        --p12-password-env) P12_PW_ENV="$2"; shift 2 ;;
        --notary-key) NOTARY_KEY="$2"; shift 2 ;;
        --key-id) KEY_ID="$2"; shift 2 ;;
        --issuer-id) ISSUER_ID="$2"; shift 2 ;;
        --profile) PROFILE="$2"; shift 2 ;;
        --repo) REPO="$2"; shift 2 ;;
        --check) MODE="check"; shift ;;
        --dry-run) MODE="dry-run"; shift ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

P12_PW="${!P12_PW_ENV:-}"

echo "==> Validating release signing inputs"

# 1. Developer ID Application certificate
[ -f "$APP_P12" ] || die "--app-p12 file not found: ${APP_P12:-<unset>}"
[ -n "$P12_PW" ] || die "set the .p12 password in \$$P12_PW_ENV"
check_p12() {
    local f="$1" want="$2" subj
    subj="$(openssl pkcs12 -in "$f" -nokeys -passin "pass:$P12_PW" -legacy 2>/dev/null | openssl x509 -noout -subject 2>/dev/null \
        || openssl pkcs12 -in "$f" -nokeys -passin "pass:$P12_PW" 2>/dev/null | openssl x509 -noout -subject 2>/dev/null)" \
        || die "cannot open $f (wrong password or not PKCS#12)"
    echo "$subj" | grep -q "$want" || die "$f is not a '$want' certificate ($subj)"
    ok "$want certificate: $(basename "$f")"
}
check_p12 "$APP_P12" "Developer ID Application"
[ -z "$INST_P12" ] || { [ -f "$INST_P12" ] || die "installer .p12 not found"; check_p12 "$INST_P12" "Developer ID Installer"; }

# 2. App Store Connect notary API key
[ -f "$NOTARY_KEY" ] || die "--notary-key file not found: ${NOTARY_KEY:-<unset>}"
grep -q "BEGIN PRIVATE KEY" "$NOTARY_KEY" || die "$NOTARY_KEY is not a .p8 private key"
[[ "$KEY_ID" =~ ^[A-Z0-9]{10}$ ]] || die "--key-id must be a 10-character App Store Connect key ID"
[[ "$ISSUER_ID" =~ ^[0-9a-fA-F-]{36}$ ]] || die "--issuer-id must be a UUID"
ok "Notary API key $KEY_ID"

# 3. FSKit provisioning profile
[ -f "$PROFILE" ] || die "--profile file not found: ${PROFILE:-<unset>}"
PLIST="$(security cms -D -i "$PROFILE" 2>/dev/null)" || die "cannot decode provisioning profile"
echo "$PLIST" | grep -q "$FSKIT_ENTITLEMENT" || die "profile lacks $FSKIT_ENTITLEMENT entitlement"
EXP="$(echo "$PLIST" | plutil -extract ExpirationDate raw -o - - 2>/dev/null || true)"
if [ -n "$EXP" ]; then
    exp_epoch="$(date -j -f "%Y-%m-%dT%H:%M:%SZ" "$EXP" +%s 2>/dev/null || echo 0)"
    [ "$exp_epoch" -gt "$(date +%s)" ] || die "provisioning profile expired on $EXP"
fi
ok "FSKit provisioning profile (${EXP:-no expiry date})"

[ "$MODE" = "check" ] && { echo "==> All inputs valid. (--check: nothing uploaded)"; exit 0; }

b64() { base64 < "$1" | tr -d '\n'; }
declare -a NAMES VALUES
add() { NAMES+=("$1"); VALUES+=("$2"); }
add DEVELOPER_ID_CERT_BASE64 "$(b64 "$APP_P12")"
add DEVELOPER_ID_CERT_PASSWORD "$P12_PW"
[ -z "$INST_P12" ] || add DEVELOPER_ID_INSTALLER_CERT_BASE64 "$(b64 "$INST_P12")"
add APPLE_NOTARY_KEY_BASE64 "$(b64 "$NOTARY_KEY")"
add APPLE_NOTARY_KEY_ID "$KEY_ID"
add APPLE_NOTARY_ISSUER_ID "$ISSUER_ID"
add FSKIT_PROVISIONPROFILE_BASE64 "$(b64 "$PROFILE")"

if [ "$MODE" = "dry-run" ]; then
    echo "==> Would set ${#NAMES[@]} secrets on $REPO:"
    for n in "${NAMES[@]}"; do echo "    $n"; done
    exit 0
fi

command -v gh >/dev/null || die "GitHub CLI (gh) is required"
echo "==> Uploading ${#NAMES[@]} secrets to $REPO"
for i in "${!NAMES[@]}"; do
    printf '%s' "${VALUES[$i]}" | gh secret set "${NAMES[$i]}" --repo "$REPO" --body -
    ok "${NAMES[$i]}"
done
echo "==> Done. Tag a release (git tag vX.Y.Z && git push origin vX.Y.Z) to run signed packaging."
