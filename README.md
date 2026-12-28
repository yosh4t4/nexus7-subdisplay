# SubDisplay for Android

**[日本語](#日本語)** — Androidのタブレットやフォルダブルを、USBでつないでMacの拡張ディスプレイ(ミラーではない2枚目の画面)にします。

An Android tablet or foldable connected by USB becomes a second macOS display, much like Sidecar does with an iPad. The display takes the size of the device's screen, in any of four directions, and follows a foldable when it is opened or closed. Both the Mac host and the Android receiver are written from scratch; no third-party apps are needed.

> [!NOTE]
> This is an **unofficial** personal project. It is not affiliated with or endorsed by Google or Apple. It comes with no warranty and no support; use it at your own risk.
>
> - It relies on private macOS APIs (`CGVirtualDisplay` and one that shows a hidden display), so a macOS update may break it.
> - It has been used in earnest on one real device, a Nexus 7 2013 Wi-Fi (unofficial LineageOS 20), with one Apple Silicon Mac. A real Pixel 10 has passed short runs. Everything else was tested [in the Android emulator](#tested-devices), which says nothing about speed or a device's own decoder.
> - Most of the code was written with AI (Claude).

## Requirements

- Apple Silicon Mac (tested on macOS 27.3.1) with Xcode and JDK 17
- Android Studio, for its Kotlin compiler (or set `KOTLINC` to another `kotlinc`)
- Android SDK: platform-tools, build-tools 36.0.0, platform android-33
- A device with Android 11 or later and USB debugging allowed for this Mac

`android/build.sh` signs the APK with Android's standard debug keystore (`~/.android/debug.keystore`), which Android Studio normally creates the first time it builds an app.

## Getting started

1. Connect the device and run `./subdisplay.sh build`, `./subdisplay.sh install`, then `./subdisplay.sh start`. The Android app is installed automatically.
2. macOS asks for permission. Turn on **SubDisplay for Android** under System Settings → Privacy & Security → Screen & System Audio Recording.
3. Run `./subdisplay.sh start` again. The device now appears under its model name in System Settings → Displays, where you can change its position. The resolution can be changed there or [in the menu](#resolution).

`./subdisplay.sh install` moves the built app, **SubDisplay for Android**, to the Applications folder. It contains the start script and the Android app, so it works without this folder (`adb` from the Android SDK is still needed). Opening it puts an icon in the menu bar; there is no window. Its menu turns the display and [touch input](#touch) on and off, shows the frame rate and latency, and quits the app, which also turns the display off. The tablet in the icon is filled while the display is on.

### Resolution

**解像度** (resolution) in the menu bar menu offers up to five steps, from larger text to more space, like the Mac's own Display settings. The current one is checked. For example:

| Screen | Larger text | | Standard | | More space |
|---|---|---|---|---|---|
| Nexus 7 (1920×1200) | 960×600 | 1096×686 | 1280×800 | 1536×960 | 1920×1200 |
| Pixel 10 (2424×1080) | 1212×540 | 1384×616 | 1616×720 | 1938×864 | 2424×1080 |

- While the display is on, a choice takes effect at once. While it is off, it is used from the next start, for both portrait and landscape. A device must have been used once before its steps can be shown.
- The choice is remembered for each device, orientation and, on a foldable, screen. Changes made in System Settings are remembered the same way and show up in the menu.
- Small screens have fewer steps, because sizes too small for the Mac's windows are left out. The largest step is the screen's own pixels.
- This changes how much fits on the display, not the size of the picture sent to the device (`--scale`), so the speed stays the same.

### Touch

Touch input is off until you turn it on: choose **タッチ操作** (touch input) in the menu bar menu, then turn on **SubDisplay for Android** under System Settings → Privacy & Security → Accessibility. If the app is not in that list, add it with the + button. If taps still do nothing, turn the display off and on again. The display works without this permission.

| On the tablet | On the Mac |
|---|---|
| Tap | Click (tap twice for a double click) |
| Move one finger | Drag |
| Move two fingers | Scroll |
| Long press | Right click |

The Mac has only one pointer, so a touch moves it to the tablet's display and it stays there.

### Terminal


| Action | Command |
|---|---|
| Start the way the device is held now | `./subdisplay.sh start` |
| Start in portrait (the sensor picks which end is up) | `./subdisplay.sh start --portrait` |
| Start in a fixed direction | `./subdisplay.sh start --top up` (`up` / `down` / `left` / `right`: where the device's top edge points; what is up is the way it was built, so `up` is landscape on a tablet built wide) |
| Choose a device when several are attached | `./subdisplay.sh devices`, then `./subdisplay.sh use SERIAL` (or `start --device SERIAL`) |
| Stop | `./subdisplay.sh stop`, the menu bar icon, or Home on the device |
| Status | `./subdisplay.sh status` |

One device is used at a time. When several are attached, the menu lists them under the on/off item; the checked one is used.

The direction is chosen at start and stays fixed. If the device lies flat, its screen's current direction is used. Some large devices do not let an app choose the direction; there the display follows the device instead, also while it is on.

On-screen messages are in Japanese.

Other options for `start`: `--fps 30`, `--mbps 10`, `--mode 960x600`, `--scale 0.75` (send a smaller picture, for devices that are too slow), `--tiles 1` or `2` (streams), `--inflight N`, `--pattern` (test pattern; needs no screen recording permission), `--touch-test` (write touches to the log instead of clicking).

- **After rebuilding the Mac app**, the permissions stop working because the signature changes. Run `tccutil reset ScreenCapture local.subdisplay` (and `tccutil reset Accessibility local.subdisplay` if you use touch), start again, and turn the switches back on. Toggling a switch alone does not fix it.
- **After changing the Android app**, raise `versionCode` in `android/AndroidManifest.xml` and `APK_VERSION` in `subdisplay.sh` together. `start` then updates the app on the device.
- Stopping removes the virtual display and the `adb forward`. If the Mac app was force-killed, run `stop` to clear the forward.
- Constant charging wears old batteries. Unplug the tablet when you are not using it.

## How it works

Virtual display (`CGVirtualDisplay`) → ScreenCaptureKit → VideoToolbox (H.264) → `adb forward` → MediaCodec → SurfaceView

It is built on what the two systems provide. The only library added is Kotlin's standard library in the Android app.

| Where | Technology | Role |
|---|---|---|
| Mac (Objective-C) | **`CGVirtualDisplay`** | Creates the virtual display, which is what makes this an extended display and not a mirror |
| Mac | ScreenCaptureKit | Captures the virtual display |
| Mac | VideoToolbox | Compresses the picture to H.264 in hardware with low latency |
| Link | `adb forward` | Carries the data over the USB cable, without Wi-Fi; a round trip takes about 1 ms |
| Android (Kotlin) | `LocalServerSocket` | Receives the data from the Mac |
| Android | **`MediaCodec`** | Decodes H.264 with the hardware decoder |
| Android | `SurfaceView` | Shows the picture with few extra copies |
| Android | Accelerometer | Tells which way the device is held at start |
| Mac | `CGEventPost` | Turns touches into mouse events |

`CGVirtualDisplay` is a private API, so a macOS update may break it.

### What made it work

- **The device decides the size:** At every connection the app reports the size of its window and whether its decoder can take the picture whole. When a foldable is opened or closed it reconnects, and the same virtual display gets a new size, so windows stay on it.
- **Two streams when needed:** The Nexus 7's hardware decoder is limited to 1920×1088, so its 1920×1200 picture is sent at full resolution as two halves and shown only when both are ready. Devices with a larger limit get one stream.
- **Less buffering in the decoder:** With an ordinary stream the Nexus 7's decoder holds back three frames. Limiting the encoder to one reference frame, rewriting the stream to picture order count type 2 (`mac/h264_poc.h`) and appending an access unit delimiter reduce that to one. Repeating the last picture pushes out the final frame.
- `KEY_LOW_LATENCY` is set only where the decoder announces it. On the Nexus 7 it makes `configure()` fail.
- **No unwanted relaunch:** macOS 27 may relaunch an app that exits while its menu bar item is still up, so the item is removed first.

## Security

- The picture travels only over the USB cable and is never written to a file. The Android app has no internet permission and accepts connections only through adb.
- Only the virtual display is captured, not the Mac's other screens.
- The Mac app runs only an `adb` signed by Google, and the programs it starts do not inherit its screen recording permission.
- Other apps on the tablet cannot take screenshots or recordings of the picture.
- Touch input is optional and off by default. The Mac turns touches only into clicks, drags and scrolling, only inside the virtual display, and never into key presses. If the connection ends while a finger is down, the button is released.

Remaining risks: malware already running on the Mac could still redirect the virtual display's picture, and the Mac does not check that the receiving app on the tablet is the genuine one. The picture is shown even while the tablet is locked.

**Touch input adds a risk:** while it is on, whatever is at the tablet end of the connection can click in the windows on the virtual display. That includes a fake receiving app, malware on the Mac that takes over the connection, and anyone holding the tablet, even while it is locked. Clicks can do a lot, for example confirm a dialog, and the pointer events are not limited to one app. The Accessibility permission itself also allows more than this app uses it for. Turn touch input off when you do not need it.

A tablet with an unlocked bootloader and USB debugging is hard to protect if lost, so do not keep important accounts on it.

## Tested devices

2026-12-28. In the emulator: size, picture and tap positions, with a test pattern.

| Device | Screen | Result |
|---|---|---|
| Nexus 7 2013 Wi-Fi (real, Android 13) | 1920×1200 | See the measurements below |
| Pixel 10 (real, Android 17) | 1080×2424 | Works, landscape and portrait, including tap, drag and long press; about 60 fps, 15–17 ms median latency with a test pattern. Two-finger scrolling and long use not tested |
| Pixel Tablet (emulator, Android 15) | 2560×1600 | Works |
| Pixel C (emulator, Android 14) | 2560×1800 | Works, landscape and portrait |
| 10.1-inch tablet (emulator, Android 14) | 1280×800 | Works |
| 7-inch tablet (emulator, Android 12) | 1024×600 | Works |
| Pixel Fold (emulator, Android 14) | 2208×1840 / 2092×1080 | Works, also when opened or closed in use |
| Pixel 10 Pro Fold (emulator, Android 17) | 2076×2152 / 1080×2364 | Works, also when opened or closed in use |
| Generic 7.6 and 8-inch foldables (emulator, Android 15) | 1768×2208, 2200×2480 | Works; these have no separate outer screen |

## Measured performance

Nexus 7 2013, 2026-12-28, M5 Mac, USB 2.0, a window with moving text and a moving bar:

| Orientation | Frame rate | Median latency | 95th percentile |
|---|---|---|---|
| Landscape | 47–50 fps | 85–87 ms | 98–100 ms |
| Portrait | 54 fps | 82 ms | 94–96 ms |

Latency runs from the Mac's screen update to the end of rendering on the tablet (`OnFrameRendered`). It does not include the panel's response time. Dragging on the tablet did not change these numbers (53 fps, 84–85 ms in landscape).

## Not supported

Keyboard input, pinch and other gestures, momentum scrolling, audio, Wi-Fi, several devices at once, and turning between portrait and landscape while running (except on the devices mentioned above).

## License

[MIT License](LICENSE). Android, Nexus and Pixel are trademarks of Google LLC. Mac, macOS, iPad and Sidecar are trademarks of Apple Inc. They are used only to identify compatible devices.

---

# 日本語

USBでつないだAndroidのタブレットやフォルダブルを、macOSの2枚目の画面として使います。iPadのSidecarに近い使い方です。画面の大きさは端末に合わせて決まり、フォルダブルは使用中の開閉にも対応します。Mac側・タブレット側とも自作で、第三者のアプリは使いません。

> [!NOTE]
> 個人が自分用に作った**非公式**のソフトウェアです。GoogleおよびAppleとは関係がなく、承認も受けていません。動作の保証やサポートはなく、利用は自己責任でお願いします。
>
> - macOSの非公開API(`CGVirtualDisplay` と、隠された画面を戻すもの)を使っているため、macOSの更新で動かなくなる可能性があります。
> - 実機で実際に使って確認したのは、LineageOS 20(非公式ビルド)を入れた Nexus 7 2013 Wi-Fi 1台と、Apple Silicon Mac 1台だけです。Pixel 10の実機では、短時間だけ確認しました。ほかの機種は[エミュレーターでの確認](#確認した端末)で、速度や機種ごとのデコーダーの癖は分かっていません。
> - コードの大部分は、AI(Claude)を使って書いています。

## Macアプリでの操作

次を実行すると、**SubDisplay for Android** を作ってアプリフォルダに入れます。

```bash
./subdisplay.sh build && ./subdisplay.sh install
```

アプリを開くと、メニューバーにアイコンが出ます。ウインドウはありません。クリックするとメニューが開きます。

- **拡張画面をオン/オフにする:** オンにすると、そのときの端末の向きで始まります。オンの間は、アイコンのタブレットが塗りつぶしになります。
- **端末を選ぶ:** 同時に使えるのは1台です。複数つながっているときは、「拡張画面をオンにする」の下に端末の一覧が出るので、使う1台にチェックを付けます。
- **タッチ操作:** タブレットのタッチでMacを操作できるようにします([タッチ操作](#タッチ操作))。最初はオフです。
- **解像度を変える:** 「解像度」から、「文字を拡大」〜「スペースを拡大」の最大5段階で選べます([解像度](#解像度))。
- **状態の表示:** オンの間は、フレームレートと遅延を確認できます。
- **アプリを終了:** 拡張画面がオンのときは、切ってから終了します。
- 向きは起動時に決まり、使用中は固定されます。変えるときは、いったん切ってから入れ直します。平らに置いて起動したときは、そのときの画面の向きになります。アプリからの向きの指定を受け付けない大画面の端末では、使用中も端末の向きに従います。
- ターミナルからの操作とも、状態がそろいます。
- 起動用のスクリプトとタブレット用のアプリも中に入っているので、このフォルダがなくても動きます(Android SDKの `adb` は必要です)。
- ログは `~/Library/Application Support/SubDisplay for Android/subdisplay.log` です。

### 解像度

メニューの「解像度」で選びます。今の段階にチェックが付きます。例:

| 画面 | 文字を拡大 | | 標準 | | スペースを拡大 |
|---|---|---|---|---|---|
| Nexus 7(1920×1200) | 960×600 | 1096×686 | 1280×800 | 1536×960 | 1920×1200 |
| Pixel 10(2424×1080) | 1212×540 | 1384×616 | 1616×720 | 1938×864 | 2424×1080 |

- 拡張画面がオンのときは、選ぶとすぐに変わります。オフのときは次回から、縦横どちらの向きにも使います。段階が出るのは、その端末で一度オンにした後です。
- 端末と向きごとに記憶します。フォルダブルでは、外側と内側の画面も別々です。「システム設定 → ディスプレイ」で変えたときも同じように記憶し、メニューに反映します。
- 小さい画面では、Macのウインドウに狭すぎる段階を省くため、数が減ります。いちばん広い段階は、端末の画面の画素数と同じです。
- 変わるのは画面に入る量で、端末に送る映像の大きさ(`--scale`)は変わりません。そのため、速度は同じです。

### タッチ操作

メニューの「タッチ操作」を選び、「システム設定 → プライバシーとセキュリティ → アクセシビリティ」で **SubDisplay for Android** をオンにします。一覧にないときは「+」で追加します。タップしても反応しないときは、拡張画面をいったん切ってから入れ直してください。許可がなくても、画面の表示は使えます。

| タブレット | Mac |
|---|---|
| タップ | クリック(続けて2回でダブルクリック) |
| 1本指で動かす | ドラッグ |
| 2本指で動かす | スクロール |
| 長押し | 右クリック |

Macのポインターは1つなので、触れるとポインターが拡張画面に移り、そのまま残ります。

### 許可が効かなくなったとき

Macアプリを作り直すと署名が変わり、設定ではオンなのに許可が効かなくなります。次を実行してからもう一度起動し、設定で **SubDisplay for Android** をオンにして、再度起動します。2行目はタッチ操作を使う場合だけ必要です。設定のスイッチをオフ・オンするだけでは直りません。

```bash
tccutil reset ScreenCapture local.subdisplay
tccutil reset Accessibility local.subdisplay
```

## ターミナルからの使い方

| 操作 | コマンド |
|---|---|
| 起動(今の向き) | `./subdisplay.sh start` |
| 起動(縦。上下はセンサーで決まる) | `./subdisplay.sh start --portrait` |
| 向きを指定して起動 | `./subdisplay.sh start --top up`(`up` / `down` / `left` / `right`。端末の上端が向く方向。横長が標準のタブレットでは `up` が横表示) |
| 使う端末を選ぶ | `./subdisplay.sh devices` で一覧を出し、`./subdisplay.sh use シリアル番号`(`start --device シリアル番号` でも可) |
| 終了 | `./subdisplay.sh stop`(メニューバーのアイコンのメニュー、またはタブレットのHome/戻るでも可) |
| 状態 | `./subdisplay.sh status` |
| ビルド | `./subdisplay.sh build` |
| アプリフォルダに入れる | `./subdisplay.sh install`(入っているときは置き換え。以後はこちらが使われます) |

- 初回は「システム設定 → プライバシーとセキュリティ → 画面収録とシステムオーディオ録音」で **SubDisplay for Android** をオンにします。
- 画面の位置は「システム設定 → ディスプレイ」の、端末の機種名の画面で変えられます。解像度はそこでも[メニュー](#解像度)でも変えられます。
- 終了すると仮想ディスプレイと `adb forward` は消えます。Mac側を強制終了したときは `stop` で転送設定を消してください。
- `build` でMac側を作り直した後は、[許可が効かなくなったとき](#許可が効かなくなったとき)の手順が必要です。
- Androidアプリを変更したときは、`android/AndroidManifest.xml` の `versionCode` と `subdisplay.sh` の `APK_VERSION` を一緒に上げてください。次の `start` で端末のアプリが更新されます。
- 常時の給電は古い電池の負担になります。使わないときはケーブルを抜いてください。

`start` の後ろに付けられるもの: `--fps 30`、`--mbps 10`、`--mode 960x600`、`--scale 0.75`(映像を小さくして送る。遅い端末向け)、`--tiles 1` / `2`(送る本数)、`--inflight N`、`--pattern`(テスト画像。画面収録の許可は不要)、`--touch-test`(クリックせず、タッチをログに書く)。

## 必要なもの

Apple Silicon Mac(macOS 27.3.1で確認)、Xcode、JDK 17、Android Studio(Kotlinコンパイラを使用)、Android SDK(platform-tools、build-tools 36.0.0、platform android-33)、USBデバッグを許可したAndroid 11以降の端末。

## 仕組み

仮想ディスプレイ(`CGVirtualDisplay`)→ ScreenCaptureKit → VideoToolbox(H.264)→ `adb forward` → MediaCodec → SurfaceView

OS標準の機能だけで作っています。外部のライブラリは、Android側に入るKotlinの標準ライブラリだけです。

| 場所 | 技術 | 役割 |
|---|---|---|
| Mac(Objective-C) | **`CGVirtualDisplay`** | 仮想ディスプレイを作る。ミラーではない拡張画面になるのはこれのおかげ |
| Mac | ScreenCaptureKit | 仮想ディスプレイの映像を取り込む |
| Mac | VideoToolbox | 映像をH.264に低遅延で圧縮する(ハードウェア処理) |
| 接続 | `adb forward` | USBケーブル越しに通信する。Wi-Fiは使わず、往復は約1 ms |
| Android(Kotlin) | `LocalServerSocket` | Macからのデータを受け取る |
| Android | **`MediaCodec`** | ハードウェアデコーダーでH.264を映像に戻す |
| Android | `SurfaceView` | 映像を余分なコピーを減らして表示する |
| Android | 加速度センサー | 起動時の端末の向きを判別する |
| Mac | `CGEventPost` | タッチをマウスの操作に変える |

`CGVirtualDisplay` は非公開APIです。macOSの更新で動かなくなる可能性があります。

### 工夫したところ

- **大きさは端末が決める:** 接続のたびに、アプリがウインドウの大きさと、デコーダーが映像を1本で受けられるかを伝えます。フォルダブルを開閉すると接続し直し、同じ仮想ディスプレイの大きさだけを変えるので、置いたウインドウは残ります。
- **必要なときだけ2分割:** Nexus 7のデコーダーは上限が1920×1088のため、1920×1200の映像を2つに分けて等倍で送り、両方そろってから表示します。上限が大きい端末には1本で送ります。
- **デコーダーの溜め込みを減らす:** Nexus 7のデコーダーは標準のストリームだと3フレーム保留します。参照フレームを1枚に制限し、POC type 2への書き換え(`mac/h264_poc.h`)と末尾のAUDで1フレームに減らし、最後の1枚は同じ画像の再送で押し出します。
- **勝手な再起動を防ぐ:** macOS 27は、メニューバーのアイコンを残したまま終了したアプリを起動し直すことがあります。そのため、アイコンを外してから終了します。
- `KEY_LOW_LATENCY` は、対応をうたうデコーダーにだけ指定します。Nexus 7では `configure()` が失敗します。

## セキュリティ

- 映像はUSBケーブルだけを通り、ファイルには残しません。タブレットのアプリはインターネットの権限を持たず、adb経由の接続だけを受け付けます。
- 取り込むのは仮想ディスプレイだけで、Macのほかの画面は対象外です。
- Macアプリが実行する `adb` は、Googleの署名が付いたものだけです。アプリが起動するプログラムに、画面収録の許可は引き継がれません。
- タブレットのほかのアプリは、映像のスクリーンショットや録画ができません。
- タッチ操作は任意で、最初はオフです。Mac側はタッチをクリック・ドラッグ・スクロールだけに変え、範囲は仮想ディスプレイの中に限り、キー入力は送りません。指を置いたまま接続が切れたときは、ボタンを離します。

残るリスク: Macですでに動いている不正なプログラムは、仮想ディスプレイの映像の送り先を変えられる可能性があります。また、受信側が本物のアプリかどうかは確かめていません。タブレットがロック中でも画面は表示されます。

**タッチ操作で増えるリスク:** オンの間は、接続のタブレット側にいる相手が、仮想ディスプレイ上のウインドウをクリックできます。偽の受信アプリ、接続を乗っ取ったMac上の不正なプログラム、タブレットを手にした人(ロック中でも)が当てはまります。確認ダイアログの承認など、クリックだけでもできることは多く、対象のアプリも限定していません。また、アクセシビリティの許可そのものは、このアプリが使う範囲より広い操作を認めるものです。使わないときはタッチ操作をオフにしてください。

ブートローダーがアンロック済みでUSBデバッグが有効な端末は、紛失すると守りにくいため、大事なアカウントは入れないでください。

## 確認した端末

2026-12-28時点。エミュレーターでは、テスト画像で大きさ・表示・タップの位置を確かめました。

| 端末 | 画面 | 結果 |
|---|---|---|
| Nexus 7 2013 Wi-Fi(実機、Android 13) | 1920×1200 | 下の実測を参照 |
| Pixel 10(実機、Android 17) | 1080×2424 | 横・縦とも、タップ、ドラッグ、長押しを含めて動作。約60 fps、テスト画像での遅延の中央値15〜17 ms。2本指スクロールと長時間の使用は未確認 |
| Pixel Tablet(エミュレーター、Android 15) | 2560×1600 | 動作 |
| Pixel C(エミュレーター、Android 14) | 2560×1800 | 横・縦とも動作 |
| 10.1インチ(エミュレーター、Android 14) | 1280×800 | 動作 |
| 7インチ(エミュレーター、Android 12) | 1024×600 | 動作 |
| Pixel Fold(エミュレーター、Android 14) | 2208×1840 / 2092×1080 | 使用中の開閉も動作 |
| Pixel 10 Pro Fold(エミュレーター、Android 17) | 2076×2152 / 1080×2364 | 使用中の開閉も動作 |
| 汎用の7.6・8インチのフォルダブル(エミュレーター、Android 15) | 1768×2208、2200×2480 | 動作(外側の画面がない設定) |

## 実測(Nexus 7 2013、2026-12-28、M5 Mac、USB 2.0)

| 条件 | fps | 遅延 中央値 | 遅延 95% |
|---|---|---|---|
| 横表示で文字と帯が動くウィンドウ | 47〜50 | 85〜87 ms | 98〜100 ms |
| 縦表示で文字と帯が動くウィンドウ | 54 | 82 ms | 94〜96 ms |
| ほぼ静止した画面 | 変化時のみ | 80〜125 ms | 〜166 ms |

遅延は、Macの画面が更新された時刻からタブレットの表示処理が完了した時刻(`OnFrameRendered`)までで、液晶の応答は含みません。タブレットでドラッグしている間も、横表示で53 fps・84〜85 msと変わりませんでした。

## 未対応

キー入力、ピンチなどほかのジェスチャー、慣性スクロール、音声、Wi-Fi接続、複数台の同時使用、使用中の縦横の切り替え(起動時の向きに固定。前述の端末を除く)。

## ライセンス

[MIT License](LICENSE)

Android、Nexus、Pixel は Google LLC の商標、Mac、macOS、iPad、Sidecar は Apple Inc. の商標です。対応機種を示すためだけに使っています。
