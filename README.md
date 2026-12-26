# WaktuKu

A small, private time tracker for the macOS menu bar. It records which app and window you use, and keeps everything on your Mac, unless you turn on encrypted sync with your own GitHub repository. No third-party libraries.

WaktuKu is an independent project and is not affiliated with Timing or its makers.

## Features

- Records the active app and window title every 5 seconds
- Leaves out idle time, sleep, and time when the screen is locked
- Counts **machine time** separately: an app that keeps processing or downloading while you are away
- Shows a day by hour and a week by day, with a breakdown per app and window title
- Shows stats for any dates, devices or search words: time per project, average weekday and hour, productivity, and your most used apps
- Exports to Excel or CSV
- Sorts time into projects by app and by keywords
- Restores and combines your history on several Macs through a private GitHub repository (optional)
- Lets you add time by hand, such as lectures and meetings
- Skips apps and pages you don't want recorded, and does not store the titles of private browser windows
- Pause, idle limit, and launch at login from the menu bar

## Install

**[Download WaktuKu for Mac](https://github.com/firmanhadi/WaktuKu/releases/latest)** (macOS 14 or later, Apple and Intel chips)

Open the `.dmg` file and follow **How to install.txt** in it. macOS blocks the first launch, because the app is not registered with Apple: allow it with **Open Anyway** in **System Settings > Privacy & Security**.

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

## Projects

To put an app in a project, drag it from the **Apps** list onto the project, or click **Assign** in its row. An app can be in one project.

In an app you use for several projects, such as a browser, assign its pages: open the app in the **Apps** list, then drag a page to a project or click **Assign** in its row. Use the checkboxes to assign several at once.

- **Only this page** covers this title in every app. It wins over keywords, the app's project and the project of imported time, but not over a manual entry.
- **Remember by Keyword…** sorts similar pages too, also in the future: keep only the words they have in common, and choose the project. The keyword can count in this app only, or in all apps.
- **Everything with “…”** adds the name at the end of the title, such as "YouTube", as a keyword.
- Counters such as "(3)" at the start and the browser's name at the end are ignored. If the rest of the title changes, WaktuKu sees another page. Use a keyword for that.

You can also add keywords yourself: click **Edit Projects…** and enter keywords, one per line, that appear in the app name or window title.

- Upper and lower case and accents don't matter.
- A keyword matches words that start with it: `paper` finds "Papers" and "paper2", but not "newspaper".
- Keywords of up to 3 characters must match a whole word: `TA` does not find "table".
- Assigned pages win over keywords, keywords for one app win over other keywords, and those win over the app's project.
- When keywords from several projects match, the project highest in the list gets the time. If a project inside it matches too, that one gets it.

In the same window you can put a project inside another one. Its time then also counts for the project around it. Its **Productivity**, from 0% (very unproductive) through 50% (neutral) to 100% (very productive), is used for the productivity score. It does not carry over to the projects inside it.

Rules apply when a report is shown, so they also sort time you have already recorded. Anything that matches no project is listed under **Unassigned**.

## Stats

The **Stats** tab of the dashboard covers any dates: choose a preset such as **Past 30 Days**, or pick the first and last day. The arrows go to the dates before and after.

- Averages count every day that has begun, also days without activity.
- The chart shows days, weeks or months, depending on how many dates you choose.
- **Search** finds apps, window titles, projects and manual time entries that contain every word you type. All numbers then cover only what was found.
- **Devices** limits everything to one or more devices.
- **Productivity** is the average rating of your projects, weighted by time: 0% is very unproductive, 50% neutral, 100% very productive. Unassigned time counts as neutral.
- The chart shows outermost projects and the projects directly inside them. The eight largest have their own color. The rest are shown together as **Other projects**.

## Adding time

Choose **Add Time…** in the menu or the dashboard to add a lecture, a meeting or field work. **Fill a Gap** lists the parts of that day, from 10 minutes, without any activity.

- Time WaktuKu recorded in between is not counted twice. It moves to the project you choose, or stays in its own with **Automatic**.
- **Added Time** in the dashboard lists your entries for the day or week, to change or delete them. Deleting one brings back what was there before.
- An entry can be up to 24 hours long, has to be in the past, and cannot overlap with another one.
- **Ask what I did** in the menu opens this window by itself when you come back after 15, 30 or 60 minutes. It is off by default, does not ask overnight or while paused, and does not take the keyboard from the app you are in.
- Entries are synced to your other Macs. If you change one on two Macs, the newest change wins.
- Manual entries imported from Timing are part of the history, and cannot be changed here.

## Do not record

Choose **Do Not Record…** in the menu to list apps and keywords that WaktuKu skips. Their time is not counted at all, also not as machine time. To skip an app you see in the dashboard, click **Assign** in its row and choose **Do Not Record This App**.

- Keywords work as in projects: they match the app name or window title, so `internet banking` skips every page with that in its title.
- The list applies from now on. Time already recorded stays.
- It is synced to your other Macs, but the Windows recorder does not use it.

**Private browser windows:** their time counts, but the title is not stored. WaktuKu recognizes them by the end of the title, such as "(Private)" or "(Incognito)", so this needs a browser in English. Safari, Arc and Dia don't show it in the title. If older titles from private windows are in your history, the same window can remove them.

**Export** saves what the page shows, for the same dates, search and devices:

- **Excel Workbook…** has three sheets: hours per project, hours per project and day, and details by app and added time.
- **CSV File…** has only the details. If Excel shows everything in one column, use the workbook instead.
- Window titles are left out, unless you turn on **Include Window Titles** in the same menu. The names of added time are always included. Exported files are not encrypted.

## Machine time

When you go idle, lock the screen, or the screen turns off, WaktuKu keeps watching the app you left in front. Machine time is counted while that app, or a program it started, does one of these:

- uses at least half a CPU core
- asks macOS not to sleep, as many apps do for downloads and long tasks

It is never added to your active time, and it stops when the Mac sleeps. WaktuKu does not keep the Mac awake. For a long job in Terminal, use `caffeinate -i`, for example `caffeinate -i python process.py`.

Not detected: jobs in other apps than the one in front, jobs that run outside the app that started them (such as in Docker or tmux), and downloads in apps that don't ask macOS to stay awake.

## GitHub sync

Sync keeps an encrypted copy of your history and projects in a GitHub repository, and restores it on other Macs.

1. Create an empty private repository, separate from this one, for example `yourname/WaktuKu-data`.
2. On the Mac, install git (`xcode-select --install`) and sign in: `gh auth login` ([GitHub CLI](https://cli.github.com)). Without `gh`, git's own GitHub sign-in is used.
3. In the WaktuKu menu, choose **Set Up GitHub Sync…**, enter the repository, and choose a passphrase.

On another Mac, do steps 2 and 3 with the same repository and passphrase. Its history appears after the first sync.

WaktuKu syncs when it starts and every 30 minutes. Before you switch to another Mac, choose **Sync Now** to send the latest activity. Time from all Macs is added together. If you change projects on two Macs, the newest change wins.

The names of your Macs are synced too, for the device filter.

**Encryption:** files are encrypted with AES-256-GCM before upload, with a key made from your passphrase. There is no way to recover a forgotten passphrase. GitHub can still see which days have data for each Mac, roughly how much, and when it was synced.

**On this Mac:** the key is in `~/Library/Application Support/WaktuKu/sync.key`, next to the unencrypted history.

**Deleting:** removing titles of private windows replaces them in the current files on GitHub, but older encrypted versions stay in the repository's history. Erasing the history on one Mac does not erase the copy on GitHub. To remove it completely, delete the GitHub repository.

## Windows

[`windows/`](windows/README.md) has a small recorder for Windows computers. It syncs to the same data repository, and its time appears in WaktuKu on the Mac.

## Import from Timing

If [Timing](https://timingapp.com) is installed, the WaktuKu menu offers **Import from Timing…**. It reads Timing's local database and never changes it.

- Imported: apps, window titles, times, device names, and projects with their groups and productivity ratings, up to the moment WaktuKu began recording on this Mac.
- Past activities keep the project they had in Timing.
- Manual time entries move the time they cover to their own project, and you can search for their names. Hours in which nothing was recorded are added as **Manual entry**.
- Apps that spent at least 80% of the last year in one project are assigned to it, unless you already assigned them.
- Not imported: website addresses and file paths, and Timing's rules.

Import on one Mac only, because Timing's database already contains your other synced devices.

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

Everything is in `~/Library/Application Support/WaktuKu/waktuku.db`, a SQLite file that is not encrypted. Window titles can contain private information, such as email subjects. Pause tracking, or use **[Do Not Record](#do-not-record)**, when you don't want them recorded. To erase all history, quit the app and delete that folder.

## Limits

- Watching a video or reading without touching the mouse or keyboard counts as idle after the limit you set (5 minutes by default). It usually isn't machine time either.
- Websites appear by window title, not by address.

## Code

| Path | Contents |
|---|---|
| `Sources/WaktuKuCore` | Storage, recording rules and reports; covered by tests |
| `Sources/WaktuKu` | macOS sampling, menu and dashboard |
| `windows` | Recorder for Windows, in Python |

## License

[MIT](LICENSE)
