# Stops the Wi-Fi watchdog and the dashboard and removes them from startup.
# The files in this folder stay.
# Right-click > Run with PowerShell. It asks for administrator rights once.

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`""
    exit
}

foreach ($name in 'WifiWatchdog', 'InternetFixDashboard') {
    Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
}
foreach ($item in 'Internet Fix.lnk', 'Internet Fix.exe', 'Internet Fix.url') {
    Remove-Item (Join-Path ([Environment]::GetFolderPath('Desktop')) $item) -ErrorAction SilentlyContinue
}
"Removed $(Get-Date)" | Out-File (Join-Path $PSScriptRoot 'install_result.txt') -Encoding utf8
