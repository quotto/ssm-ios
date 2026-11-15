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
if [[ -z "$simulator_id" && "${CI_XCODE_CLOUD:-}" == "TRUE" ]]; then
  simulator_id="$(xcrun simctl list devices available --json | python3 -c '
import json, re, sys
data = json.load(sys.stdin)["devices"]
candidates = []
for runtime, devices in data.items():
    match = re.search(r"iOS-(\d+)(?:-(\d+))?", runtime)
    if not match or int(match.group(1)) < 18:
        continue
    version = (int(match.group(1)), int(match.group(2) or 0))
    candidates.extend((version, device["udid"]) for device in devices
                      if device.get("isAvailable") and "iPhone" in device.get("name", ""))
if not candidates:
    raise SystemExit("No available iPhone Simulator (iOS 18 or later)")
print(max(candidates)[1])
')"
fi
: "${simulator_id:?Set SSM_E2E_SIMULATOR_ID to a dedicated iPhone Simulator UDID for local runs.}"
if ! xcrun simctl list devices booted | grep -Fq "$simulator_id"; then
  xcrun simctl boot "$simulator_id"
fi
xcrun simctl bootstatus "$simulator_id" -b

# LicenseList's pinned build plugin cannot show its trust prompt in a headless build.
# Simulator's standard "Sign to Run Locally" signature permits Firebase Auth's
# Keychain access; a completely unsigned build does not.
xcodebuild build \
  -project SimpleSubscriptionManager.xcodeproj \
  -scheme SimpleSubscriptionManager \
  -configuration Debug \
  -skipPackagePluginValidation \
  -destination "platform=iOS Simulator,id=$simulator_id" \
  -derivedDataPath "$work_dir" \
  SSM_INFOPLIST_FILE=Config/E2E-Info.plist \
  SSM_E2E_COMPILATION_CONDITIONS=E2E_TESTING \
  CODE_SIGNING_ALLOWED=YES

app_path="$work_dir/Build/Products/Debug-iphonesimulator/SimpleSubscriptionManager.app"
/usr/bin/codesign --verify --deep --strict "$app_path"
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
