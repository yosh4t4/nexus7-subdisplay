#!/bin/bash
# Builds "build/SubDisplay for Android.app". The app also holds subdisplay.sh and the APK. A rebuild changes the ad-hoc signature, so macOS asks for its permissions again.
set -euo pipefail; cd "$(dirname "$0")"
[ -f ../android/build/subdisplay.apk ] || ../android/build.sh
APP="build/SubDisplay for Android.app"; rm -rf build; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"; cp Info.plist "$APP/Contents/"
cp ../subdisplay.sh ../android/build/subdisplay.apk "$APP/Contents/Resources/"  # lets the app work on its own
swift icon.swift build && iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns" && rm -r build/AppIcon.iconset
clang -O2 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wno-deprecated-declarations -I. main.m control.m resolution.m run.m touch.m -o "$APP/Contents/MacOS/SubDisplay" \
  -framework AppKit -framework CoreGraphics -framework CoreMedia -framework CoreVideo -framework ScreenCaptureKit -framework Security -framework VideoToolbox -Wl,-undefined,dynamic_lookup
codesign --force -s - "$APP"; echo "built mac/$APP"
