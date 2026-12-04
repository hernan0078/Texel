# Texel™

Texel is an emulator for iPhone, iPad and Mac: a library and player for games you own, with built-in cores for
consoles from the NES to the Nintendo Switch. It's on the App Store at https://intrapixel.com/texel.

Copyright © 2026 IntraPixel.

## License, in short

| Part | License |
|---|---|
| Texel's source code | GNU GPL, version 3 (`LICENSE`) |
| Emulator cores and other third-party code | Each project's own license (`NOTICE`); Texel's changes to them are in `Tools/patches/` |
| The Texel™ name, logo and app icon | Trademarks of IntraPixel, US registration in progress (`TRADEMARKS.md`) |
| Texel's artwork | All rights reserved (`ASSETS-LICENSE.md`) |

You're free to study, build, change and share the code under the GPL. If you publish a modified version, give it its
own name and icon.

## Source releases

This repository holds the source of each released version of Texel, one tag per App Store release. Work in progress
isn't published until it ships.

## No games or system files

Texel contains no games, BIOS files, firmware or console keys, and this repository never will. Players import their
own, from consoles and games they own.

## Building

Texel needs a Mac with Xcode and XcodeGen. The cores are cloned at pinned commits and patched by the scripts in
`Tools/` (`Tools/build_core_*.sh`); `xcodegen generate` then creates `Texel.xcodeproj`. App Store builds need
IntraPixel's own signing, StoreKit products and service keys, which aren't part of the source.
