#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

app="../Ext4 读写台.app"
driver="../Driver"
cache="${CACHE_DIR:-$TMPDIR/Ext4Console-cache}"

rm -rf "$app/Contents/Helpers"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers" "$cache"

cp Info.plist "$app/Contents/Info.plist"

art="$cache/Ext4-art"
mkdir -p "$art"
if [[ ! -f "$art/Ext4.icns" || Artwork.swift -nt "$art/Ext4.icns" ]]; then
  swiftc -module-cache-path "$cache" Artwork.swift -o "$art/render"
  "$art/render" "$art"
  /usr/bin/iconutil -c icns -o "$art/Ext4.icns" "$art/Ext4.iconset"
fi
cp "$art/Drive.png" "$art/Ext4.icns" "$app/Contents/Resources/"

# Bundle signed mac-ext4 driver, CLI, test volume, license, and docs
cp -R "$driver/Ext4.app" "$app/Contents/Helpers/Ext4.app"
cp "$driver/ext4" "$app/Contents/Helpers/ext4"
cp "$driver/TestVolume.img.gz" "$app/Contents/Resources/TestVolume.img.gz"
cp "$driver/LICENSE-mac-ext4.txt" "$app/Contents/Resources/LICENSE-mac-ext4.txt"
# The LVM mount path needs macFUSE 5.5.0. Keep its verified installer inside the
# app bundle so it still works after the app is dragged into /Applications.
if [[ -f "$driver/macfuse-5.5.0.dmg" ]]; then
  cp "$driver/macfuse-5.5.0.dmg" "$app/Contents/Resources/macfuse-5.5.0.dmg"
  cp "$driver/macfuse-5.5.0.sha256" "$app/Contents/Resources/macfuse-5.5.0.sha256"
fi
if [[ -f "../使用说明.md" ]]; then
  cp "../使用说明.md" "$app/Contents/Resources/使用说明.md"
fi

clang -O2 -target x86_64-apple-macosx15.6 -c SCMHelper.c -o "$cache/SCMHelper.o"

# Build native ext4-lvm-fuse helper (macFUSE 5 FSKit backend + libext4fs.a, zero 127.0.0.1)
clang -O2 -target x86_64-apple-macosx15.6 -D_FILE_OFFSET_BITS=64 \
  -I. -Ifuse_headers \
  lvm_fuse.c "$cache/SCMHelper.o" "$driver/libext4fs.a" \
  -lpthread -liconv -framework CoreFoundation -framework Security \
  -o "$app/Contents/Helpers/ext4-lvm-fuse"

swiftc -O -swift-version 5 -target x86_64-apple-macosx15.6 \
  -module-cache-path "$cache" \
  -import-objc-header SCMHelper.h \
  Engine.swift LVM.swift Panel.swift Interface.swift main.swift \
  "$cache/SCMHelper.o" \
  -o "$app/Contents/MacOS/Ext4Console"

# Ad-hoc sign only the outer bundle (never --deep, preserving Ext4.app Developer ID signature)
codesign --force -s - "$app/Contents/Helpers/ext4-lvm-fuse"
codesign --force -s - "$app"
codesign --verify --strict --deep "$app"
codesign --verify --strict --deep -R='anchor apple generic and certificate leaf[subject.OU] = "MB5789APU7"' "$app/Contents/Helpers/Ext4.app"
echo "Build succeeded: $app"
