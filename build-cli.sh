#!/bin/bash
set -eu
cd "$(dirname "$0")"
mkdir -p build
flags=(-D SPECTRUM_CLI)
output=build/spectrum-cli
if [[ ${1:-} == --smoke-client ]]; then
    flags+=(-D SESSION_SMOKE)
    output=${2:-build/gui-client}
fi
swiftc "${flags[@]}" -module-cache-path build/SwiftCache Spectrum/ViewModels/LibraryViewModel.swift Spectrum/Models/{SpectrumSession,EditOp,CropRect,PhotoItem}.swift \
    Spectrum/Services/{XMPSidecarService,CGImageRotation,SessionHost,SessionMedia,SessionRender,SessionControl,SessionVideo,GyroConfig,SessionLibrary,WindowSession,HLGExportService,EXIFService}.swift Spectrum/Extensions/URL+ImageTypes.swift CLI/*.swift -o "$output"
