# Game House for Android

A thin shell around the guest client at `/play/`. It is not a second game engine:
the host owns the rules, the table state and the chat. The app is the screen, the
saved seat link and the share sheet.

## Build

The SDK and JDK used here:

```powershell
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
$env:ANDROID_HOME = "$env:LOCALAPPDATA\Android\Sdk"
$gradle = "$env:USERPROFILE\.gradle\wrapper\dists\gradle-8.9-bin\90cnw93cvbtalezasaz0blq0a\gradle-8.9\bin\gradle.bat"
& $gradle assembleDebug
```

The APK lands at `app\build\outputs\apk\debug\app-debug.apk`.

`local.properties` (the SDK path) is machine-local and git-ignored.

## Install

```powershell
adb install -r app\build\outputs\apk\debug\app-debug.apk
```

On a Xiaomi / HyperOS tablet this fails with
`INSTALL_FAILED_USER_RESTRICTED: Install canceled by user` until
**Settings → Additional settings → Developer options → Install via USB** is enabled,
with the screen unlocked to confirm. That is a device policy, not the APK.

## What it does

- **Open a table**: paste the invite link (`https://…/play/?table=…&key=…`); it is
  kept in `SharedPreferences` and reopened next launch.
- **The same client**: the WebView loads `/play/`, so boards, chat and rules always
  match the host. The page strips the key from the address bar and keeps it locally.
- **Share**: sends the current table URL (without the key) to another app.
- **Table**: returns to the link screen.
- **Back**: navigates inside the page first, then returns to the link screen.
- **Links**: `wa.me` and WhatsApp open in WhatsApp; `gamehouse://play?table=…` and
  `https://agent.example.com/play/…` can open the app (Android may show a chooser
  until the domain publishes `assetlinks.json`).

## Not here

No game rules, no local state, no background push. The turn notice is WhatsApp; the
table is live only while the host is running and reachable.
