#!/bin/sh
set -eu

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
  Config/GoogleService-Info-Staging.plist

install_firebase_plist \
  PRODUCTION_GOOGLE_SERVICE_INFO_PLIST_BASE64 \
  ssm-prod-97cb2 \
  Config/GoogleService-Info-Production.plist
