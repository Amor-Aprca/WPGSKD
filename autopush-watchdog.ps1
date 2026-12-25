<#
.SYNOPSIS
    Watchdog: start the autopush watcher if it is not running.

.DESCRIPTION
    Registered as a scheduled task that repeats every few minutes.
    If no powershell process is running autopush.ps1 -Watch, it launches one
    in a hidden window (the script itself holds a mutex, so duplicates are safe).
#>
[CmdletBinding()]
param(
    [string]$Script = "M:\cwpf-dl\WPGSKD-main\autopush.ps1",
    [string]$Repo = "M:\cwpf-dl\WPGSKD-main"
)

$procs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
    Where-Object {
        $_.CommandLine -and
        $_.CommandLine -match 'autopush\.ps1' -and
        $_.CommandLine -match '-Watch' -and
        $_.CommandLine -notmatch 'watchdog'
    }

if ($procs) { exit 0 }

$pwsh = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
Start-Process -FilePath $pwsh -WindowStyle Hidden -ArgumentList @(
    "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $Script,
    "-Repo", $Repo, "-Watch"
)
exit 0
