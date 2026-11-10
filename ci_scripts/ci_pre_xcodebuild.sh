#!/bin/bash
# Xcode Cloud: run Maestro for pull requests targeting main only.
set -u

case "${CI_START_CONDITION:-}" in
  pr_open|pr_update) ;;
  *) exit 0 ;;
esac
[[ "${CI_PULL_REQUEST_TARGET_BRANCH:-}" == "main" ]] || exit 0
[[ "${CI_XCODEBUILD_ACTION:-}" == "build" ]] || exit 0

# The test-without-building environment is separate from this source checkout.
if bash "$(dirname "$0")/run_maestro_e2e.sh"; then
  echo 'Maestro E2E passed.'
else
  echo 'warning: Maestro E2E failed. Inspect the Xcode Cloud build log and Maestro report.'
fi
