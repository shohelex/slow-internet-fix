# Internet Fix

A small toolkit for Windows that keeps an eye on a flaky Wi-Fi connection and fixes it when it goes bad.

- **Watchdog**: runs hidden in the background, checks the connection every minute and applies gentle fixes by itself.
- **Dashboard**: a live page at `http://localhost:8765/` that shows what the connection is doing, with one-click fixes.

Both start by themselves when you sign in to Windows.

## Install

**Requirements:** Windows 10 or 11, with the Windows PowerShell that comes with it. You need administrator rights once, during install.

1. Download the repository (**Code → Download ZIP**) and unzip it to a folder you will keep, for example `C:\Internet Fix`.
2. Right-click `install.ps1` and choose **Run with PowerShell**. Allow the administrator prompt.
3. An **Internet Fix** icon appears on the desktop. Double-click it to open the dashboard.

`install.ps1` adds the watchdog and the dashboard to startup and starts both right away. To remove them, run `uninstall.ps1` the same way. The files themselves stay where they are.

> [!NOTE]
> Both scripts look for a network adapter named `Wi-Fi`, which is the Windows default. If yours has another name (see **Settings → Network & internet → Advanced network settings**), change `$AdapterName` at the top of `wifi_watchdog.ps1` and `dashboard_server.ps1`.

## Dashboard

Open it with the desktop icon. It opens in its own compact window (960 × 800, in Edge when Edge is installed) and starts the background parts first if they are not running. If you resize the window, it opens at your size from then on. It refreshes every 2 seconds and shows:

- reply time to the router and to the internet, with lost pings marked
- how much this PC is downloading and uploading
- data used this session (since you signed in), today, this week and this month
- Wi-Fi signal, band, channel and link speed
- the problems it has detected, each with a **Fix** button where a fix exists
- what was done from the page, and the watchdog's log
- a **Priority mode** switch (see below)
- tools: **Fix slow internet**, **Restart Wi-Fi**, **Clear DNS cache**, **Renew IP address**, **Run speed test**

**Problems it detects:** Wi-Fi not connected, unstable link to the router, slow internet beyond the router, slow downloads, slow name lookups (DNS), being on the 2.4 GHz band when 5 GHz is in range, weak signal, this PC using the connection heavily, and the watchdog not running.

**Fix slow internet** works step by step and checks the internet after each step. It stops as soon as the internet is fine:

1. Clear the DNS cache
2. Renew the IP address
3. Reconnect to the Wi-Fi network
4. Restart the Wi-Fi card

If all four steps fail, the router or the internet provider is the cause.

**Data used** counts download plus upload on the PC's real network cards (Wi-Fi and cable). Virtual ones such as VPN, VMware or WSL are left out, because the same traffic also passes through a real card. The totals are saved in `data_usage.json`, so they carry on across restarts of the dashboard and of Windows. Traffic from before the first install is not known, so week and month start counting from the install day. Weeks start on the first day of the week set in Windows. If your data plan does not start on the 1st, set `$MonthStartDay` at the top of `dashboard_server.ps1` and run `install.ps1` again.

**Priority mode** gets the most out of this PC's Wi-Fi, for uploads and downloads. When you switch it on:

- all of this PC's traffic is tagged for Wi-Fi's faster "video" queue (QoS, DSCP 34). Uploads go out first, and so do the small replies that keep downloads flowing.
- **Throughput Booster** is turned on (Intel Wi-Fi cards): the card sends in bursts and holds the air longer than other devices.
- antenna power saving (MIMO power save) is turned off, so all antennas stay awake.
- Windows Update and Store downloads are held to 10% of the bandwidth while they run in the background.

Wi-Fi drops for about 10 seconds when you switch it, because the card restarts with the new settings. The old settings are saved in `priority_backup.json` and put back when you switch it off. Priority mode stays on after a restart until you switch it off.

