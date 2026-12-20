#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
LOG="$PWD/build/test.log"
gui=0
mcp=0
coverage=0
clean=0
verbose=0
filter=""

usage() {
    cat <<'HELP'
Usage: ./test.sh [options]

  ./test.sh                   Background MCP and non-GUI native tests
  ./test.sh --coverage        Default suite with MCP-only LLVM report (also accepts --mcp)
  ./test.sh --mcp             MCP scenarios only, without launching the app
  ./test.sh --gui             Hosted views and SpectrumUITests (uses the desktop)
  ./test.sh --mcp --gui       MCP scenarios plus an isolated Live window
  ./test.sh -t GyroConfigTests
  ./test.sh --gui -t AppLaunchTests

  -t, --test Class[/method]   Filter native tests or, with --gui, XCUITest
  -c, --clean                 Clean the selected build before testing
  -v, --verbose               Print the full test log
  -h, --help                  Show this help
HELP
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --coverage) coverage=1 ;;
        --gui) gui=1 ;;
        --mcp) mcp=1 ;;
        -t|--test) filter=${2:?Expected Class or Class/method}; shift ;;
        -c|--clean) clean=1 ;;
        -v|--verbose) verbose=1 ;;
        --adhoc) ;; # Local signing is already the default for --gui.
        -u|--ui) echo "Use --gui to opt in to GUI tests." >&2; exit 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
if [[ "$mcp" == 1 && ( -n "$filter" || "$clean" == 1 ) ]]; then
    echo "XCTest filters and clean builds do not apply to --mcp" >&2
    exit 2
fi

if [[ $coverage == 1 && ( "$gui" == 1 || -n "$filter" ) ]]; then
    echo "--coverage requires the background MCP suite without XCTest filters" >&2
    exit 2
fi

run_tests() {
    local mcp_args=(--mcp)
    if [[ "$coverage" == 1 ]]; then mcp_args+=(--coverage); fi
    if [[ "$mcp" == 1 ]]; then
        ./CLI/Tests/live.sh "${mcp_args[@]}"
        if [[ "$gui" == 1 ]]; then ./CLI/Tests/window.sh; fi
        return
    fi

    local project=(-project Spectrum.xcodeproj -scheme Spectrum -destination 'platform=macOS')
    if [[ "$clean" == 1 ]]; then
        local dirs=(SessionVerification)
        if [[ "$gui" == 1 ]]; then dirs=(GUIVerification DerivedData); fi
        for dir in "${dirs[@]}"; do
            xcodebuild clean -quiet "${project[@]}" -derivedDataPath "$PWD/build/$dir"
        done
    fi
    if [[ "$gui" == 0 ]]; then
        if [[ -z "$filter" ]]; then ./CLI/Tests/live.sh "${mcp_args[@]}"; fi
        ./CLI/Tests/native.sh --headless "$filter"
        return
    fi

    if [[ -z "$filter" ]]; then ./CLI/Tests/gui.sh; fi
    echo "If prompted, approve Enable UI Automation on this Mac within 60 seconds."
    xcodebuild test "${project[@]}" "-only-testing:SpectrumUITests${filter:+/$filter}" \
        -derivedDataPath "$PWD/build/DerivedData" -parallel-testing-enabled NO \
        CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual
}

# Keep failures from any pipeline stage, including the background MCP probe.
if [[ "$verbose" == 1 ]]; then
    run_tests 2>&1 | tee "$LOG"
else
    run_tests 2>&1 | tee "$LOG" | awk '
        /^Test Case / && !/failed|skipped/ { next }
        /^Test Suite / && !/All tests|Selected tests|failed/ { next }
        /^    t = |^    (cd |export |\/)/ { next }
        { print; fflush() }
    '
fi
if [[ -n "$filter" ]] && ! grep -q '^Test Case .* started' "$LOG"; then
    echo "No matching tests. GUI tests require --gui." >&2
    exit 1
fi
