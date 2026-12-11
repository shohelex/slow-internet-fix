Internet Fix
============

Two small programs that start by themselves when you sign in to Windows and run hidden.

1. Dashboard  (http://localhost:8765/)
--------------------------------------
Open it with the "Internet Fix" icon on the desktop. It opens in its own window, and
starts the background parts first if they are not running.

It refreshes every 2 seconds and shows:
  - reply time to the router and to the internet, with lost pings marked
  - how much this PC is downloading and uploading
  - Wi-Fi signal, band, channel and link speed
  - a list of problems it has detected, each with a Fix button where a fix exists
  - tools: Fix slow internet, Restart Wi-Fi, Clear DNS cache, Renew IP address, Run speed test

"Fix slow internet" works step by step and checks the internet after each step: clear the
DNS cache, renew the IP address, reconnect to the Wi-Fi network, and only as the last step
restart the Wi-Fi card. It stops as soon as the internet is fine. If all four fail, the
router or the provider is the cause.
  - what was done from the page, and the watchdog's log

Problems it detects: Wi-Fi not connected, unstable link to the router, slow internet
beyond the router, slow downloads, slow name lookups (DNS), being on the 2.4 GHz band
when 5 GHz is in range, weak signal, this PC using the connection heavily, and the
watchdog not running.

The page only works on this PC. Other devices on the network cannot open it.

2. Watchdog (automatic fix)
---------------------------
Once a minute it checks the connection (router, internet, and now and then a small
download). If three checks in a row are bad, it fixes by itself, one gentle step at a
time, checking after each and stopping at the first one that works:
  1. clear the DNS cache
  2. renew the IP address
  3. reconnect to the Wi-Fi network

It also catches short drops that keep coming back: if 4 checks within 15 minutes are
bad, even with good checks in between, it reconnects to the Wi-Fi network straight away
(clearing DNS and renewing the IP cannot help a link that keeps dropping). If the drops
come back within the hour, it waits longer before the next try: 20, then 40, then 60
minutes. The numbers are $DropChecksToFix and $DropWindowMin at the top of
wifi_watchdog.ps1; set $DropChecksToFix to 0 to turn this off.

It does NOT restart the Wi-Fi card by itself. That stays a button on the dashboard
(Restart Wi-Fi, or the last step of Fix slow internet). To allow it automatically as a
fourth step, set $AutoRestart to $true at the top of wifi_watchdog.ps1 and run
install.ps1 again.

It does nothing when:
  - Wi-Fi is switched off or not connected
  - the PC is busy downloading (the link works, it is just in use)
  - the last automatic fix was under 10 minutes ago (longer if the fixes are not helping)

What neither can do
-------------------
They cannot make a weak Wi-Fi card strong. If the log shows automatic fixes many times a day,
the card is the real problem. Its driver is already the last one Intel released, so the
lasting fix is a USB Wi-Fi adapter or a network cable.

Files
-----
dashboard_server.ps1   measures the connection and serves the page
dashboard.html         the page
wifi_watchdog.ps1      the watchdog; settings are at the top of the file
install.ps1            adds both to startup and starts them (asks for administrator rights)
uninstall.ps1          stops both and removes them from startup
Internet Fix.exe       opens the dashboard in its own window; the desktop icon points to it
internet_fix.ico       the icon picture
build_launcher.ps1     redraws the icon and rebuilds Internet Fix.exe (launcher.cs is its source)
open_dashboard.cmd     opens the page in a normal browser tab
watchdog.log           what the watchdog and the Fix buttons did, with times
dashboard_server.log   dashboard start-up messages and errors

Data use: the watchdog's small download check uses about 29 MB a day. A speed test
from the page downloads up to 20 MB each time.

After changing a .ps1 file, run install.ps1 again so the change takes effect.
