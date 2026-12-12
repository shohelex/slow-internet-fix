# Wi-Fi watchdog
# Checks the connection once a minute. When it stays bad for several checks in a row,
# it tries gentle fixes by itself, one at a time, and checks after each:
#   1. clear the DNS cache   2. renew the IP address   3. reconnect to the Wi-Fi network
# It also catches short drops that keep coming back (many bad checks within an hour, even
# with good checks in between) and Wi-Fi that stays disconnected while it is switched on:
# then it reconnects to the Wi-Fi network straight away. (Clearing DNS and renewing the IP
# cannot help a link that keeps dropping or is gone, so it skips them.)
# It does NOT restart the Wi-Fi card by itself; that stays a manual button on the
# dashboard. Set $AutoRestart to $true below to allow it as an automatic last step.
# Needs administrator rights for some steps; install.ps1 sets that up.

param(
    [string]$AdapterName    = 'Wi-Fi',
    [bool]$AutoRestart      = $false, # $true = also restart the Wi-Fi card automatically, as the last step
    [int]$IntervalSec       = 60,     # time between checks
    [int]$BadChecksToFix    = 3,      # bad checks in a row before the automatic fix runs
    [int]$DropChecksToFix   = 4,      # ...or this many bad checks, in a row or not,
    [int]$DropWindowMin     = 60,     #    within this many minutes (repeated short drops); 0 above = off
    [int]$CooldownMin       = 10,     # shortest time between two automatic fixes
    [int]$MaxCooldownMin    = 60,     # cooldown grows to this when the fixes do not help
    [int]$ProbeEveryChecks  = 5,      # small download probe every N checks while healthy
    [int]$StatusEveryChecks = 30,     # write an "ok" line to the log every N checks
    [int]$ProbeBytes        = 100000, # size of the download probe (about 29 MB a day)
    [int]$SlowBytesPerSec   = 20000,  # probe slower than this counts as bad
    [int]$BusyBytesPerSec   = 1000000,# adapter receiving more than this = busy, not broken
    [switch]$TestFixNow               # run the automatic fix once right now, then exit (for testing)
)

$ErrorActionPreference = 'Continue'
$LogFile = Join-Path $PSScriptRoot 'watchdog.log'

# Only one copy at a time (the test run is allowed alongside).
if (-not $TestFixNow) {
    $created = $false
    $mutex = New-Object System.Threading.Mutex($true, 'Global\WifiWatchdog_internet_fix', [ref]$created)
    if (-not $created) { exit 0 }
}

function Write-Log([string]$Text) {
    try {
        if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 1MB)) {
            Move-Item $LogFile ($LogFile + '.old') -Force
        }
        Add-Content -Path $LogFile -Value ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text) -Encoding UTF8
    } catch { }
}

# Returns loss (0-100) and median reply time in ms for a list of addresses.
function Test-Ping([string[]]$Addresses, [int]$CountEach, [int]$TimeoutMs) {
    $ping = New-Object System.Net.NetworkInformation.Ping
    $times = @(); $sent = 0
    foreach ($a in $Addresses) {
        for ($i = 0; $i -lt $CountEach; $i++) {
            $sent++
            try {
                $r = $ping.Send($a, $TimeoutMs)
                if ($r.Status -eq 'Success') { $times += [int]$r.RoundtripTime }
            } catch { }
            Start-Sleep -Milliseconds 200
        }
    }
    $ping.Dispose()
    $median = -1
    if ($times.Count -gt 0) { $median = ($times | Sort-Object)[[int][Math]::Floor($times.Count / 2)] }
    [pscustomobject]@{
        Loss   = [int](100 * ($sent - $times.Count) / $sent)
        Median = $median
    }
}

# Small download; returns bytes per second, or 0 when it fails.
function Test-Download {
    try {
        $out = & curl.exe -s -o NUL --max-time 10 -w '%{speed_download}' "https://speed.cloudflare.com/__down?bytes=$ProbeBytes" 2>$null
        if ($LASTEXITCODE -ne 0) { return 0 }
        return [int][double]$out
    } catch { return 0 }
}

function Get-Gateway {
    try {
        $idx = (Get-NetAdapter -Name $AdapterName -ErrorAction Stop).ifIndex
        (Get-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
            Sort-Object RouteMetric | Select-Object -First 1).NextHop
    } catch { $null }
}

function Wait-Gateway {
    $waited = 0
    while ($waited -lt 40 -and -not (Get-Gateway)) { Start-Sleep -Seconds 2; $waited += 2 }
}

function Get-RxBytes {
    try { (Get-NetAdapterStatistics -Name $AdapterName -ErrorAction Stop).ReceivedBytes } catch { $null }
}

