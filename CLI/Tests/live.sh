#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build
tmp=$(mktemp -d "$PWD/build/live.XXXXXXXX")
trap 'rm -rf -- "${tmp:?}"' EXIT
export TMPDIR="$tmp/" PYTHONDONTWRITEBYTECODE=1
common=(-D SESSION_SMOKE -module-cache-path build/SwiftCache
    Spectrum/ViewModels/LibraryViewModel.swift Spectrum/Models/{SpectrumSession,EditOp,CropRect,PhotoItem}.swift
    Spectrum/Services/{XMPSidecarService,CGImageRotation,SessionHost,SessionMedia,SessionRender,SessionControl,SessionVideo,GyroConfig,SessionLibrary,WindowSession,HLGExportService,EXIFService}.swift Spectrum/Extensions/URL+ImageTypes.swift)
coverage=0
for option in "$@"; do
    if [[ "$option" == --coverage ]]; then coverage=1; fi
done
if [[ "$coverage" == 1 ]]; then
    common+=(-profile-generate -profile-coverage-mapping)
    export LLVM_PROFILE_FILE="$tmp/%m-%p.profraw"
fi
swiftc -D SPECTRUM_CLI "${common[@]}" CLI/*.swift -o "$tmp/client"
swiftc "${common[@]}" CLI/Tests/Window.swift -o "$tmp/window"
python3 CLI/Tests/mcp_session.py "$tmp"
python3 CLI/Tests/live.py "$tmp" "$@"
if [[ "$coverage" == 1 ]]; then
    report=build/coverage/mcp
    mkdir -p "$report"
    xcrun llvm-profdata merge -sparse "$tmp"/*.profraw -o "$tmp/all.profdata"
    objects=("$tmp/client" -object "$tmp/window" -instr-profile="$tmp/all.profdata"
        -ignore-filename-regex='(Tests/|ViewModels/|Extensions/|HLGExportService|PhotoItem|EXIFService|GyroConfig|CGImageRotation|EditOp|CropRect|XMPSidecarService)')
    xcrun llvm-cov report "${objects[@]}" | tee "$report/report.txt"
    xcrun llvm-cov export "${objects[@]}" -summary-only > "$report/summary.json"
    xcrun llvm-cov show "${objects[@]}" -format=html -output-dir="$report/html"
    echo "MCP coverage report at $report/html/index.html"
fi
