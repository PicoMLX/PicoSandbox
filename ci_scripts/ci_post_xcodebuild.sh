#!/bin/sh
set -eu

# Xcode can successfully build the app for testing with no tests in the scheme.
# Catch that here, before Cloud sends empty products to the test runner.
[ "${CI_XCODEBUILD_ACTION:-}" = "build-for-testing" ] || exit 0
[ "${CI_XCODE_SCHEME:-}" = "Pico Sandbox" ] || exit 0
[ "${CI_XCODEBUILD_EXIT_CODE:-}" = "0" ] || exit 0

bundle=$(find "$CI_TEST_PRODUCTS_PATH" -name SandboxCoreTests.xctest -prune -print)
if [ -z "$bundle" ]; then
    echo "error: Pico Sandbox built without SandboxCoreTests.xctest. Check the shared scheme's Test action." >&2
    exit 1
fi