# Wi-Fi state from netsh: the saved network (profile) in use, and whether Wi-Fi is
# switched off (Wi-Fi button or airplane mode), which shows as "Software Off" or "Hardware Off".
function Get-WifiInfo {
    $i = @{ Profile = ''; Ssid = ''; RadioOff = $false }
    foreach ($line in (netsh wlan show interfaces)) {
        if ($line -match '^\s+Profile\s+:\s+(.+)$') { $i.Profile = $Matches[1].Trim() }
        elseif ($line -match '^\s+SSID\s+:\s+(.+)$') { $i.Ssid = $Matches[1].Trim() }
        if ($line -match '(Hardware|Software) Off') { $i.RadioOff = $true }
    }
    if (-not $i.Profile) { $i.Profile = $i.Ssid }
    return $i
}
$script:LastProfile = ''   # the network last connected to, to reconnect to it after a drop

# One full check. Returns an object with Bad (true/false) and a text summary.
function Test-Link([bool]$WithDownload) {
    $gw = Get-Gateway
    if (-not $gw) { return [pscustomobject]@{ Connected = $false; Bad = $true; Speed = -1; GwLoss = 100; Text = 'not connected, although Wi-Fi is on | BAD: not connected' } }

    $g = Test-Ping @($gw) 6 1000
    $n = Test-Ping @('1.1.1.1', '8.8.8.8') 3 1500
    $speed = -1
    if ($WithDownload) { $speed = Test-Download }

    $reasons = @()
    if ($g.Loss -ge 34 -or $g.Median -gt 150) { $reasons += 'router' }
    if ($n.Loss -ge 50 -or $n.Median -gt 400) { $reasons += 'internet' }
    if ($WithDownload -and $speed -lt $SlowBytesPerSec) { $reasons += 'download' }

    $text = "router loss $($g.Loss)% median $($g.Median) ms | internet loss $($n.Loss)% median $($n.Median) ms"
    if ($WithDownload) { $text += " | download $([int]($speed / 1024)) KB/s" }
    if ($reasons.Count) { $text += " | BAD: $($reasons -join ', ')" }

    [pscustomobject]@{ Connected = $true; Bad = ($reasons.Count -gt 0); Speed = $speed; GwLoss = $g.Loss; Text = $text }
}

# The automatic fix: gentle steps in order, checking after each. Returns $true when the
# connection is good afterwards. $Force runs the first step even when the link is fine.
# $Kind 'repeated drops' or 'not connected': clearing DNS and renewing the IP cannot help
# a link that keeps dropping or is gone, so start at the reconnect. After repeated drops,
# one good check proves little, so the log says it is still watching.
function Invoke-AutoFix([bool]$Force, [string]$Kind = '') {
    $steps = @()
    if (-not $Kind) {
        $steps += @{ Name = 'clear DNS cache'; Run = { Clear-DnsClientCache -ErrorAction Stop } }
        $steps += @{ Name = 'renew IP address'; Run = {
                & ipconfig /release $AdapterName | Out-Null
                & ipconfig /renew $AdapterName | Out-Null
                Wait-Gateway } }
    }
    $steps += @(
        @{ Name = 'reconnect to the Wi-Fi network'; Run = {
                $net = (Get-WifiInfo).Profile
                if (-not $net) { $net = $script:LastProfile }
                if (-not $net) { throw 'the network name is not known' }
                & netsh wlan disconnect interface="$AdapterName" | Out-Null
                Start-Sleep -Seconds 3
                & netsh wlan connect name="$net" interface="$AdapterName" | Out-Null
                Wait-Gateway } }
    )
    if ($AutoRestart) {
        $steps += @{ Name = 'restart the Wi-Fi card'; Run = {
                Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop
                Wait-Gateway } }
    }

    $for = ''; if ($Kind) { $for = " for $Kind" }
    Write-Log "auto-fix started$for ($($steps.Count) steps available)"
    for ($i = 0; $i -lt $steps.Count; $i++) {
        $step = $steps[$i]
        try { & $step.Run } catch { Write-Log "auto-fix step $($i + 1), $($step.Name): could not run ($($_.Exception.Message))"; continue }
        Start-Sleep -Seconds 6
        $after = Test-Link $true
        if ($after.Connected -and -not $after.Bad) {
            if ($Kind -eq 'repeated drops') {
                Write-Log "auto-fix helped for now at step $($i + 1), $($step.Name): $($after.Text). Watching whether the drops stop."
            } else {
                Write-Log "auto-fix helped at step $($i + 1), $($step.Name): $($after.Text)"
            }
            return $true
        }
        Write-Log "auto-fix step $($i + 1), $($step.Name), not enough: $($after.Text)"
    }
    $hint = 'Use Restart Wi-Fi on the dashboard; if that fails too, restart the router.'
    if ($AutoRestart) { $hint = 'Restart the router.' }
    Write-Log "auto-fix did not help. $hint"
    return $false
}

if ($TestFixNow) {
    Write-Log 'test run of the automatic fix'
    [void](Invoke-AutoFix $true)
    exit 0
}

Write-Log "watchdog started (adapter '$AdapterName', check every $IntervalSec s, automatic Wi-Fi card restart: $AutoRestart)"

$badCount  = 0
$checkNo   = 0
$cooldown  = $CooldownMin
$lastFix   = [datetime]::MinValue
$badTimes  = New-Object 'System.Collections.Generic.List[datetime]'
$dropsNoted = $false
$lastRx    = Get-RxBytes
$lastTime  = Get-Date

