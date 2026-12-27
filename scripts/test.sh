#!/bin/bash
# Runs the unit tests (connection rules and history). They compile the
# logic directly, so the app is never launched.
#
# Usage: scripts/test.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
source _common.sh
ensure_project

xcodebuild \
  -project "$PROJECT_FILE" \
  -scheme IDOTaskMasterTests \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$DERIVED_DATA_DIR" \
  CODE_SIGN_IDENTITY=- \
  test
