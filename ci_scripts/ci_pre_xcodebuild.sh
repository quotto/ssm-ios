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
