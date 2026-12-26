#!/bin/zsh
# Builds Level Rider and runs its tests. Takes about 20 seconds.
set -e
cd "${0:A:h}"
./build.sh
clang++ -std=c++20 -fobjc-arc -O1 -Wall tests/test.mm -o build/test -framework AudioToolbox -framework Cocoa -framework CoreMIDI -framework UniformTypeIdentifiers
build/test "build/Level Rider.component"
