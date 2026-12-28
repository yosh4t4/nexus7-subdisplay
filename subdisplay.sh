#!/bin/bash
# Usage: subdisplay.sh start [options] | stop | status | devices | use SERIAL | build | install
# A copy of this script and the APK are inside the Mac app, so the installed app works without this folder.
set -uo pipefail; cd "$(dirname "$0")"
ADB="${ADB:-$HOME/Library/Android/sdk/platform-tools/adb}"
APK_VERSION=2  # the versionCode in android/AndroidManifest.xml; a tablet with another version gets the app installed again
INSTALLED="/Applications/SubDisplay for Android.app"; BUILT="$PWD/mac/build/SubDisplay for Android.app"; APK="$PWD/android/build/subdisplay.apk"; BUNDLED=
case "$PWD" in *.app/Contents/Resources) BUNDLED=1; BUILT="${PWD%/Contents/Resources}"; APP="$BUILT"; APK="$PWD/subdisplay.apk" ;;
  *) APP="$BUILT"; [ -d "$INSTALLED" ] && APP="$INSTALLED" ;; esac
BIN="$APP/Contents/MacOS/SubDisplay"; SOCK="localabstract:local.subdisplay"
DATA="$HOME/Library/Application Support/SubDisplay for Android"; LOG="$DATA/subdisplay.log"; CHOICE="$DATA/device"; mkdir -p "$DATA"
attached() { "$ADB" devices -l 2>/dev/null | awk '$2 == "device" {m = $1; for (i = 3; i <= NF; i++) if ($i ~ /^model:/) {m = substr($i, 7); gsub(/_/, " ", m)}; print $1 "\t" m}'; }
# The device to use: $SERIAL, or the one chosen before, or the only one attached.
choose() { local all want; all=$(attached); want="${SERIAL:-$(cat "$CHOICE" 2>/dev/null)}"
  if [ -n "$want" ] && cut -f1 <<<"$all" | grep -qxF -- "$want"; then echo "$want"; elif [ -z "${SERIAL:-}" ] && [ "$(grep -c . <<<"$all")" = 1 ]; then cut -f1 <<<"$all"; fi; }
