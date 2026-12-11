# Registers the Wi-Fi watchdog and the dashboard to start by themselves every time you
# sign in, and starts both now. Also puts the "Internet Fix" icon on the desktop.
# Right-click > Run with PowerShell. It asks for administrator rights once.

$Result = Join-Path $PSScriptRoot 'install_result.txt'
$Tasks = @(
    @{ Name = 'WifiWatchdog';         Script = 'wifi_watchdog.ps1';    About = 'Restarts the Wi-Fi adapter when the connection stays bad.' },
    @{ Name = 'InternetFixDashboard'; Script = 'dashboard_server.ps1'; About = 'Live connection dashboard at http://localhost:8765/.' }
)

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`""
    exit
}

try {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew

    foreach ($t in $Tasks) {
        $script = Join-Path $PSScriptRoot $t.Script
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
            -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""

        # Stop a copy that is already running so new settings take effect.
        Stop-ScheduledTask -TaskName $t.Name -ErrorAction SilentlyContinue
        Register-ScheduledTask -TaskName $t.Name -Action $action -Trigger $trigger -Principal $principal `
            -Settings $settings -Description "$($t.About) Files in $PSScriptRoot." -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $t.Name -ErrorAction Stop
    }

    # Desktop icon: opens the launcher program, which shows the dashboard in its own window.
    $desktop = [Environment]::GetFolderPath('Desktop')
    foreach ($old in 'Internet Fix.url', 'Internet Fix.exe') { Remove-Item (Join-Path $desktop $old) -Force -ErrorAction SilentlyContinue }
    $link = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $desktop 'Internet Fix.lnk'))
    $link.TargetPath = Join-Path $PSScriptRoot 'Internet Fix.exe'
    $link.WorkingDirectory = $PSScriptRoot
    $link.IconLocation = (Join-Path $PSScriptRoot 'internet_fix.ico') + ',0'
    $link.Save()

    "OK $(Get-Date) watchdog and dashboard registered for $user and started" | Out-File $Result -Encoding utf8
} catch {
    "ERR $(Get-Date) $($_.Exception.Message)" | Out-File $Result -Encoding utf8
}
