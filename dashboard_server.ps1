# Internet Fix dashboard server
# Measures the connection every 2 seconds, works out what is wrong, and serves a live
# page at http://localhost:8765/ with buttons that apply fixes.
# Listens on this PC only (127.0.0.1). Needs administrator rights for the fixes;
# install.ps1 sets that up.

param(
    [string]$AdapterName = 'Wi-Fi',
    [int]$Port = 8765,
    [int]$MonthStartDay = 1   # day of the month your data plan starts (1-28), for "This month"
)

$ErrorActionPreference = 'Continue'
$Root      = $PSScriptRoot
$LogFile   = Join-Path $Root 'watchdog.log'
$ServerLog = Join-Path $Root 'dashboard_server.log'
$HtmlFile  = Join-Path $Root 'dashboard.html'
$UsageFile = Join-Path $Root 'data_usage.json'
$PriorityFile = Join-Path $Root 'priority_backup.json'   # exists while priority mode is on

function Write-ServerLog([string]$Text) {
    try { Add-Content -Path $ServerLog -Value ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text) -Encoding UTF8 } catch { }
}

# Only one copy at a time.
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Global\InternetFixDashboard', [ref]$created)
if (-not $created) { exit 0 }

# State shared between the measuring thread, the fix thread and the web server.
$S = [hashtable]::Synchronized(@{})
$S.json   = '{"starting":true}'
$S.action = @{ name = ''; status = 'idle'; ok = $true; message = '' }
$S.events = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$S.speed  = $null
$S.ssid   = ''
$Token = [guid]::NewGuid().ToString('N')

# ---------------------------------------------------------------- measuring thread
$SamplerScript = @'
$ping = New-Object System.Net.NetworkInformation.Ping
function P($addr, $timeout) {
    try {
        $r = $ping.Send($addr, $timeout)
        if ($r.Status -eq 'Success') { return [int][Math]::Max([long]1, [long]$r.RoundtripTime) }
    } catch { }
    return $null
}
function Stats($list, $n) {
    $from = [Math]::Max(0, $list.Count - $n)
    $vals = @(); $lost = 0; $total = 0
    for ($i = $from; $i -lt $list.Count; $i++) {
        $total++
        if ($null -eq $list[$i]) { $lost++ } else { $vals += [int]$list[$i] }
    }
    $median = $null
    if ($vals.Count -gt 0) { $median = ($vals | Sort-Object)[[int][Math]::Floor($vals.Count / 2)] }
    $loss = 0
    if ($total -gt 0) { $loss = [int](100 * $lost / $total) }
    $last = $null
    if ($list.Count -gt 0) { $last = $list[$list.Count - 1] }
    return @{ loss = $loss; median = $median; last = $last; count = $total }
}
function Avg($list, $n) {
    $from = [Math]::Max(0, $list.Count - $n); $sum = 0.0; $c = 0
    for ($i = $from; $i -lt $list.Count; $i++) { $sum += [double]$list[$i]; $c++ }
    if ($c -eq 0) { return 0 }
    return [Math]::Round($sum / $c, 2)
}

$MaxPoints = 300
$tL = New-Object System.Collections.ArrayList
$gwL = New-Object System.Collections.ArrayList
$netL = New-Object System.Collections.ArrayList
$downL = New-Object System.Collections.ArrayList
$upL = New-Object System.Collections.ArrayList

$wifi = @{ state = ''; ssid = ''; band = ''; channel = ''; radio = ''; rate = ''; signal = $null }
$has5 = $false
$dnsMs = $null; $dnsPrev = $null
$wd = @{ state = 'Unknown'; restartsToday = 0; log = @(); bad = '' }
$dnsNames = @('example.com', 'wikipedia.org', 'microsoft.com', 'cloudflare.com', 'github.com', 'bing.com', 'apple.com', 'mozilla.org')
$inetHosts = @('1.1.1.1', '8.8.8.8')
$lastRx = $null; $lastTx = $null; $lastAt = $null
$tick = 0
try { Resolve-DnsName 'example.com' -Type A -DnsOnly -ErrorAction SilentlyContinue | Out-Null } catch { }

# --- data used: totals per day, kept in data_usage.json so they survive restarts.
# Windows keeps a byte counter for each network card from the moment it starts. Each
# reading adds what the counters grew since the last one. The last readings are saved
# too, so a dashboard restart picks up where it left off. Only physical cards count
# (Wi-Fi and cable); virtual ones (VPN, VMware, WSL) carry the same traffic again.
$Inv = [Globalization.CultureInfo]::InvariantCulture
function Get-SignInTime {
    try {
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name.Split('\')[-1]
        $t = Get-CimInstance Win32_LogonSession -Filter 'LogonType=2 OR LogonType=10 OR LogonType=11' -ErrorAction Stop |
            Where-Object { (Get-CimAssociatedInstance -InputObject $_ -ResultClassName Win32_Account -ErrorAction SilentlyContinue).Name -contains $me } |
            ForEach-Object { $_.StartTime } | Sort-Object -Descending | Select-Object -First 1
        if ($t) { return [datetime]$t }
    } catch { }
    try {
        $e = Get-Process explorer -ErrorAction Stop | Where-Object { $_.SessionId -eq (Get-Process -Id $PID).SessionId } | Sort-Object StartTime | Select-Object -First 1
        if ($e) { return $e.StartTime }
    } catch { }
    return Get-Date
}
function Save-Usage {
    try {
        $cut = (Get-Date).AddDays(-400).ToString('yyyy-MM-dd')
        foreach ($k in @($usage.days.Keys)) { if ($k -lt $cut) { $usage.days.Remove($k) } }
        $tmp = "$UsageFile.tmp"
        [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $usage -Depth 4 -Compress))
        Move-Item -LiteralPath $tmp -Destination $UsageFile -Force
    } catch { }
}
function Sum-Usage([datetime]$From) {
    $k0 = $From.ToString('yyyy-MM-dd'); $rx = [long]0; $tx = [long]0
    foreach ($k in $usage.days.Keys) { if ($k -ge $k0) { $rx += $usage.days[$k].rx; $tx += $usage.days[$k].tx } }
    return @{ rx = $rx; tx = $tx }
}