pid() { pgrep -f "^($INSTALLED|$BUILT)/Contents/MacOS/SubDisplay --adb" | head -1; }  # not the menu bar icon, which runs without arguments
drop_forwards() { "$ADB" forward --list 2>/dev/null | awk -v k="$SOCK" '$3==k {print $1, $2}' | while read -r s p; do "$ADB" -s "$s" forward --remove "$p" </dev/null; done; }
case "${1:-}" in build|install) [ -z "$BUNDLED" ] || { echo "$1 はリポジトリのフォルダで実行してください"; exit 1; } ;; esac
case "${1:-}" in
  build) ./android/build.sh && ./mac/build.sh && echo "アプリフォルダに入れるには ./subdisplay.sh install" ;;
  install)
    [ -d "$BUILT" ] || { ./android/build.sh && ./mac/build.sh; } || exit 1
    pgrep -f "^($INSTALLED|$BUILT)/Contents/MacOS/SubDisplay" >/dev/null && { echo "SubDisplay for Android が動いています。メニューバーのアイコンから「アプリを終了」を選んでから実行してください"; exit 1; }
    codesign --verify --strict "$BUILT" 2>/dev/null || { echo "ビルドが完了していません。./subdisplay.sh build をやり直してください"; exit 1; }
    if [ -e "$INSTALLED" ]; then
      [ "$(defaults read "$INSTALLED/Contents/Info" CFBundleIdentifier 2>/dev/null)" = local.subdisplay ] || { echo "$INSTALLED は別のアプリのため、置き換えません"; exit 1; }
      rm -rf "$INSTALLED"
    fi
    mv "$BUILT" "$INSTALLED" && echo "$INSTALLED に入れました" ;;  # moved, so that only one copy exists
  devices) s=$(choose); attached | while IFS=$'\t' read -r a m; do printf '%s\t%s\t%s\n' "$a" "$m" "$([ "$a" = "$s" ] && echo '*')"; done ;;
  use) [ -n "${2:-}" ] && printf '%s\n' "$2" > "$CHOICE" ;;
  start) shift
    # --top says where the tablet's top edge (camera side) points. Without it, use the way the tablet is held right now.
    TOP=detect; ARGS=()
    while [ $# -gt 0 ]; do case "$1" in
      --top) TOP="${2:-}"; shift; case "$TOP" in up|down|left|right) ;; *) echo "--top は up / down / left / right のいずれかです"; exit 1 ;; esac ;;
      --portrait) TOP=portrait ;;  # the sensor picks the side
      --device) SERIAL="${2:-}"; shift ;;
      *) ARGS+=("$1") ;; esac; shift; done
    [ -n "$(pid)" ] && { echo "すでに起動しています。向きを変えるときは、先に終了してください"; exit 3; }
    [ -x "$BIN" ] || ./mac/build.sh || exit 1
    [ -x "$ADB" ] || { echo "adbが見つかりません($ADB)。Android SDKのplatform-toolsを入れてください"; exit 1; }
    WANT="${SERIAL:-}"; SERIAL=$(choose)
    if [ -z "$SERIAL" ]; then
      if [ -n "$WANT" ]; then echo "端末 $WANT が見つかりません。USB接続を確認してください"
      elif [ -z "$(attached)" ]; then echo "Android端末が見つかりません。USB接続と、端末のUSBデバッグの許可を確認してください"
      else echo "端末が複数つながっています。メニューで使う端末にチェックを付けるか、--device で指定してください:"; attached; fi; exit 1
    fi
    SDK=$("$ADB" -s "$SERIAL" shell getprop ro.build.version.sdk </dev/null | tr -d '\r'); [ "${SDK:-0}" -ge 30 ] || { echo "Android 11以降の端末が必要です"; exit 1; }
    "$ADB" -s "$SERIAL" shell dumpsys package local.subdisplay 2>/dev/null | grep -q "versionCode=$APK_VERSION " || { [ -f "$APK" ] || ./android/build.sh; "$ADB" -s "$SERIAL" install --no-incremental -r "$APK"; } || exit 1
    drop_forwards; : > "$LOG"; printf '%s\n' "$SERIAL" > "$DATA/running"
    M="am start -W -n local.subdisplay/.MainActivity"
    if [ "$TOP" = detect ]; then
      # Read before the app opens, because the app turns the screen itself.
      NOW=$("$ADB" -s "$SERIAL" shell dumpsys window displays </dev/null 2>/dev/null | sed -n 's/.*mCurrentRotation=\(ROTATION_[0-9]*\).*/\1/p' | head -1)
      TOP=$("$ADB" -s "$SERIAL" shell "$M >/dev/null 2>&1; am broadcast -n local.subdisplay/.TopReceiver" 2>/dev/null | sed -n 's/.*data="\([a-z]*\)".*/\1/p')
      case "$TOP" in
        up|down|left|right) echo "端末の向き: 上端が $TOP" ;;
        *) case "$NOW" in ROTATION_0) TOP=up ;; ROTATION_90) TOP=left ;; ROTATION_180) TOP=down ;; ROTATION_270) TOP=right ;; *) TOP=auto ;; esac
           echo "端末が平らに置かれているため、今の画面の向き($TOP)で起動します" ;;
      esac
    fi
    "$ADB" -s "$SERIAL" shell "$M --es top $TOP" >/dev/null 2>&1
    open -n --stdout "$LOG" --stderr "$LOG" "$APP" --args --adb "$ADB" --serial "$SERIAL" ${ARGS[@]+"${ARGS[@]}"}
    for _ in $(seq 60); do
      grep -q PERMISSION "$LOG" && { echo "「画面収録」の許可が必要です。システム設定 > プライバシーとセキュリティ > 画面収録とシステムオーディオ録音 で「SubDisplay for Android」をオンにして、もう一度 start してください"; echo "オンなのに表示される場合(再ビルド後など)は tccutil reset ScreenCapture local.subdisplay を実行してから、もう一度 start してオンにしてください"; exit 2; }
      grep -q "tablet connected" "$LOG" && { echo "接続しました。終了: ./subdisplay.sh stop"; exit 0; }
      grep -q "stopping:" "$LOG" && break; sleep 0.25
    done; echo "起動できませんでした:"; cat "$LOG"; exit 1 ;;
  stop) for _ in 1 2 3; do  # repeat in case macOS relaunches it
      p=$(pid); [ -n "$p" ] || break; kill -TERM "$p"; for _ in $(seq 40); do kill -0 "$p" 2>/dev/null || break; sleep 0.2; done; sleep 0.5
    done
    ON=$("$ADB" forward --list 2>/dev/null | awk -v k="$SOCK" '$3==k {print $1}'); drop_forwards
    for s in $ON $(cat "$DATA/running" 2>/dev/null); do "$ADB" -s "$s" shell am force-stop local.subdisplay </dev/null 2>/dev/null; done; rm -f "$DATA/running"; bash "$PWD/subdisplay.sh" status; [ -z "$(pid)" ] ;;
  status) p=$(pid); echo "Mac側: ${p:+起動中 (pid $p)}${p:-停止}" | sed -E 's/(起動中 \(pid [0-9]+\))[0-9]+/\1/'
    f=$("$ADB" forward --list 2>/dev/null | grep "$SOCK"); echo "adb転送: ${f:-なし}"; tail -1 "$LOG" 2>/dev/null ;;
  *) sed -n 2p subdisplay.sh; exit 1 ;;
esac
