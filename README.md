# WaktuKu

A small, private time tracker for the macOS menu bar. It records which app and window you use, and keeps everything on your Mac: no account, no network access, no third-party libraries.

## Features

- Records the active app and window title every 5 seconds
- Leaves out idle time, sleep, and time when the screen is locked
- Shows a day by hour and a week by day, with a breakdown per app and window title
- Pause, idle limit, and launch at login from the menu bar

## Build

Needs macOS 14 or later and the Swift command line tools (`xcode-select --install`). Xcode is not needed.

```sh
scripts/build.sh --install   # installs to ~/Applications
open ~/Applications/WaktuKu.app
```

Without `--install`, the app stays in `~/Library/Caches/WaktuKu-build`.

Run the tests:

```sh
swift test --scratch-path ~/Library/Caches/WaktuKu-build/debug \
  -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

The `-plugin-path` part is only needed without Xcode, because SwiftPM does not find the Swift Testing plugin by itself.

## Permissions

Window titles need **System Settings > Privacy & Security > Accessibility**. App times work without it.

By default the app gets an ad-hoc signature, so macOS asks for this permission again after every rebuild. To avoid that, create a self-signed code signing certificate in Keychain Access (**Certificate Assistant > Create a Certificate**, type **Code Signing**) and build with its name:

```sh
WAKTUKU_SIGN_ID="My Certificate" scripts/build.sh --install
```

## Your data

Everything is in `~/Library/Application Support/WaktuKu/waktuku.db`, a SQLite file that is not encrypted. Window titles can contain private information, such as email subjects and pages in private browser windows. Pause tracking when you don't want them recorded. To erase all history, quit the app and delete that folder.

## Limits

- Watching a video or reading without touching the mouse or keyboard counts as idle after the limit you set (5 minutes by default).
- Websites appear by window title, not by address.

## Code

| Path | Contents |
|---|---|
| `Sources/WaktuKuCore` | Storage, recording rules and reports; covered by tests |
| `Sources/WaktuKu` | macOS sampling, menu and dashboard |
