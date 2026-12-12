# Wifix

Wifix keeps your Windows laptop connected to campus Wi-Fi. No of being kicked off with no way back, right in the middle of a long download (yay),
and no more logging in to the portal ten times a day.

Campus networks with a login page are rough on Windows: random disconnects, a login page that never shows
up, and a lot of reconnecting by hand. The same networks behave fine on Linux, thanks to NetworkManager.
Wifix brings that approach to Windows.

It runs quietly in the background. Wi-Fi drops? It's back in seconds. Portal logs you out? You're logged
right back in.

<p align="center">
  <img src="docs/screenshot.png" alt="Wifix settings window" width="640">
</p>

## Getting started

Takes about a minute:

1. Download and unzip Wifix.
2. Double-click `Wifix.cmd`.
3. Enter your campus network name and your portal username and password.
4. Click **Save & install** and allow the admin prompt.

Wifix now starts by itself every time you sign in to Windows. Open it from the Start menu whenever you want
to check the status or change a setting.

Heads up: your Wi-Fi drops for a few seconds during install while the adapter restarts, and the portal may ask
you to log in one more time. After that, you're set.

## What it does

- Reconnects within seconds after a drop, and right after your laptop wakes from sleep.
- Logs in to the captive portal for you (Sophos/Cyberoam, Fortinet and regular login pages) and keeps the
  session alive. If it can't handle a portal, it opens the login page in your browser instead.
- Fixes the Windows settings that cause drops in the first place: random MAC addresses, Wi-Fi power saving,
  Windows switching the adapter off, aggressive roaming, and hopping to other networks. Uninstalling puts
  them all back.
- If you're connected but there's no internet, it renews DHCP, then reconnects, then restarts the adapter.
- Leaves you alone when you disconnect on purpose, switch to another network, or press **Pause**.

## How it works

Wifix borrows NetworkManager's playbook. A background task listens for Windows
Wi-Fi events, and while you're online it sends a tiny request to Ubuntu's connectivity check every 5
seconds. The reply tells Wifix whether you're online, stuck behind a login page, or offline, and it fixes
things right away instead of waiting for you to notice.

## The app

| Button | What it does |
|---|---|
| Save | Saves your settings. The background task picks them up within seconds. |
| Save & install / update agent | Saves and installs or updates the background task. |
| Sign in now | Logs in to the portal right away, connecting first if needed. |
| Reconnect now | Drops the campus network and joins it again. |
| Pause / Resume | Stops or restarts automatic reconnecting. |
| Diagnostics | A full report of what Wifix sees. Handy when something's off. |
| Open log | Every drop, reconnect and login, with times. |

Leave **Sign-in method** on *Automatic*. If automatic login doesn't work for your campus, run Diagnostics to
see what Wifix found. You can also type the portal address yourself, for example
`http://192.168.254.1:8090/httpclient.html`.

## Windows 11 location setting

Windows 11 (24H2 and newer) hides Wi-Fi names from apps unless location access is allowed. Wifix still works
with it off, but you won't see the network list or signal strength. To turn it on, go to
**Settings › Privacy & security › Location**, switch on **Location services** and
**Let desktop apps access your location**, then restart. The app shows a shortcut to this page when it's needed.

## Your password

Your portal password is saved only on your PC, in `%LOCALAPPDATA%\Wifix\credentials.json`. It's encrypted
with your Windows account, never written to logs, and only ever sent to your campus portal. Click **Forget**
in the app to delete it. If you'd rather not save it at all, set the sign-in method to
*Just open my browser*.

## Updating and uninstalling

To update, unzip the new version and click **Save & update agent** using the new folder's `Wifix.cmd`. No
need to uninstall first, and your settings are kept.

If you used Wifix under its earlier name (CampusWifi), just install Wifix. It removes the old version and
moves your settings over.

To uninstall, click **Uninstall** in the app. All the Windows settings Wifix changed go back to how they were.

<details>
<summary>Removing the older "CampusWifiWatchdog" script by hand</summary>

<br>

Installing Wifix removes it automatically. To remove it without installing Wifix, run this in an
administrator PowerShell window:

```powershell
Unregister-ScheduledTask -TaskName CampusWifiWatchdog -Confirm:$false
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
Remove-Item "$env:ProgramFiles\CampusWifi\$sid" -Recurse -Force
Remove-Item "$env:LOCALAPPDATA\CampusWifi\wifi.log*", "$env:LOCALAPPDATA\CampusWifi\recovery.json" -Force -ErrorAction SilentlyContinue
```

</details>

<details>
<summary>Advanced settings and file locations</summary>

<br>

Most settings are in the app. A few extra ones live in `%LOCALAPPDATA%\Wifix\config.json`:

| Setting | Default | What it does |
|---|---|---|
| `probe_interval_seconds` | `5` | How often Wifix checks your connection while you're online |
| `portal.keepalive_seconds` | `90` | How often it pings the portal to keep your login alive |
| `portal.username_field`, `portal.password_field`, `portal.extra_fields` | | Form field names, if a custom portal is guessed wrong |
| `portal.trust_portal_certificate` | `private-ip` | Accept self-signed portal certificates only on campus IP addresses |
| `adapter` | | Which Wi-Fi adapter to use, if you have more than one |

Unticking one of the Windows fixes in the app stops Wifix from applying it again, but doesn't undo it. To undo
it, uninstall and reinstall with that fix unticked.

| What | Where |
|---|---|
| Program | `C:\Program Files\Wifix\` |
| Settings, log, status | `%LOCALAPPDATA%\Wifix\` |
| Backup of your original Windows settings | `C:\ProgramData\Wifix\` |
| Background task | Task Scheduler › `Wifix` |

From PowerShell: `.\Wifix.ps1 -Install`, `.\Wifix.ps1` (diagnostics), `.\Wifix.ps1 -Uninstall [-Purge]`.

</details>

## Troubleshooting

- **The app says "not in range" but Windows says connected.** Turn on the Windows location setting (above),
  or update to the latest Wifix.
- **"Agent is not running".** Click **Save & update agent**, or sign out and back in.
- **The portal keeps rejecting the login.** Re-enter your password, click **Save**, then **Sign in now**.
- **Anything else.** Click **Diagnostics** and **Open log**, and share what they show.

Made by Avrit 🖖
