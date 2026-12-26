#!/bin/zsh
# Builds Level Rider. "./build.sh install" also installs it for this user.
set -e
cd "${0:A:h}"
out="build/Level Rider.component"
rm -rf "$out"; mkdir -p "$out/Contents/MacOS"
cp src/Info.plist "$out/Contents/Info.plist"
clang++ -std=c++20 -fobjc-arc -O2 -Wall -bundle -fvisibility=hidden \
  -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 \
  -DBUNDLE_ID='"com.jonathansieswerda.LevelRider"' \
  src/LevelRider.mm src/View.mm -o "$out/Contents/MacOS/LevelRider" \
  -framework AudioToolbox -framework Cocoa -framework CoreMIDI -framework UniformTypeIdentifiers
codesign --force --sign - "$out"
echo "Built $out"
if [[ "$1" == install ]]; then
  dest="$HOME/Library/Audio/Plug-Ins/Components"
  mkdir -p "$dest"
  rm -rf "$dest/Level Rider.component"
  cp -R "$out" "$dest/"
  touch "$dest/Level Rider.component" "$dest"   # so macOS notices the new version
  echo "Installed. Restart Logic Pro if it is open."
fi