The router still decides how it shares the internet between devices, and nothing on the PC can take that over. To guarantee this PC a bigger share, give it high priority in the router's QoS or device priority settings.

The page only works on this PC. Other devices on the network cannot open it.

## Watchdog

Once a minute it checks the connection: the router, the internet, and now and then a small download.

**When the connection stays bad** (3 bad checks in a row), it fixes things by itself, one gentle step at a time. It checks after each step and stops at the first one that works:

1. Clear the DNS cache
2. Renew the IP address
3. Reconnect to the Wi-Fi network

**When short drops keep coming back** (4 bad checks within an hour, even with good checks in between), it reconnects to the Wi-Fi network straight away. Clearing DNS and renewing the IP cannot help a link that keeps dropping. If the drops return within the hour, it waits longer before the next try: 20, then 40, then 60 minutes.

**When Wi-Fi is on but not connected** for 3 checks, it reconnects to the network it was last on.

**It does nothing when:**

- Wi-Fi is switched off (Wi-Fi button or airplane mode) or the Wi-Fi card is disabled. To stay offline, switch Wi-Fi off; if you only disconnect, the watchdog connects again after 3 minutes.
- the PC is busy downloading (the link works, it is just in use), unless half or more of the pings to the router are lost
- the last automatic fix was less than 10 minutes ago (longer if the fixes are not helping)

**It does not restart the Wi-Fi card by itself.** That stays a button on the dashboard (**Restart Wi-Fi**, or the last step of **Fix slow internet**).

### Settings

The settings are at the top of `wifi_watchdog.ps1`. After changing them, run `install.ps1` again so they take effect.

| Setting | Default | What it does |
| --- | --- | --- |
| `$AutoRestart` | `$false` | `$true` also restarts the Wi-Fi card automatically, as the last step |
| `$IntervalSec` | `60` | seconds between checks |
| `$BadChecksToFix` | `3` | bad checks in a row before the automatic fix runs |
| `$DropChecksToFix` | `4` | bad checks within `$DropWindowMin` that count as repeated drops; `0` turns this off |
| `$DropWindowMin` | `60` | the window, in minutes, for repeated drops |
| `$CooldownMin` | `10` | shortest time between two automatic fixes, in minutes |
| `$MaxCooldownMin` | `60` | the wait grows up to this when the fixes are not helping |

## What it cannot do

Software cannot make a weak Wi-Fi card strong. If the log shows automatic fixes many times a day, update the Wi-Fi driver from the PC or card maker. If it is already up to date, the lasting fix is a USB Wi-Fi adapter or a network cable.

## Data use

The watchdog's small download check uses about 29 MB a day. A speed test from the dashboard downloads up to 20 MB each time.

## Files

| File | What it is |
| --- | --- |
| `install.ps1` | adds both parts to startup and starts them (asks for administrator rights) |
| `uninstall.ps1` | stops both parts and removes them from startup |
| `wifi_watchdog.ps1` | the watchdog; settings are at the top |
| `dashboard_server.ps1` | measures the connection and serves the dashboard |
| `dashboard.html` | the dashboard page |
| `Internet Fix.exe` | opens the dashboard in its own window; the desktop icon points to it |
| `launcher.cs` | source code of `Internet Fix.exe` |
| `build_launcher.ps1` | redraws the icon and rebuilds `Internet Fix.exe` from `launcher.cs` |
| `internet_fix.ico` | the icon |
| `open_dashboard.cmd` | opens the dashboard in a normal browser tab |

These files are created while the tools run and are not part of the repository:

| File | What it holds |
| --- | --- |
| `watchdog.log` | what the watchdog and the Fix buttons did, with times |
| `dashboard_server.log` | dashboard start-up messages and errors |
| `data_usage.json` | data used per day, for the **Data used** totals |
| `priority_backup.json` | the settings from before **Priority mode** was switched on; only there while it is on |
| `install_result.txt` | whether the last install worked |
