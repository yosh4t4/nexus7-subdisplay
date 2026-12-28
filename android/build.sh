#!/bin/bash
# Builds build/subdisplay.apk using only the installed Android SDK and a Kotlin compiler (no Gradle).
set -euo pipefail; cd "$(dirname "$0")"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"; BT="$SDK/build-tools/36.0.0"; JAR="$SDK/platforms/android-33/android.jar"
export JAVA_HOME="${JAVA_HOME:-$(/usr/libexec/java_home -v 17)}"; export PATH="$JAVA_HOME/bin:$PATH"
# KOTLINC, a kotlinc on the PATH, or the one inside Android Studio
KOTLINC="${KOTLINC:-$(command -v kotlinc || echo "/Applications/Android Studio.app/Contents/plugins/Kotlin/kotlinc/bin/kotlinc")}"
[ -f "$KOTLINC" ] || { echo "kotlinc not found: install Android Studio or set KOTLINC" >&2; exit 1; }
STDLIB="$(dirname "$(readlink -f "$KOTLINC")")/../lib/kotlin-stdlib.jar"; [ -f "$STDLIB" ] || STDLIB="$(dirname "$(readlink -f "$KOTLINC")")/../libexec/lib/kotlin-stdlib.jar"
rm -rf build; mkdir -p build
"$BT/aapt2" link -I "$JAR" --manifest AndroidManifest.xml --proguard build/keep.txt -o build/raw.apk
bash "$KOTLINC" -no-jdk -no-reflect -jvm-target 11 -cp "$JAR" -d build/classes.jar kotlin/local/nexus/subdisplay/*.kt
# R8 (shipped inside d8.jar) keeps only the parts of the Kotlin library that are used
printf '%s\n' "-dontobfuscate" "-dontwarn org.jetbrains.annotations.**" >> build/keep.txt
java -cp "$BT/lib/d8.jar" com.android.tools.r8.R8 --release --min-api 26 --lib "$JAR" --pg-conf build/keep.txt --output build build/classes.jar "$STDLIB"
(cd build && zip -q raw.apk classes.dex)
"$BT/zipalign" -f 4 build/raw.apk build/aligned.apk
"$BT/apksigner" sign --ks "$HOME/.android/debug.keystore" --ks-pass pass:android --out build/subdisplay.apk build/aligned.apk
echo "built android/build/subdisplay.apk"
