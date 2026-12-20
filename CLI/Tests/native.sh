#!/bin/bash
# Run XCTest directly so the test runner never launches the SwiftUI app.
set -euo pipefail
cd "$(dirname "$0")/../.."
mode=${1:---headless}
filter=${2:-}
derived="$PWD/build/SessionVerification"
conditions='$(inherited)'
case "$mode" in
    --headless) conditions+=' SPECTRUM_HEADLESS_TESTS' ;;
    --gui)
        derived="$PWD/build/GUIVerification"
        filter="ViewRenderTests,PhotoInfoPanelRenderTests,TextInputFocusMonitorTests,SessionPlayerViewTests"
        ;;
    *) echo "Unknown native test mode: $mode" >&2; exit 2 ;;
esac

fixture=$(mktemp -d "$PWD/build/native.XXXXXXXX")
trap 'rm -rf -- "${fixture:?}"' EXIT
if [[ -z "$filter" || "$mode" == --gui ]]; then
    export SPECTRUM_SMOKE_CLIENT="$fixture/client"
    if [[ "$mode" == --gui ]]; then
        # The later XCUITest process locates this build product by its fixed path.
        export SPECTRUM_SMOKE_CLIENT="$PWD/build/gui-client"
    fi
    ./build-cli.sh --smoke-client "$SPECTRUM_SMOKE_CLIENT"
fi
xcodebuild build-for-testing -quiet -project Spectrum.xcodeproj -scheme Spectrum \
    -destination 'platform=macOS' -only-testing:SpectrumTests -derivedDataPath "$derived" \
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$conditions" \
    'PRODUCT_BUNDLE_IDENTIFIER=com.spectrum.Verification.$(PRODUCT_NAME:rfc1034identifier)' \
    CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual
app="$derived/Build/Products/Debug/Spectrum.app/Contents"
if [[ -z "$filter" ]]; then
    python3 -B CLI/Tests/launch_mcp.py "$app/MacOS/Spectrum" "$SPECTRUM_SMOKE_CLIENT"
fi
if [[ "$mode" == --headless && -z ${SPECTRUM_GYRO_VIDEO:-} ]]; then
    export SPECTRUM_GYRO_VIDEO="$fixture/motion.mp4"
    python3 CLI/Tests/gyro_fixture.py "$SPECTRUM_GYRO_VIDEO"
fi
developer="$(xcode-select -p)/Platforms/MacOSX.platform/Developer"
export DYLD_FRAMEWORK_PATH="$developer/Library/Frameworks"
export DYLD_LIBRARY_PATH="$app/MacOS:$developer/usr/lib"
args=()
if [[ -n "$filter" ]]; then
    args=(-XCTest "SpectrumTests.${filter//,/,SpectrumTests.}")
fi
"$(xcrun --find xctest)" ${args[@]+"${args[@]}"} "$app/PlugIns/SpectrumTests.xctest"
