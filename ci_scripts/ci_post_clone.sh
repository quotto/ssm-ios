#!/bin/sh
set -eu

# Xcode Cloud cannot show the trust prompt for LicenseList's build plugin.
# Package.resolved pins the plugin's source revision for this build.
/usr/bin/defaults write com.apple.dt.Xcode IDESkipPackagePluginFingerprintValidatation -bool YES

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repository_root=$(CDPATH= cd -- "${script_directory}/.." && pwd)

install_firebase_plist() {
  variable_name=$1
  expected_project=$2
  destination=$3
  encoded_value=$(printenv "$variable_name" || true)

  if [ -z "$encoded_value" ]; then
    echo "error: Xcode Cloud environment variable ${variable_name} is missing." >&2
    exit 1
  fi

  printf '%s' "$encoded_value" | /usr/bin/base64 -D > "$destination"
  chmod 600 "$destination"
  actual_project=$(/usr/libexec/PlistBuddy -c 'Print :PROJECT_ID' "$destination")
  if [ "$actual_project" != "$expected_project" ]; then
    rm -f "$destination"
    echo "error: ${variable_name} contains a Firebase plist for an unexpected project." >&2
    exit 1
  fi
}

install_firebase_plist \
  STAGING_GOOGLE_SERVICE_INFO_PLIST_BASE64 \
  ssm-stg \
  "${repository_root}/Config/GoogleService-Info-Staging.plist"

install_firebase_plist \
  PRODUCTION_GOOGLE_SERVICE_INFO_PLIST_BASE64 \
  ssm-prod-97cb2 \
  "${repository_root}/Config/GoogleService-Info-Production.plist"
