#!/bin/sh
# Cần macOS có Xcode
set -e
{ echo 'R"ENB('; cat ENB.metal; echo ')ENB"'; } > shader.inc
xcrun -sdk iphoneos clang++ -arch arm64 -miphoneos-version-min=14.0 -std=c++17 -fobjc-arc \
  -dynamiclib ENBMod.mm -o ENBMod.dylib \
  -framework UIKit -framework Metal -framework QuartzCore -framework CoreGraphics -framework Foundation \
  -install_name @executable_path/ENBMod.dylib