$bootTime = $null
try { $bootTime = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime } catch { }
$bootKey = ''; if ($bootTime) { $bootKey = $bootTime.ToString('s') }
$signIn = Get-SignInTime
$usage = @{ started = (Get-Date).ToString('yyyy-MM-dd'); boot = $bootKey; counters = @{}; days = @{}
            session = @{ key = $signIn.ToString('s'); rx = [long]0; tx = [long]0 } }
$usageFirstRun = $true
try {
    if (Test-Path $UsageFile) {
        $j = Get-Content $UsageFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $usageFirstRun = $false
        if ($j.started) { $usage.started = [string]$j.started }
        if ($j.days) { foreach ($p in $j.days.PSObject.Properties) { $usage.days[$p.Name] = @{ rx = [long]$p.Value.rx; tx = [long]$p.Value.tx } } }
        # The counters start again from zero when Windows starts, so old readings only
        # count when Windows has not restarted since.
        if ($j.counters -and [string]$j.boot -eq $bootKey) {
            foreach ($p in $j.counters.PSObject.Properties) { $usage.counters[$p.Name] = @{ rx = [long]$p.Value.rx; tx = [long]$p.Value.tx } }
        }
        if ($j.session -and [string]$j.session.key -eq $usage.session.key) {
            $usage.session.rx = [long]$j.session.rx; $usage.session.tx = [long]$j.session.tx
        }
    }
} catch { }
$cardNames = @()
$useObj = $null

