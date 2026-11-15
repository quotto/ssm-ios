#!/bin/bash
set -euo pipefail
cd "${CI_PRIMARY_REPOSITORY_PATH:-$(dirname "$0")/..}"

work_dir="${SSM_E2E_DERIVED_DATA_PATH:-${CI_DERIVED_DATA_PATH:-$PWD/DerivedData}/ssm-maestro}"
mkdir -p "$work_dir"

if [[ -n "${STAGING_FIREBASE_PLIST_BASE64:-}" ]]; then
  printf '%s' "$STAGING_FIREBASE_PLIST_BASE64" | base64 --decode > Config/GoogleService-Info-Staging.plist
  /usr/libexec/PlistBuddy -c 'Print :PROJECT_ID' Config/GoogleService-Info-Staging.plist >/dev/null
fi

java_major="$(java -version 2>&1 | sed -nE '1s/.*version "([0-9]+).*/\1/p' || true)"
if [[ -z "$java_major" || "$java_major" -lt 17 ]] && command -v brew >/dev/null 2>&1; then
  brew install openjdk@17
  export PATH="$(brew --prefix openjdk@17)/bin:$PATH"
  java_major="$(java -version 2>&1 | sed -nE '1s/.*version "([0-9]+).*/\1/p' || true)"
fi
if [[ -z "$java_major" || "$java_major" -lt 17 ]]; then
  echo 'Java 17 or later is required for Maestro.' >&2
  exit 1
fi
if ! command -v maestro >/dev/null 2>&1; then
  curl -fsSL https://get.maestro.mobile.dev | bash
  export PATH="$HOME/.maestro/bin:$PATH"
fi

simulator_id="${SSM_E2E_SIMULATOR_ID:-}"
if [[ -z "$simulator_id" && ( -n "${CI_PRIMARY_REPOSITORY_PATH:-}" || "${GITHUB_ACTIONS:-}" == "true" ) ]]; then
  simulator_id="$(xcrun simctl list devices available --json | python3 -c '
import json,sys
devices = [d for runtime, group in json.load(sys.stdin)["devices"].items()
           if "iOS-" in runtime and int(runtime.split("iOS-")[1].split("-")[0]) >= 18
           for d in group if d.get("isAvailable") and "iPhone" in d.get("name", "")]
if not devices: raise SystemExit("No available iPhone Simulator")
print(devices[0]["udid"])
')"
fi
: "${simulator_id:?Set SSM_E2E_SIMULATOR_ID to a dedicated iPhone Simulator UDID for local runs.}"
if ! xcrun simctl list devices booted | grep -Fq "$simulator_id"; then
  xcrun simctl boot "$simulator_id"
fi
xcrun simctl bootstatus "$simulator_id" -b

# LicenseList's pinned build plugin cannot show its trust prompt on a CI runner.
xcodebuild build \
  -project SimpleSubscriptionManager.xcodeproj \
  -scheme SimpleSubscriptionManager \
  -configuration Debug \
  -skipPackagePluginValidation \
  -destination "platform=iOS Simulator,id=$simulator_id" \
  -derivedDataPath "$work_dir" \
  SSM_INFOPLIST_FILE=Config/E2E-Info.plist \
  SSM_E2E_COMPILATION_CONDITIONS=E2E_TESTING \
  CODE_SIGNING_ALLOWED=NO

