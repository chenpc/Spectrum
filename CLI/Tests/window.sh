#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
./build-cli.sh --smoke-client
xcodebuild "${1:-test}" -project Spectrum.xcodeproj -scheme Spectrum \
    -destination 'platform=macOS' -derivedDataPath build/LiveWindowUI \
    -parallel-testing-enabled NO CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual \
    'PRODUCT_BUNDLE_IDENTIFIER=com.spectrum.LiveVerification.$(PRODUCT_NAME:rfc1034identifier)' \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) SPECTRUM_UI_LIVE' \
    -only-testing:SpectrumUITests/LiveWindowUITests