while ($true) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        # --- adapter, gateway, traffic
        $ni = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object { $_.Name -eq $AdapterName } | Select-Object -First 1
        $adapterFound = [bool]$ni
        $gateway = $null; $down = 0; $up = 0
        if ($ni -and $ni.OperationalStatus -eq 'Up') {
            $g = $ni.GetIPProperties().GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
            if ($g) { $gateway = $g.Address.ToString() }
            $st = $ni.GetIPStatistics(); $now = Get-Date
            if ($null -ne $lastRx -and $st.BytesReceived -ge $lastRx) {
                $sec = [Math]::Max(0.5, ($now - $lastAt).TotalSeconds)
                $down = [Math]::Round((($st.BytesReceived - $lastRx) * 8 / $sec) / 1e6, 2)
                $up = [Math]::Round((($st.BytesSent - $lastTx) * 8 / $sec) / 1e6, 2)
            }
            $lastRx = $st.BytesReceived; $lastTx = $st.BytesSent; $lastAt = $now
        } else { $lastRx = $null }
        $connected = [bool]$gateway

        # --- data used, every 10 s; saved every 30 s
        # Windows' own 64-bit counters (the .NET ones can wrap at 4 GB on older systems).
        try {
            $uNow = Get-Date
            if ($tick % 5 -eq 0) {
                $dayKey = $uNow.ToString('yyyy-MM-dd')
                $ids = @{}
                foreach ($ad in @(Get-NetAdapter -Physical -ErrorAction Stop)) { $ids[[string]$ad.Name] = ([string]$ad.InterfaceGuid).ToLower() }
                $cardNames = @($ids.Keys | Sort-Object)
                $stats = @()
                if ($ids.Count) { $stats = @(Get-NetAdapterStatistics -Name $cardNames -ErrorAction SilentlyContinue) }
                foreach ($as in $stats) {
                    $id = $ids[[string]$as.Name]
                    if (-not $id) { continue }
                    $rx = [long]$as.ReceivedBytes; $tx = [long]$as.SentBytes
                    $prev = $usage.counters[$id]
                    if ($prev -and $rx -ge $prev.rx -and $tx -ge $prev.tx) { $dRx = $rx - $prev.rx; $dTx = $tx - $prev.tx }
                    elseif ($prev -or -not $usageFirstRun -or ($bootTime -and $bootTime.Date -eq $uNow.Date)) {
                        # The counter started again (Windows or the card restarted): all of it is new.
                        # On the very first run, the counters are only counted when Windows started today.
                        $dRx = $rx; $dTx = $tx
                    } else { $dRx = 0; $dTx = 0 }
                    $usage.counters[$id] = @{ rx = $rx; tx = $tx }
                    if ($dRx -or $dTx) {
                        if (-not $usage.days.ContainsKey($dayKey)) { $usage.days[$dayKey] = @{ rx = [long]0; tx = [long]0 } }
                        $usage.days[$dayKey].rx += $dRx; $usage.days[$dayKey].tx += $dTx
                        $usage.session.rx += $dRx; $usage.session.tx += $dTx
                    }
                }
                $usageFirstRun = $false
            }
            if ($tick % 15 -eq 0) { Save-Usage }

            $today = $uNow.Date
            $fdw = [int][Globalization.CultureInfo]::CurrentCulture.DateTimeFormat.FirstDayOfWeek
            $weekStart = $today.AddDays(-((7 + [int]$today.DayOfWeek - $fdw) % 7))
            $monthStart = New-Object DateTime $today.Year, $today.Month, $MonthStartDay
            if ($today.Day -lt $MonthStartDay) { $monthStart = $monthStart.AddMonths(-1) }
            $uWeek = Sum-Usage $weekStart; $uWeek.since = $weekStart.ToString('ddd d MMM', $Inv)
            $uMonth = Sum-Usage $monthStart; $uMonth.since = $monthStart.ToString('d MMM', $Inv)
            $sessSince = $signIn.ToString('HH:mm', $Inv)
            if ($signIn.Date -ne $today) { $sessSince = $signIn.ToString('ddd d MMM, HH:mm', $Inv) }
            $useObj = @{
                session = @{ rx = $usage.session.rx; tx = $usage.session.tx; since = $sessSince }
                today = (Sum-Usage $today); week = $uWeek; month = $uMonth
                started = ([datetime]::ParseExact($usage.started, 'yyyy-MM-dd', $Inv)).ToString('d MMM yyyy', $Inv)
                startedAfterMonth = ($usage.started -gt $monthStart.ToString('yyyy-MM-dd'))
                cards = $cardNames
            }
        } catch { $S.usageError = "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" }

        # --- pings
        $gwMs = $null; $netMs = $null
        if ($connected) {
            $gwMs = P $gateway 900
            $netMs = P $inetHosts[$tick % 2] 900
        }
        [void]$tL.Add([long]([DateTimeOffset]::Now.ToUnixTimeMilliseconds()))
        [void]$gwL.Add($gwMs); [void]$netL.Add($netMs); [void]$downL.Add($down); [void]$upL.Add($up)
        foreach ($l in @($tL, $gwL, $netL, $downL, $upL)) { while ($l.Count -gt $MaxPoints) { $l.RemoveAt(0) } }

        # --- Wi-Fi details, every 10 s
        if ($tick % 5 -eq 0) {
            $w = @{ state = ''; ssid = ''; band = ''; channel = ''; radio = ''; rate = ''; signal = $null }
            foreach ($line in (netsh wlan show interfaces)) {
                if ($line -match '^\s+State\s+:\s+(.+)$') { $w.state = $Matches[1].Trim() }
                elseif ($line -match '^\s+SSID\s+:\s+(.*)$') { $w.ssid = $Matches[1].Trim() }
                elseif ($line -match '^\s+Band\s+:\s+(.+)$') { $w.band = $Matches[1].Trim() }
                elseif ($line -match '^\s+Channel\s+:\s+(\d+)') { $w.channel = $Matches[1] }
                elseif ($line -match '^\s+Radio type\s+:\s+(.+)$') { $w.radio = $Matches[1].Trim() }
                elseif ($line -match '^\s+Receive rate \(Mbps\)\s+:\s+([\d.]+)') { $w.rate = $Matches[1] }
                elseif ($line -match '^\s+Signal\s+:\s+(\d+)%') { $w.signal = [int]$Matches[1] }
            }
            if (-not $w.band -and $w.channel) { if ([int]$w.channel -gt 14) { $w.band = '5 GHz' } else { $w.band = '2.4 GHz' } }
            $wifi = $w
            if ($w.ssid) { $S.ssid = $w.ssid }
        }

        # --- is a 5 GHz signal of the same network in range? every 60 s, only when on 2.4 GHz
        if ($tick % 30 -eq 2) {
            $has5 = $false
            if ($wifi.band -like '2.4*' -and $wifi.ssid) {
                $cur = ''
                foreach ($line in (netsh wlan show networks mode=bssid)) {
                    if ($line -match '^SSID \d+ : (.*)$') { $cur = $Matches[1].Trim() }
                    elseif ($cur -eq $wifi.ssid) {
                        if ($line -match 'Band\s+:\s+5 GHz') { $has5 = $true }
                        elseif ($line -match 'Channel\s+:\s+(\d+)' -and [int]$Matches[1] -gt 14) { $has5 = $true }
                    }
                }
            }
        }

        # --- DNS lookup time, every 30 s
        if ($connected -and $tick % 15 -eq 3) {
            $dnsPrev = $dnsMs
            $name = $dnsNames[[int]($tick / 15) % $dnsNames.Count]
            $t = [System.Diagnostics.Stopwatch]::StartNew()
            try { Resolve-DnsName $name -Type A -DnsOnly -ErrorAction Stop | Out-Null; $dnsMs = [int]$t.ElapsedMilliseconds }
            catch { $dnsMs = -1 }
        }

        # --- watchdog state and log, every 30 s
        if ($tick % 15 -eq 1) {
            $n = @{ state = 'NotInstalled'; restartsToday = 0; log = @(); bad = '' }
            try {
                $task = Get-ScheduledTask -TaskName 'WifiWatchdog' -ErrorAction SilentlyContinue
                if ($task) { $n.state = [string]$task.State }
            } catch { $n.state = 'Unknown' }
            if (Test-Path $LogFile) {
                $today = Get-Date -Format 'yyyy-MM-dd'
                $n.restartsToday = @(Select-String -Path $LogFile -Pattern "^$today .*(auto-fix started|restarting the Wi-Fi adapter)" -ErrorAction SilentlyContinue).Count
                $tail = @(Get-Content $LogFile -Tail 14 -ErrorAction SilentlyContinue | ForEach-Object { $_.ToString() })
                $n.log = $tail
                for ($i = $tail.Count - 1; $i -ge 0; $i--) {
                    if ($tail[$i] -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\s+(bad check|still bad|reset did not help|auto-fix did not help|auto-fix step|next automatic fix|ok:|recovered|reset helped|auto-fix helped)') {
                        if ($Matches[2] -in 'bad check', 'still bad', 'reset did not help', 'auto-fix did not help', 'auto-fix step', 'next automatic fix') {
                            $when = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $null)
                            if (((Get-Date) - $when).TotalMinutes -lt 4) { $n.bad = ($tail[$i] -replace '^\S+ \S+\s+', '') }
                        }
                        break
                    }
                }
            }
            $wd = $n
        }

        # --- work out what is wrong
        $gs = Stats $gwL 15; $ns = Stats $netL 15
        $avgDown = Avg $downL 15
        $problems = New-Object System.Collections.ArrayList
        if (-not $adapterFound) {
            [void]$problems.Add(@{ sev = 'critical'; title = "Wi-Fi adapter '$AdapterName' was not found"; detail = 'Windows does not list the adapter. It may be disabled in Device Manager or unplugged.'; fix = 'enable_wifi'; fixLabel = 'Try to enable it' })
        } elseif (-not $connected) {
            [void]$problems.Add(@{ sev = 'critical'; title = 'Wi-Fi is not connected'; detail = 'The adapter has no connection to a router.'; fix = 'enable_wifi'; fixLabel = 'Reconnect Wi-Fi' })
        } elseif ($gs.count -ge 8) {
            if ($gs.loss -ge 20 -or ($null -ne $gs.median -and $gs.median -gt 100)) {
                $sev = 'serious'; if ($gs.loss -ge 50) { $sev = 'critical' }
                [void]$problems.Add(@{ sev = $sev; title = 'Unstable link between this PC and the router'; detail = "Last 30 s: $($gs.loss)% of pings to the router lost, typical reply $($gs.median) ms (normal is under 10 ms). Restarting the Wi-Fi card usually clears this; Wi-Fi drops for about 10 s."; fix = 'restart_wifi'; fixLabel = 'Restart Wi-Fi' })
            } elseif ($ns.loss -ge 20 -or ($null -ne $ns.median -and $ns.median -gt 300)) {
                [void]$problems.Add(@{ sev = 'serious'; title = 'Internet is slow beyond the router'; detail = "The router answers fine, but the internet does not: $($ns.loss)% of pings lost, typical reply $($ns.median) ms. The fix tries gentle steps first and checks after each one: clear the DNS cache, renew the IP address, reconnect to the Wi-Fi network, and only as the last step restart the Wi-Fi card. It stops as soon as the internet is fine."; fix = 'fix_internet'; fixLabel = 'Fix step by step' })
            }
        }
        if ($connected -and $wd.bad -and $problems.Count -eq 0) {
            [void]$problems.Add(@{ sev = 'serious'; title = 'The watchdog still sees a slow connection'; detail = "Its latest entry: $($wd.bad). The automatic fixes are the gentle ones only (clear DNS cache, renew IP address, reconnect Wi-Fi). Restarting the Wi-Fi card is left to you."; fix = 'restart_wifi'; fixLabel = 'Restart Wi-Fi' })
        }
        if ($connected -and $null -ne $dnsMs -and $null -ne $dnsPrev -and ($dnsMs -lt 0 -or $dnsMs -gt 600) -and ($dnsPrev -lt 0 -or $dnsPrev -gt 600) -and $problems.Count -eq 0) {
            $d = "$dnsMs ms"; if ($dnsMs -lt 0) { $d = 'failed' }
            [void]$problems.Add(@{ sev = 'warning'; title = 'Website names are slow to look up (DNS)'; detail = "Last lookup: $d (normal is under 100 ms). Pages start loading late. Clearing the DNS cache is harmless and sometimes helps."; fix = 'flush_dns'; fixLabel = 'Clear DNS cache' })
        }
        if ($connected -and $wifi.band -like '2.4*' -and $has5) {
            [void]$problems.Add(@{ sev = 'warning'; title = 'Connected on the slower 2.4 GHz band'; detail = 'Your network also has a 5 GHz signal in range, which is faster and less crowded. The fix sets the card to prefer 5 GHz and reconnects.'; fix = 'prefer_5ghz'; fixLabel = 'Switch to 5 GHz' })
        }
        if ($connected -and $null -ne $wifi.signal -and $wifi.signal -lt 50) {
            [void]$problems.Add(@{ sev = 'warning'; title = "Weak Wi-Fi signal ($($wifi.signal)%)"; detail = 'Software cannot fix this. Move the PC or the router closer, or remove obstacles between them.'; fix = ''; fixLabel = '' })
        }
        if ($connected -and $avgDown -gt 5) {
            [void]$problems.Add(@{ sev = 'info'; title = "This PC is downloading at $avgDown Mbps"; detail = 'Something on this PC is using the connection (browser, cloud sync or Windows Update), so other things will feel slower until it finishes.'; fix = ''; fixLabel = '' })
        }
        if ($wd.state -ne 'Running' -and $wd.state -ne 'Unknown') {
            $t = 'The background watchdog is not running'; $fx = 'start_watchdog'; $fl = 'Start watchdog'
            if ($wd.state -eq 'NotInstalled') { $t = 'The background watchdog is not installed'; $fx = ''; $fl = '' }
            [void]$problems.Add(@{ sev = 'warning'; title = $t; detail = 'It applies the gentle fixes automatically when the connection stays bad. Run install.ps1 if it is not installed.'; fix = $fx; fixLabel = $fl })
        }

        $status = 'good'
        foreach ($p in $problems) {
            if ($p.sev -in 'critical', 'serious') { $status = 'bad' }
            elseif ($p.sev -eq 'warning' -and $status -eq 'good') { $status = 'warn' }
        }

        $obj = @{
            time = (Get-Date -Format 'HH:mm:ss'); adapter = $AdapterName; adapterFound = $adapterFound; connected = $connected
            ssid = $wifi.ssid; band = $wifi.band; channel = $wifi.channel; radio = $wifi.radio; rate = $wifi.rate; signal = $wifi.signal
            gateway = $gateway; gw = $gs; net = $ns; dnsMs = $dnsMs; down = $down; up = $up; usage = $useObj
            priority = (Test-Path -LiteralPath $PriorityFile)
            status = $status; problems = @($problems)
            watchdog = @{ state = $wd.state; restartsToday = $wd.restartsToday; log = @($wd.log) }
            hist = @{ t = @($tL); gw = @($gwL); net = @($netL); down = @($downL); up = @($upL) }
        }
        $S.json = ConvertTo-Json -InputObject $obj -Depth 6 -Compress
    } catch {
        $S.samplerError = "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim()))"
    }
    $tick++
    $left = 2000 - [int]$sw.ElapsedMilliseconds
    if ($left -lt 100) { $left = 100 }
    Start-Sleep -Milliseconds $left
}
'@

