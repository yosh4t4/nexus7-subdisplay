#!/bin/bash
# Usage: subdisplay.sh start [options] | stop | status | build | install
# A copy of this script and the APK are inside the Mac app, so the installed app works without this folder.
set -uo pipefail; cd "$(dirname "$0")"
ADB="${ADB:-$HOME/Library/Android/sdk/platform-tools/adb}"; SERIAL="${SERIAL:-$("$ADB" devices -l 2>/dev/null | awk '/ device:flo /{print $1; exit}')}"  # flo = Nexus 7 2013 Wi-Fi
INSTALLED="/Applications/SubDisplay for Nexus 7.app"; BUILT="$PWD/mac/build/SubDisplay for Nexus 7.app"; APK="$PWD/android/build/subdisplay.apk"; BUNDLED=
case "$PWD" in *.app/Contents/Resources) BUNDLED=1; BUILT="${PWD%/Contents/Resources}"; APP="$BUILT"; APK="$PWD/subdisplay.apk" ;;
  *) APP="$BUILT"; [ -d "$INSTALLED" ] && APP="$INSTALLED" ;; esac
BIN="$APP/Contents/MacOS/SubDisplay"; SOCK="localabstract:local.nexus.subdisplay"
DATA="$HOME/Library/Application Support/SubDisplay"; LOG="$DATA/subdisplay.log"; LAST="$DATA/last-top"; mkdir -p "$DATA"
pid() { pgrep -f "^($INSTALLED|$BUILT)/Contents/MacOS/SubDisplay --adb" | head -1; }  # not the menu bar icon, which runs without arguments
drop_forwards() { "$ADB" forward --list 2>/dev/null | awk -v k="$SOCK" '$3==k {print $1, $2}' | while read -r s p; do "$ADB" -s "$s" forward --remove "$p" </dev/null; done; }
case "${1:-}" in build|install) [ -z "$BUNDLED" ] || { echo "$1 はリポジトリのフォルダで実行してください"; exit 1; } ;; esac
case "${1:-}" in
  build) ./android/build.sh && ./mac/build.sh && echo "アプリフォルダに入れるには ./subdisplay.sh install" ;;
  install)
    [ -d "$BUILT" ] || { ./android/build.sh && ./mac/build.sh; } || exit 1
    pgrep -f "^($INSTALLED|$BUILT)/Contents/MacOS/SubDisplay" >/dev/null && { echo "SubDisplay for Nexus 7 が動いています。メニューバーのアイコンから「アプリを終了」を選んでから実行してください"; exit 1; }
    codesign --verify --strict "$BUILT" 2>/dev/null || { echo "ビルドが完了していません。./subdisplay.sh build をやり直してください"; exit 1; }
    if [ -e "$INSTALLED" ]; then
      [ "$(defaults read "$INSTALLED/Contents/Info" CFBundleIdentifier 2>/dev/null)" = local.nexus.subdisplay ] || { echo "$INSTALLED は別のアプリのため、置き換えません"; exit 1; }
      rm -rf "$INSTALLED"
    fi
    mv "$BUILT" "$INSTALLED" && echo "$INSTALLED に入れました" ;;  # moved, so that only one copy exists
  start) shift
    # --top says where the tablet's top edge (camera side) points. Without it, use the way the tablet is held right now.
    TOP=detect; ARGS=()
    while [ $# -gt 0 ]; do case "$1" in
      --top) TOP="${2:-}"; shift; case "$TOP" in up|down) ARGS+=(--portrait) ;; left|right) ;; *) echo "--top は up / down / left / right のいずれかです"; exit 1 ;; esac ;;
      --portrait) TOP=auto; ARGS+=("$1") ;;  # portrait, the sensor picks the side
      *) ARGS+=("$1") ;; esac; shift; done
    [ -n "$(pid)" ] && { echo "すでに起動しています。向きを変えるときは、先に終了してください"; exit 3; }
    [ -x "$BIN" ] || ./mac/build.sh || exit 1
    [ -x "$ADB" ] || { echo "adbが見つかりません($ADB)。Android SDKのplatform-toolsを入れてください"; exit 1; }
    [ -n "$SERIAL" ] && [ "$("$ADB" -s "$SERIAL" get-state 2>/dev/null)" = device ] || { echo "Nexus 7が見つかりません。USB接続を確認してください"; exit 1; }
    "$ADB" -s "$SERIAL" shell pm path local.nexus.subdisplay >/dev/null 2>&1 || { [ -f "$APK" ] || ./android/build.sh; "$ADB" -s "$SERIAL" install --no-incremental -r "$APK"; } || exit 1
    drop_forwards; : > "$LOG"
    M="am start -W -n local.nexus.subdisplay/.MainActivity"
    if [ "$TOP" = detect ]; then
      TOP=$("$ADB" -s "$SERIAL" shell "$M >/dev/null 2>&1; am broadcast -n local.nexus.subdisplay/.TopReceiver" 2>/dev/null | sed -n 's/.*data="\([a-z]*\)".*/\1/p')
      case "$TOP" in
        up|down|left|right) echo "タブレットの向き: 上端が $TOP" ;;
        *) TOP=$(cat "$LAST" 2>/dev/null || echo left); echo "タブレットが平らに置かれているため、前回の向き(上端が $TOP)で起動します" ;;
      esac
      case "$TOP" in up|down) ARGS+=(--portrait) ;; esac
    fi
    case "$TOP" in up|down|left|right) echo "$TOP" > "$LAST" ;; esac
    "$ADB" -s "$SERIAL" shell "$M --es top $TOP" >/dev/null 2>&1
    open -n --stdout "$LOG" --stderr "$LOG" "$APP" --args --adb "$ADB" --serial "$SERIAL" ${ARGS[@]+"${ARGS[@]}"}
    for _ in $(seq 60); do
      grep -q PERMISSION "$LOG" && { echo "「画面収録」の許可が必要です。システム設定 > プライバシーとセキュリティ > 画面収録とシステムオーディオ録音 で「SubDisplay for Nexus 7」をオンにして、もう一度 start してください"; echo "オンなのに表示される場合(再ビルド後など)は tccutil reset ScreenCapture local.nexus.subdisplay を実行してから、もう一度 start してオンにしてください"; exit 2; }
      grep -q "tablet connected" "$LOG" && { echo "接続しました。終了: ./subdisplay.sh stop"; exit 0; }
      grep -q "stopping:" "$LOG" && break; sleep 0.25
    done; echo "起動できませんでした:"; cat "$LOG"; exit 1 ;;
  stop) for _ in 1 2 3; do  # repeat in case macOS relaunches it
      p=$(pid); [ -n "$p" ] || break; kill -TERM "$p"; for _ in $(seq 40); do kill -0 "$p" 2>/dev/null || break; sleep 0.2; done; sleep 0.5
    done
    drop_forwards; [ -n "$SERIAL" ] && "$ADB" -s "$SERIAL" shell am force-stop local.nexus.subdisplay 2>/dev/null; bash "$PWD/subdisplay.sh" status; [ -z "$(pid)" ] ;;
  status) p=$(pid); echo "Mac側: ${p:+起動中 (pid $p)}${p:-停止}" | sed -E 's/(起動中 \(pid [0-9]+\))[0-9]+/\1/'
    f=$("$ADB" forward --list 2>/dev/null | grep "$SOCK"); echo "adb転送: ${f:-なし}"; tail -1 "$LOG" 2>/dev/null ;;
  *) sed -n 2p subdisplay.sh; exit 1 ;;
esac
