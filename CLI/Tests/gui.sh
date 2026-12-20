#!/bin/bash
# Run the SwiftUI and native media integration tests without XCUI automation.
set -eu
cd "$(dirname "$0")/../.."
./build-cli.sh --smoke-client
export SPECTRUM_SMOKE_CLIENT="$PWD/build/gui-client"
derived="$PWD/build/SessionVerification"
xcodebuild build-for-testing -quiet -project Spectrum.xcodeproj -scheme Spectrum \
    -destination 'platform=macOS' -only-testing:SpectrumTests -derivedDataPath "$derived" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual
app="$derived/Build/Products/Debug/Spectrum.app/Contents"
test -s "$app/Resources/lib/libgyrocore_c.dylib" || { echo "Build gyro-wrapper first" >&2; exit 1; }
if [[ -z ${SPECTRUM_GYRO_VIDEO:-} ]]; then
    export SPECTRUM_GYRO_VIDEO="$derived/motion.mp4"
    python3 CLI/Tests/gyro_fixture.py "$SPECTRUM_GYRO_VIDEO"
fi
developer="$(xcode-select -p)/Platforms/MacOSX.platform/Developer"
export DYLD_FRAMEWORK_PATH="$developer/Library/Frameworks"
export DYLD_LIBRARY_PATH="$app/MacOS:$developer/usr/lib"
"$(xcrun --find xctest)" "$app/PlugIns/SpectrumTests.xctest"