while ($true) {
    Start-Sleep -Seconds $IntervalSec
    $checkNo++

    try {
        # Leave things alone when the Wi-Fi card is disabled or Wi-Fi is switched off
        # (Wi-Fi button or airplane mode). Not connected while Wi-Fi is on is a drop, and counts.
        $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
        if (-not $adapter -or $adapter.Status -in 'Disabled', 'Not Present') { $badCount = 0; $lastRx = $null; continue }
        $wifi = Get-WifiInfo
        if ($wifi.RadioOff) { $badCount = 0; $lastRx = $null; continue }
        if ($wifi.Profile) { $script:LastProfile = $wifi.Profile }

        # How much the PC itself received since the last check.
        $rx = Get-RxBytes; $now = Get-Date; $rate = 0
        if ($rx -and $lastRx -and $rx -ge $lastRx) { $rate = ($rx - $lastRx) / [Math]::Max(1, ($now - $lastTime).TotalSeconds) }
        $lastRx = $rx; $lastTime = $now

        # Probe with a download when something already looks wrong, otherwise only now and then.
        $withDownload = ($badCount -gt 0) -or ($checkNo % $ProbeEveryChecks -eq 0)
        $result = Test-Link $withDownload

        if ($result.Bad -and $result.Connected -and $result.GwLoss -lt 50 -and $rate -gt $BusyBytesPerSec) {
            # Data is flowing fast, so the link works; the PC is just busy downloading.
            # (Not when half the pings to the router are lost: then the link itself is failing.)
            Write-Log "$($result.Text) | ignored, PC is receiving $([int]($rate / 1024)) KB/s"
            $badCount = 0
            continue
        }

        if (-not $result.Bad) {
            if ($badCount -gt 0) { Write-Log "recovered by itself: $($result.Text)" }
            elseif ($withDownload -and ($checkNo % $StatusEveryChecks -eq 0)) { Write-Log "ok: $($result.Text)" }
            $badCount = 0
            continue
        }

        $badCount++
        # Remember when bad checks happened, to catch short drops that keep coming back.
        $badTimes.Add($now)
        $badTimes.RemoveAll({ param($t) ($now - $t).TotalMinutes -gt $DropWindowMin }) | Out-Null
        $text = "bad check $badCount of $BadChecksToFix : $($result.Text)"
        if ($DropChecksToFix -gt 0 -and $badTimes.Count -gt 1) { $text += " | $($badTimes.Count) bad checks in the last $DropWindowMin min" }
        Write-Log $text

        $repeated = $false
        if ($badCount -lt $BadChecksToFix) {
            if ($DropChecksToFix -le 0 -or $DropWindowMin -le 0 -or $badTimes.Count -lt $DropChecksToFix) { continue }
            $repeated = $true
        }

        $sinceFix = ((Get-Date) - $lastFix).TotalMinutes
        if ($sinceFix -lt $cooldown) {
            if (-not $repeated) {
                Write-Log ("still bad, but the last automatic fix was {0:N0} min ago (waiting {1} min between fixes)" -f $sinceFix, $cooldown)
                $badCount = $BadChecksToFix - 1
            } elseif (-not $dropsNoted) {
                Write-Log ("repeated drops, but the last automatic fix was {0:N0} min ago (waiting {1} min between fixes)" -f $sinceFix, $cooldown)
                $dropsNoted = $true
            }
            continue
        }

        if (-not $result.Connected) {
            $helped = Invoke-AutoFix $false 'not connected'
            if ($helped) { $cooldown = $CooldownMin }
            else {
                $cooldown = [Math]::Min($MaxCooldownMin, $cooldown * 2)
                Write-Log "next automatic fix no sooner than $cooldown min"
            }
        } elseif ($repeated) {
            Write-Log "repeated drops: $($badTimes.Count) bad checks in the last $DropWindowMin min"
            [void](Invoke-AutoFix $false 'repeated drops')
            # One good check after a reconnect proves little. If the drops are back within
            # the hour, the reconnect is not enough, so wait longer before the next one.
            if ($sinceFix -lt $MaxCooldownMin) {
                $cooldown = [Math]::Min($MaxCooldownMin, $cooldown * 2)
                Write-Log ("the drops came back {0:N0} min after the last automatic fix; next automatic fix no sooner than {1} min" -f $sinceFix, $cooldown)
            } else { $cooldown = $CooldownMin }
        } else {
            $helped = Invoke-AutoFix $false
            if ($helped) { $cooldown = $CooldownMin }
            else {
                $cooldown = [Math]::Min($MaxCooldownMin, $cooldown * 2)
                Write-Log "next automatic fix no sooner than $cooldown min"
            }
        }
        $lastFix = Get-Date
        $badCount = 0
        $badTimes.Clear()
        $dropsNoted = $false
        $lastRx = Get-RxBytes; $lastTime = Get-Date
    } catch {
        Write-Log "error: $($_.Exception.Message)"
    }
}
