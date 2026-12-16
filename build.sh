#!/bin/bash
set -euo pipefail

source_dir=$(cd -- "$(dirname -- "$0")" && pwd)
output_dir=${1:-"$source_dir/build"}
mkdir -p "$output_dir"
output_dir=$(cd -- "$output_dir" && pwd)
work_dir=$(mktemp -d "$output_dir/.build.XXXXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT
app="$work_dir/Bulk PDF Printing App for Niimbot Thermal Printers.app"
mkdir -p "$app/Contents/MacOS"
cp "$source_dir/Info.plist" "$app/Contents/Info.plist"
sdk=$(xcrun --sdk macosx --show-sdk-path)
for arch in arm64 x86_64; do
    xcrun swiftc -swift-version 5 -O -target "$arch-apple-macos13.0" -sdk "$sdk" \
        "$source_dir/App.swift" "$source_dir/PrinterJob.swift" "$source_dir/Connections.swift" \
        -o "$work_dir/$arch"
done
xcrun lipo -create "$work_dir/arm64" "$work_dir/x86_64" -output "$app/Contents/MacOS/BulkPDFPrinter"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "$work_dir/Bulk PDF Printing App for Niimbot Thermal Printers.zip"
mv -f -- "$work_dir/Bulk PDF Printing App for Niimbot Thermal Printers.zip" "$output_dir/Bulk PDF Printing App for Niimbot Thermal Printers.zip"
printf '%s\n' "$output_dir/Bulk PDF Printing App for Niimbot Thermal Printers.zip"
