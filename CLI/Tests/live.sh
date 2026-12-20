#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build
tmp=$(mktemp -d "$PWD/build/live.XXXXXXXX")
trap 'rm -f "$tmp/client" "$tmp/window"; rmdir "$tmp"' EXIT
common=(-D SESSION_SMOKE -module-cache-path build/SwiftCache
    Spectrum/ViewModels/LibraryViewModel.swift Spectrum/Models/{SpectrumSession,EditOp,CropRect,PhotoItem}.swift
    Spectrum/Services/{XMPSidecarService,CGImageRotation,SessionHost,SessionMedia,SessionRender,SessionControl,SessionVideo,GyroConfig,SessionLibrary,WindowSession,HLGExportService,EXIFService}.swift Spectrum/Extensions/URL+ImageTypes.swift)
swiftc -D SPECTRUM_CLI "${common[@]}" CLI/*.swift -o "$tmp/client"
swiftc "${common[@]}" CLI/Tests/Window.swift -o "$tmp/window"
python3 CLI/Tests/live.py "$tmp"
