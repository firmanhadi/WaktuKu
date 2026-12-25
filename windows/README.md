# WaktuKu recorder for Windows

Records the active app and window title every 5 seconds and syncs them, encrypted, to your WaktuKu data repository. There are no reports on Windows: see them in WaktuKu on your Mac.

## Set up

Set up GitHub sync in WaktuKu on the Mac first. Then, on Windows 10 or 11:

1. Install [Python](https://www.python.org/downloads/windows/) 3.10 or later and [Git for Windows](https://git-scm.com/download/win).
2. Open **PowerShell** and get the recorder. Git opens your browser to sign in to GitHub:

   ```powershell
   cd $HOME
   git clone https://github.com/firmanhadi/WaktuKu.git
   cd WaktuKu\windows
   py -m pip install -r requirements.txt
   ```

3. Connect it to your data, with the passphrase you use on the Mac:

   ```powershell
   py waktuku_recorder.py setup firmanhadi/WaktuKu-data
   ```

4. Start it, now and each time you sign in to Windows:

   ```powershell
   py waktuku_recorder.py startup on
   pyw waktuku_recorder.py run
   ```

A blue clock appears near the Windows clock, possibly behind the **^** arrow. Its menu has **Pause**, **Sync Now** and **Quit**.

## How it works

- It syncs when it starts and every 30 minutes. The Mac shows the new time after its own next sync.
- After 5 minutes without mouse or keyboard input, time counts as idle and is taken back. The lock screen and sleep are not counted. There is no machine time.
- In WaktuKu, choose this computer under **Devices** in Stats. Your keywords apply to its time too. Apps have to be assigned to projects once more, because Windows apps have other IDs.
- Titles of windows that run as administrator are recorded, but the app may show as "Unknown".

## Your data

Everything is in `%LOCALAPPDATA%\WaktuKu`: the history (`recorder.db`, not encrypted), the encryption key and an error log without window titles. Only this computer's own history is stored here.

Window titles can contain private information. Pause the recorder when you don't want them recorded.

To remove it, choose **Quit**, run `py waktuku_recorder.py startup off`, and delete both folders. What was already synced stays on GitHub and on your Mac.

## Update

Choose **Quit**, then:

```powershell
cd $HOME\WaktuKu\windows
git pull
py -m pip install -r requirements.txt
pyw waktuku_recorder.py run
```

## Tests

```powershell
py -m unittest
```