# ---------------------------------------------------------------- fix thread
$ActionScript = @'
param($Name)
$labels = @{ restart_wifi = 'Restart Wi-Fi'; flush_dns = 'Clear DNS cache'; renew_ip = 'Renew IP address'; prefer_5ghz = 'Switch to 5 GHz'; enable_wifi = 'Reconnect Wi-Fi'; start_watchdog = 'Start watchdog'; speed_test = 'Speed test'; fix_internet = 'Fix slow internet'; priority_on = 'Priority mode on'; priority_off = 'Priority mode off' }
$label = $labels[$Name]

# Priority mode: what this PC can do to get more out of its own link. The router decides
# how it shares the connection between devices; nothing on this PC can take that over.
#  - tag all of this PC's traffic DSCP 34 (AF41), which Wi-Fi sends in its faster "video"
#    queue; uploads and the replies that keep downloads going get the air first
#  - Intel Throughput Booster: the card sends in bursts and holds the air longer
#  - MIMO power save off: all antennas stay awake
#  - Windows Update and Store downloads held to 10% while they run in the background
# The previous values are saved in priority_backup.json and put back when it is switched off.
$QosName = 'Internet Fix priority'
$QosKey  = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\QoS'
$DoKey   = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
$CardWant    = [ordered]@{ 'Throughput Booster' = 'Enabled';  'MIMO Power Save Mode' = 'No SMPS' }
$CardDefault = [ordered]@{ 'Throughput Booster' = 'Disabled'; 'MIMO Power Save Mode' = 'Auto SMPS' }
# Sets card properties without restarting it each time; returns the names it changed.
function Set-CardProps($Want) {
    $changed = @()
    foreach ($k in @($Want.Keys)) {
        $p = Get-NetAdapterAdvancedProperty -Name $AdapterName -DisplayName $k -ErrorAction SilentlyContinue
        if (-not $p -or @($p.ValidDisplayValues) -notcontains $Want[$k] -or $p.DisplayValue -eq $Want[$k]) { continue }
        Set-NetAdapterAdvancedProperty -Name $AdapterName -DisplayName $k -DisplayValue $Want[$k] -NoRestart -ErrorAction Stop
        $changed += $k
    }
    return $changed
}

