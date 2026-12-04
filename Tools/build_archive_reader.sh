#!/bin/sh
# Rebuild the streaming encrypted archive reader for both arm64 targets with Go 1.27 and Xcode.
set -eu
cd "$(dirname "$0")/archive-reader"
out=$(cd ../.. && pwd)/Cores/TexelArchive.xcframework
work=$(mktemp -d)
trap 'rm -rf "$work" 2>/dev/null' EXIT
for sdk in iphoneos iphonesimulator; do
    triple=arm64-apple-ios18.0
    if [ "$sdk" = iphonesimulator ]; then triple="$triple-simulator"; fi
    mkdir -p "$work/$sdk"
    cc="$(xcrun --sdk "$sdk" --find clang) -target $triple -isysroot $(xcrun --sdk "$sdk" --show-sdk-path)"
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$cc" go build -trimpath -mod=readonly -buildmode=c-archive \
        -ldflags='-s -w' -o "$work/$sdk/libTexelArchive.a" .
done
xcodebuild -create-xcframework -library "$work/iphoneos/libTexelArchive.a" \
    -library "$work/iphonesimulator/libTexelArchive.a" -output "$work/TexelArchive.xcframework"
# Include notices from each dependency in the linked reader.
mkdir -p "$work/TexelArchive.xcframework/Licenses"
go list -m -f '{{if .Dir}}{{.Path}} {{.Dir}}{{end}}' all | while read -r name dir; do
    [ -n "$dir" ] || continue
    for license in "$dir"/LICENSE* "$dir"/COPYING* "$dir"/NOTICE*; do
        [ -f "$license" ] || continue
        target=$(echo "$name" | tr '/' '-')
        cp "$license" "$work/TexelArchive.xcframework/Licenses/$target-$(basename "$license")"
    done
done
cp "$(go env GOROOT)/LICENSE" "$work/TexelArchive.xcframework/Licenses/Go-LICENSE"
mkdir -p "$out"
rsync -a --delete "$work/TexelArchive.xcframework/" "$out/"