app_path="$work_dir/Build/Products/Debug-iphonesimulator/SimpleSubscriptionManager.app"
if [[ -n "${E2E_CERTIFICATE_BASE64:-}${E2E_CERTIFICATE_PASSWORD:-}${E2E_PROVISION_PROFILE_BASE64:-}" ]]; then
  : "${E2E_CERTIFICATE_BASE64:?Set E2E_CERTIFICATE_BASE64 for signed E2E.}"
  : "${E2E_CERTIFICATE_PASSWORD:?Set E2E_CERTIFICATE_PASSWORD for signed E2E.}"
  : "${E2E_PROVISION_PROFILE_BASE64:?Set E2E_PROVISION_PROFILE_BASE64 for signed E2E.}"
  signing_dir="$(mktemp -d "${RUNNER_TEMP:-$work_dir}/ssm-e2e-signing.XXXXXX")"
  certificate_path="$signing_dir/development.p12"
  profile_path="$signing_dir/development.mobileprovision"
  profile_plist="$signing_dir/profile.plist"
  keychain_path="$signing_dir/signing.keychain-db"
  keychain_password="$(openssl rand -hex 24)"
  cleanup_signing() {
    security delete-keychain "$keychain_path" >/dev/null 2>&1 || true
    rm -f "$certificate_path" "$profile_path" "$profile_plist"
    rmdir "$signing_dir" 2>/dev/null || true
  }
  trap cleanup_signing EXIT
  printf '%s' "$E2E_CERTIFICATE_BASE64" | base64 --decode > "$certificate_path"
  printf '%s' "$E2E_PROVISION_PROFILE_BASE64" | base64 --decode > "$profile_path"
  security cms -D -i "$profile_path" > "$profile_plist"
  test "$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$profile_plist")" = 'MM4G8YRVBB'
  test "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$profile_plist")" = \
    'MM4G8YRVBB.com.simplesubscriptionmanager'
  test "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:keychain-access-groups:0' "$profile_plist")" = \
    'MM4G8YRVBB.com.simplesubscriptionmanager'
  security create-keychain -p "$keychain_password" "$keychain_path"
  security set-keychain-settings -lut 21600 "$keychain_path"
  security unlock-keychain -p "$keychain_password" "$keychain_path"
  security import "$certificate_path" -P "$E2E_CERTIFICATE_PASSWORD" \
    -T /usr/bin/codesign -t cert -f pkcs12 -k "$keychain_path"
  security set-key-partition-list -S apple-tool:,apple: -k "$keychain_password" "$keychain_path"
  signing_identity="$(security find-identity -v -p codesigning "$keychain_path" | \
    awk '/Apple Development:/ && /MM4G8YRVBB/ { print $2; exit }')"
  : "${signing_identity:?The certificate must contain an Apple Development identity for team MM4G8YRVBB.}"
  cp "$profile_path" "$app_path/embedded.mobileprovision"
  /usr/bin/codesign --force --sign "$signing_identity" --keychain "$keychain_path" \
    --entitlements Config/E2E.entitlements "$app_path"
  /usr/bin/codesign --verify "$app_path"
  test "$(/usr/bin/codesign -dv --verbose=4 "$app_path" 2>&1 | sed -n 's/^TeamIdentifier=//p')" = 'MM4G8YRVBB'
  /usr/bin/codesign -d --entitlements :- "$app_path" > "$work_dir/e2e-signed-entitlements.plist" 2>/dev/null
  test "$(/usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:0' "$work_dir/e2e-signed-entitlements.plist")" = \
    'MM4G8YRVBB.com.simplesubscriptionmanager'
else
  echo 'E2E signing secrets are absent; Firebase Auth sharing scenarios need a development signature.' >&2
fi
xcrun simctl install "$simulator_id" "$app_path"
xcrun simctl launch "$simulator_id" com.simplesubscriptionmanager
xcrun simctl terminate "$simulator_id" com.simplesubscriptionmanager
artifact_dir="$work_dir/maestro-artifacts"
mkdir -p "$artifact_dir"
xcrun simctl ui "$simulator_id" content_size accessibility-extra-large
large_text_result=0
MAESTRO_CLI_NO_ANALYTICS=1 maestro --device "$simulator_id" test \
  --test-output-dir "$artifact_dir/large-text" --debug-output "$artifact_dir/large-text" \
  --format JUNIT --output "$work_dir/maestro-large-text-junit.xml" .maestro/00068.yaml || large_text_result=$?
xcrun simctl ui "$simulator_id" content_size large

regular_result=0
MAESTRO_CLI_NO_ANALYTICS=1 maestro --device "$simulator_id" test \
  --test-output-dir "$artifact_dir/regular" --debug-output "$artifact_dir/regular" \
  --exclude-tags large-text --format JUNIT --output "$work_dir/maestro-junit.xml" .maestro || regular_result=$?
if (( large_text_result != 0 || regular_result != 0 )); then
  python3 ci_scripts/print_maestro_failures.py "$artifact_dir"
  exit 1
fi