# Shows progress on the page while a long fix is running.
function Set-Progress([string]$Text) {
    $S.action = @{ name = $Name; label = $label; status = 'running'; ok = $true; message = $Text }
}
function Add-Event([bool]$Good, [string]$Text) {
    [void]$S.events.Insert(0, @{ time = (Get-Date -Format 'HH:mm:ss'); ok = $Good; text = $Text })
    while ($S.events.Count -gt 30) { $S.events.RemoveAt($S.events.Count - 1) }
}
# Measures the internet beyond the router: 8 pings and a small download.
function Test-Internet {
    $ping = New-Object System.Net.NetworkInformation.Ping
    $times = @(); $sent = 0
    foreach ($a in '1.1.1.1', '8.8.8.8', '1.1.1.1', '8.8.8.8', '1.1.1.1', '8.8.8.8', '1.1.1.1', '8.8.8.8') {
        $sent++
        try { $r = $ping.Send($a, 1000); if ($r.Status -eq 'Success') { $times += [int]$r.RoundtripTime } } catch { }
        Start-Sleep -Milliseconds 250
    }
    $loss = [int](100 * ($sent - $times.Count) / $sent)
    $median = -1
    if ($times.Count -gt 0) { $median = ($times | Sort-Object)[[int][Math]::Floor($times.Count / 2)] }
    $kb = 0
    try {
        $out = & curl.exe -s -o NUL --max-time 10 -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=100000' 2>$null
        if ($LASTEXITCODE -eq 0) { $kb = [int]([double]$out / 1024) }
    } catch { }
    $good = ($loss -lt 20) -and ($median -ge 0) -and ($median -le 300) -and ($kb -ge 20)
    return @{ good = $good; text = "$loss% of pings lost, typical reply $median ms, download $kb KB/s" }
}
function Wait-Up {
    for ($i = 0; $i -lt 30; $i++) {
        $ni = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object { $_.Name -eq $AdapterName } | Select-Object -First 1
        if ($ni -and $ni.OperationalStatus -eq 'Up' -and @($ni.GetIPProperties().GatewayAddresses).Count -gt 0) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}
$ok = $true; $msg = ''
try {
    switch ($Name) {
        'restart_wifi' {
            Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop
            if (Wait-Up) { $msg = 'Wi-Fi card restarted and reconnected.' } else { $ok = $false; $msg = 'Wi-Fi card restarted but it has not reconnected yet.' }
        }
        'flush_dns' {
            Clear-DnsClientCache -ErrorAction Stop
            $msg = 'DNS cache cleared.'
        }
        'renew_ip' {
            & ipconfig /release $AdapterName | Out-Null
            & ipconfig /renew $AdapterName | Out-Null
            if (Wait-Up) { $msg = 'IP address renewed.' } else { $ok = $false; $msg = 'Released the address but did not get a new one yet.' }
        }
        'prefer_5ghz' {
            Set-NetAdapterAdvancedProperty -Name $AdapterName -DisplayName 'Preferred Band' -DisplayValue '3. Prefer 5GHz band' -ErrorAction Stop
            Start-Sleep -Seconds 3
            Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop
            if (Wait-Up) { $msg = 'Card set to prefer 5 GHz and reconnected.' } else { $ok = $false; $msg = 'Setting changed, but Wi-Fi has not reconnected yet.' }
        }
        'enable_wifi' {
            Enable-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 4
            if ($S.ssid) { & netsh wlan connect name="$($S.ssid)" | Out-Null }
            if (Wait-Up) { $msg = 'Wi-Fi is connected again.' } else { $ok = $false; $msg = 'Could not reconnect. Check that Wi-Fi is switched on and the network is in range.' }
        }
        'start_watchdog' {
            Start-ScheduledTask -TaskName 'WifiWatchdog' -ErrorAction Stop
            $msg = 'Watchdog started.'
        }
        'speed_test' {
            $out = & curl.exe -s -o NUL --max-time 20 -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=20000000' 2>$null
            $bps = 0; try { $bps = [double]$out } catch { }
            if ($bps -gt 0) {
                $mbps = [Math]::Round($bps * 8 / 1e6, 1)
                $S.speed = @{ mbps = $mbps; time = (Get-Date -Format 'HH:mm:ss') }
                $msg = "Download speed: $mbps Mbps."
            } else { $ok = $false; $msg = 'Speed test failed: no data came through.' }
        }
        'fix_internet' {
            # Gentle steps first; restarting the Wi-Fi card is the last one.
            $steps = @(
                @{ name = 'Clear DNS cache'; run = { Clear-DnsClientCache -ErrorAction Stop } },
                @{ name = 'Renew IP address'; run = {
                        & ipconfig /release $AdapterName | Out-Null
                        & ipconfig /renew $AdapterName | Out-Null
                        [void](Wait-Up) } },
                @{ name = 'Reconnect to the Wi-Fi network'; run = {
                        if (-not $S.ssid) { throw 'the network name is not known yet' }
                        & netsh wlan disconnect interface="$AdapterName" | Out-Null
                        Start-Sleep -Seconds 3
                        & netsh wlan connect name="$($S.ssid)" interface="$AdapterName" | Out-Null
                        [void](Wait-Up) } },
                @{ name = 'Restart the Wi-Fi card'; run = {
                        Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop
                        [void](Wait-Up) } }
            )
            Set-Progress 'Measuring the internet before changing anything...'
            $m = Test-Internet
            if ($m.good) {
                $msg = "The internet looks fine right now ($($m.text)), so nothing was changed."
            } else {
                Add-Event $false "Before fixing: $($m.text)"
                $fixedBy = ''
                for ($i = 0; $i -lt $steps.Count; $i++) {
                    $step = $steps[$i]
                    Set-Progress "Step $($i + 1) of $($steps.Count): $($step.name)..."
                    try { & $step.run } catch { Add-Event $false "Step $($i + 1), $($step.name): could not run ($($_.Exception.Message))"; continue }
                    Start-Sleep -Seconds 4
                    Set-Progress "Step $($i + 1) of $($steps.Count): $($step.name) done, checking the internet..."
                    $m = Test-Internet
                    Add-Event $m.good "Step $($i + 1), $($step.name): $($m.text)"
                    if ($m.good) { $fixedBy = "step $($i + 1), $($step.name)"; break }
                }
                if ($fixedBy) { $msg = "Fixed by $fixedBy. Now: $($m.text)." }
                else { $ok = $false; $msg = "All four steps were tried and the internet is still slow ($($m.text)). The cause is the router or the provider: switch the router off for 30 seconds and on again." }
            }
        }
        'priority_on' {
            if (Test-Path -LiteralPath $PriorityFile) { $msg = 'Priority mode is already on.'; break }
            # Save what is there now, before changing anything, so "off" can put it back.
            $b = @{ time = (Get-Date -Format 's'); props = @{}; nlaSet = $false; nla = ''; doBgSet = $false; doBg = 0 }
            $v = (Get-ItemProperty $QosKey -Name 'Do not use NLA' -ErrorAction SilentlyContinue).'Do not use NLA'
            if ($null -ne $v) { $b.nlaSet = $true; $b.nla = [string]$v }
            $v = (Get-ItemProperty $DoKey -Name 'DOPercentageMaxBackgroundBandwidth' -ErrorAction SilentlyContinue).DOPercentageMaxBackgroundBandwidth
            if ($null -ne $v) { $b.doBgSet = $true; $b.doBg = [int]$v }
            foreach ($k in @($CardWant.Keys)) {
                $p = Get-NetAdapterAdvancedProperty -Name $AdapterName -DisplayName $k -ErrorAction SilentlyContinue
                if ($p) { $b.props[$k] = [string]$p.DisplayValue }
            }
            [IO.File]::WriteAllText($PriorityFile, (ConvertTo-Json -InputObject $b -Depth 3))

            $done = @()
            Set-Progress 'Giving this PC''s traffic Wi-Fi priority...'
            if (-not (Test-Path $QosKey)) { New-Item -Path $QosKey -Force | Out-Null }
            # Without this, Windows only applies the tag on networks of a work domain.
            Set-ItemProperty -Path $QosKey -Name 'Do not use NLA' -Value '1' -Type String -ErrorAction Stop
            Remove-NetQosPolicy -Name $QosName -Confirm:$false -ErrorAction SilentlyContinue
            New-NetQosPolicy -Name $QosName -IPProtocolMatchCondition Both -DSCPAction 34 -NetworkProfile All -ErrorAction Stop | Out-Null
            $done += 'Wi-Fi priority for all traffic'
            if (-not (Test-Path $DoKey)) { New-Item -Path $DoKey -Force | Out-Null }
            Set-ItemProperty -Path $DoKey -Name 'DOPercentageMaxBackgroundBandwidth' -Value 10 -Type DWord -ErrorAction Stop
            $done += 'Windows Update held to 10% in the background'
            $changed = @(Set-CardProps $CardWant)
            if ($changed.Count) {
                Set-Progress 'Restarting the Wi-Fi card with the new settings (about 10 seconds)...'
                Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop
                if (-not (Wait-Up)) { $ok = $false }
                $done += (($changed | ForEach-Object { if ($_ -eq 'MIMO Power Save Mode') { 'antenna power saving off' } else { $_ + ' on' } }) -join ', ')
            }
            $msg = 'On: ' + ($done -join '; ') + '.'
            if (-not $ok) { $msg += ' Wi-Fi has not reconnected yet.' }
        }
        'priority_off' {
            $b = $null
            if (Test-Path -LiteralPath $PriorityFile) { try { $b = Get-Content -LiteralPath $PriorityFile -Raw | ConvertFrom-Json } catch { } }
            Set-Progress 'Putting the settings back...'
            Remove-NetQosPolicy -Name $QosName -Confirm:$false -ErrorAction SilentlyContinue
            if ($b -and $b.nlaSet) { Set-ItemProperty -Path $QosKey -Name 'Do not use NLA' -Value ([string]$b.nla) -Type String }
            else { Remove-ItemProperty -Path $QosKey -Name 'Do not use NLA' -ErrorAction SilentlyContinue }
            if ($b -and $b.doBgSet) { Set-ItemProperty -Path $DoKey -Name 'DOPercentageMaxBackgroundBandwidth' -Value ([int]$b.doBg) -Type DWord }
            else { Remove-ItemProperty -Path $DoKey -Name 'DOPercentageMaxBackgroundBandwidth' -ErrorAction SilentlyContinue }
            $want = $CardDefault
            if ($b -and $b.props) { $want = [ordered]@{}; foreach ($p in $b.props.PSObject.Properties) { $want[$p.Name] = [string]$p.Value } }
            $changed = @(Set-CardProps $want)
            if ($changed.Count) {
                Set-Progress 'Restarting the Wi-Fi card with the old settings (about 10 seconds)...'
                Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop
                if (-not (Wait-Up)) { $ok = $false }
            }
            Remove-Item -LiteralPath $PriorityFile -Force -ErrorAction SilentlyContinue
            $msg = 'Off: the settings are back to how they were.'
            if (-not $ok) { $msg += ' Wi-Fi has not reconnected yet.' }
        }
        default { $ok = $false; $msg = "Unknown action '$Name'." }
    }
} catch {
    $ok = $false; $msg = $_.Exception.Message
}
[void]$S.events.Insert(0, @{ time = (Get-Date -Format 'HH:mm:ss'); ok = $ok; text = "$label - $msg" })
while ($S.events.Count -gt 30) { $S.events.RemoveAt($S.events.Count - 1) }
if ($Name -ne 'speed_test') {
    try { Add-Content -Path $LogFile -Value ("{0}  dashboard: {1} - {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $label, $msg) -Encoding UTF8 } catch { }
}
$S.action = @{ name = $Name; label = $label; status = 'done'; ok = $ok; message = $msg }
'@

function New-WorkerRunspace {
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('S', $S)
    $rs.SessionStateProxy.SetVariable('AdapterName', $AdapterName)
    $rs.SessionStateProxy.SetVariable('LogFile', $LogFile)
    $rs.SessionStateProxy.SetVariable('UsageFile', $UsageFile)
    $rs.SessionStateProxy.SetVariable('PriorityFile', $PriorityFile)
    $rs.SessionStateProxy.SetVariable('MonthStartDay', [Math]::Min(28, [Math]::Max(1, $MonthStartDay)))
    return $rs
}

$sampler = [powershell]::Create()
$sampler.Runspace = New-WorkerRunspace
[void]$sampler.AddScript($SamplerScript)
[void]$sampler.BeginInvoke()

$ValidActions = 'restart_wifi', 'flush_dns', 'renew_ip', 'prefer_5ghz', 'enable_wifi', 'start_watchdog', 'speed_test', 'fix_internet', 'priority_on', 'priority_off'
$script:worker = $null
function Start-Fix([string]$Name) {
    if ($S.action.status -eq 'running') { return $false }
    if ($script:worker) { try { $script:worker.Runspace.Dispose(); $script:worker.Dispose() } catch { } }
    $S.action = @{ name = $Name; label = $Name; status = 'running'; ok = $true; message = '' }
    $script:worker = [powershell]::Create()
    $script:worker.Runspace = New-WorkerRunspace
    [void]$script:worker.AddScript($ActionScript).AddArgument($Name)
    [void]$script:worker.BeginInvoke()
    return $true
}

# ---------------------------------------------------------------- web server
function Send-Reply($Context, [int]$Code, [string]$Type, [string]$Text) {
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $Context.Response.StatusCode = $Code
        $Context.Response.ContentType = $Type
        $Context.Response.Headers['Cache-Control'] = 'no-store'
        $Context.Response.ContentLength64 = $bytes.Length
        $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $Context.Response.Close()
    } catch { }
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Prefixes.Add("http://localhost:$Port/")
try { $listener.Start() } catch {
    # Without administrator rights Windows only allows the "localhost" name.
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://localhost:$Port/")
    try { $listener.Start() } catch { Write-ServerLog "could not listen on port $Port : $($_.Exception.Message)"; exit 1 }
}
Write-ServerLog "dashboard started on http://localhost:$Port/"

$pending = $listener.GetContextAsync()
while ($true) {
    try {
        if (-not $pending.Wait(1000)) { continue }
        $ctx = $pending.Result
        $pending = $listener.GetContextAsync()
        $req = $ctx.Request
        $path = $req.Url.AbsolutePath

        if ($req.HttpMethod -eq 'GET' -and $path -eq '/') {
            $html = (Get-Content $HtmlFile -Raw -Encoding UTF8).Replace('__TOKEN__', $Token)
            Send-Reply $ctx 200 'text/html; charset=utf-8' $html
        }
        elseif ($req.HttpMethod -eq 'GET' -and $path -eq '/api/state') {
            $events = ConvertTo-Json -InputObject @($S.events.ToArray()) -Compress
            $speed = 'null'; if ($S.speed) { $speed = ConvertTo-Json -InputObject $S.speed -Compress }
            $body = '{"state":' + $S.json + ',"action":' + (ConvertTo-Json -InputObject $S.action -Compress) + ',"events":' + $events + ',"speed":' + $speed + '}'
            Send-Reply $ctx 200 'application/json; charset=utf-8' $body
        }
        elseif ($req.HttpMethod -eq 'POST' -and $path -eq '/api/action') {
            $name = $req.QueryString['name']
            if ($req.Headers['X-Token'] -ne $Token) { Send-Reply $ctx 403 'application/json' '{"error":"Reload the page and try again."}' }
            elseif ($ValidActions -notcontains $name) { Send-Reply $ctx 400 'application/json' '{"error":"Unknown action."}' }
            elseif (Start-Fix $name) { Send-Reply $ctx 200 'application/json' '{"started":true}' }
            else { Send-Reply $ctx 409 'application/json' '{"error":"Another action is still running."}' }
        }
        else { Send-Reply $ctx 404 'text/plain' 'Not found' }
    } catch {
        Write-ServerLog "error: $($_.Exception.Message)"
        try { if ($pending.IsFaulted -or $pending.IsCanceled) { $pending = $listener.GetContextAsync() } } catch { }
        Start-Sleep -Milliseconds 200
    }
}
