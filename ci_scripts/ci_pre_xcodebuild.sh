#!/bin/bash
set -eu

# テスト実行用ワーカーは採番済みの成果物を使い、ソース設定を持たない。
if [ "${CI_XCODEBUILD_ACTION:-}" = "test-without-building" ]; then
  exit 0
fi

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repository_root=$(CDPATH= cd -- "${script_directory}/.." && pwd)
build_number=${CI_BUILD_NUMBER:-}

case "$build_number" in
  ''|*[!0-9]*|0[0-9]*)
    echo "error: CI_BUILD_NUMBER must be a non-negative integer without leading zeros." >&2
    exit 1
    ;;
esac

# Export時の採番より前に、アプリと内蔵frameworkのパッチ番号を揃える。
/usr/bin/sed -i '' \
  "s/^CURRENT_PROJECT_VERSION = [0-9][0-9]*$/CURRENT_PROJECT_VERSION = ${build_number}/" \
  "${repository_root}/Config/Version.xcconfig"

# The PR workflow has a Simulator Build action; other actions keep their usual behavior.
if [ "${CI_XCODE_CLOUD:-}" = "TRUE" ] &&
   [ "${CI_PULL_REQUEST_TARGET_BRANCH:-}" = "main" ] &&
   { [ "${CI_START_CONDITION:-}" = "pr_open" ] ||
     [ "${CI_START_CONDITION:-}" = "pr_update" ]; } &&
   [ "${CI_PRODUCT_PLATFORM:-}" = "iOS" ] &&
   [ "${CI_XCODEBUILD_ACTION:-}" = "build" ]; then
  echo "Running Maestro E2E for PR #${CI_PULL_REQUEST_NUMBER:-unknown} targeting main."
  if (cd "${repository_root}" && bash ci_scripts/run_maestro_e2e.sh); then
    echo 'Maestro E2E passed.'
  else
    echo 'warning: Maestro E2E failed; inspect this build log for the failed flow and step.'
  fi
fi
