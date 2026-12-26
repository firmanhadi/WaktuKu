# WaktuKu

A small, private time tracker for the macOS menu bar. It records which app and window you use, and keeps everything on your Mac, unless you turn on encrypted sync with your own GitHub repository. No third-party libraries.

WaktuKu is an independent project and is not affiliated with Timing or its makers.

**[Help](https://firmanhadi.github.io/WaktuKu/)** explains how to install and use it.

## Features

- Records the active app and window title every 5 seconds
- Leaves out idle time, sleep, and time when the screen is locked
- Counts **machine time** separately: an app that keeps processing or downloading while you are away
- Shows a day by hour and a week by day, with a breakdown per app and window title
- Shows stats for any dates, devices or search words: time per project, average weekday and hour, productivity, and your most used apps
- Exports to Excel or CSV
- Imports your history from Timing
- Sorts time into projects by app and by keywords
- Restores and combines your history on several Macs through a private GitHub repository (optional)
- Lets you add time by hand, such as lectures and meetings
- Skips apps and pages you don't want recorded, and does not store the titles of private browser windows
- Pause, idle limit, and launch at login from the menu bar

## Install

**[Download WaktuKu for Mac](https://github.com/firmanhadi/WaktuKu/releases/latest)** (macOS 14 or later, Apple and Intel chips)

Open the `.dmg` file and follow **How to install.txt** in it. Later, **Help > Look for a New Version** in the menu opens the download page; WaktuKu never checks by itself. macOS blocks the first launch, because the app is not registered with Apple: allow it with **Open Anyway** in **System Settings > Privacy & Security**.

## Build

Needs macOS 14 or later and the Swift command line tools (`xcode-select --install`). Xcode is not needed.

```sh
scripts/build.sh --install   # installs to ~/Applications and opens it, replacing a running older version
```

Without `--install`, the app stays in `~/Library/Caches/WaktuKu-build`.

To share the app, run `scripts/build.sh --dmg`. It makes `dist/WaktuKu-<version>.dmg`, for Macs with Apple and Intel chips. Attach it to a new [release](https://github.com/firmanhadi/WaktuKu/releases), after raising the version in `Support/Info.plist`. Sign every version with the same certificate (see [Permissions](#permissions)), or users have to allow Accessibility access again after each update.

Run the tests:

```sh
swift test --scratch-path ~/Library/Caches/WaktuKu-build/debug \
  -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

The `-plugin-path` part is only needed without Xcode, because SwiftPM does not find the Swift Testing plugin by itself.

## Windows

[`windows/`](windows/README.md) has a small recorder for Windows computers. It syncs to the same data repository, and its time appears in WaktuKu on the Mac.

## Permissions

Window titles need **System Settings > Privacy & Security > Accessibility**. App times work without it.

Without a signing certificate, macOS treats every rebuild as a new app and window titles stop being recorded, even though the switch still looks on. Remove WaktuKu from the list and allow it again.

To avoid that, create a free certificate once:

1. Open **Keychain Access** and choose **Keychain Access > Certificate Assistant > Create a Certificate…**
2. Name it `WaktuKu`, choose **Self-Signed Root** and the certificate type **Code Signing**, and click **Create**.
3. Run `scripts/build.sh --install`. If macOS asks whether codesign may use the key, enter your Mac password and choose **Always Allow**.
4. Remove WaktuKu from the Accessibility list and allow it one last time.

The certificate is valid for one year; after that, create a new one and allow access again. The build script finds the certificate by its name. To use another one, set `WAKTUKU_SIGN_ID` to its name.

## Your data

Everything is in `~/Library/Application Support/WaktuKu/waktuku.db`, a SQLite file that is not encrypted. Window titles can contain private information, such as email subjects. Pause tracking, or use **[Do Not Record](https://firmanhadi.github.io/WaktuKu/#do-not-record)**, when you don't want them recorded. To erase all history, quit the app and delete that folder.

## Code

| Path | Contents |
|---|---|
| `Sources/WaktuKuCore` | Storage, recording rules and reports; covered by tests |
| `Sources/WaktuKu` | macOS sampling, menu and dashboard |
| `windows` | Recorder for Windows, in Python |
| `docs` | The [help page](https://firmanhadi.github.io/WaktuKu/), served by GitHub Pages. Its pictures show made-up data |

## License

[MIT](LICENSE)
