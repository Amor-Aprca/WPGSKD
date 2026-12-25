<#
.SYNOPSIS
    Auto commit + push helper (watch mode keeps retrying until the remote matches).

.DESCRIPTION
    One-shot:
        powershell -NoProfile -ExecutionPolicy Bypass -File autopush.ps1
        -> git add -A, commit if something changed, push, verify remote.

    Watch mode (default entry point for the scheduled task):
        powershell -NoProfile -ExecutionPolicy Bypass -File autopush.ps1 -Watch
        -> loops forever:
           * detects working-tree changes, waits DebounceSeconds, commits them
           * compares local HEAD with the remote branch head
           * pushes (with rebase + retry) until local HEAD == remote HEAD
           * never stops retrying while out of sync (network / auth hiccups)
           * logs to LogFile and writes StatusFile after every transition
#>
[CmdletBinding()]
param(
    [string]$Repo = "M:\cwpf-dl\WPGSKD-main",
    [string]$Remote = "origin",
    [string]$Branch = "main",
    [string]$Message = "",
    [switch]$Watch,
    [int]$DebounceSeconds = 6,
    [int]$PollSeconds = 2,
    [int]$RetrySeconds = 20,
    [string]$LogFile = "M:\cwpf-dl\autopush.log",
    [string]$StatusFile = "M:\cwpf-dl\autopush.status.json"
)

$ErrorActionPreference = "Continue"
$Repo = (Resolve-Path $Repo).Path
$env:GIT_TERMINAL_PROMPT = "0"
$env:GCM_INTERACTIVE = "never"
$env:GH_PROMPT_DISABLED = "1"

function Find-Git {
    $candidates = @(
        "C:\Program Files\Git\cmd\git.exe",
        "C:\Program Files (x86)\Git\cmd\git.exe",
        (Join-Path $env:LOCALAPPDATA "Programs\Git\cmd\git.exe"),
        (Join-Path $env:ProgramFiles "Git\bin\git.exe")
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    $cmd = Get-Command git -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "git.exe not found"
}

$GitExe = Find-Git
if (-not (Test-Path (Join-Path $Repo ".git"))) { throw "Not a git repository: $Repo" }

function Write-Log {
    param([string]$Msg, [string]$Level = "INFO")
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Msg
    Write-Host $line
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue } catch { }
}

function Write-Status {
    param([hashtable]$State)
    try {
        $obj = [ordered]@{ time = (Get-Date).ToString("o"); pid = $PID }
        foreach ($k in $State.Keys) { $obj[$k] = $State[$k] }
        ($obj | ConvertTo-Json -Depth 4) | Set-Content -Path $StatusFile -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch { }
}

function Wait-IndexLock {
    $lock = Join-Path $Repo ".git\index.lock"
    for ($i = 0; $i -lt 120; $i++) {
        if (-not (Test-Path $lock)) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Invoke-Committing {
    param([string]$CommitMessage)
    if (-not (Wait-IndexLock)) { Write-Log "index.lock still present, skip this round" "WARN"; return $false }

    & $GitExe -C $Repo add -A 2>$null | Out-Null
    & $GitExe -C $Repo diff --cached --quiet 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { return $false }

    if ([string]::IsNullOrWhiteSpace($CommitMessage)) {
        $CommitMessage = "auto: sync {0}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
    }
    $commitOut = & $GitExe -C $Repo commit -m $CommitMessage 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Log ("commit failed: {0}" -f (($commitOut | Select-Object -Last 2) -join " | ")) "WARN"
        return $false
    }
    Write-Log "committed: $CommitMessage"
    return $true
}

function Get-LocalHead {
    $h = & $GitExe -C $Repo rev-parse HEAD 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($h | Select-Object -First 1).Trim()
}

function Get-RemoteHead {
    $out = & $GitExe -C $Repo ls-remote $Remote "refs/heads/$Branch" 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
    return (($out | Select-Object -First 1) -split "\s+")[0].Trim()
}

function Get-DirtyLines {
    $out = & $GitExe -C $Repo status --porcelain --untracked-files=all 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }
    return @($out | Where-Object { $_ -and $_.Trim().Length -gt 0 })
}

function Invoke-PushOnce {
    $pushOut = & $GitExe -C $Repo push $Remote $Branch 2>&1
    if ($LASTEXITCODE -eq 0) { return @{ ok = $true; note = "" } }
    $note = (($pushOut | Select-Object -Last 3) -join " | ")
    return @{ ok = $false; note = $note }
}

function Resolve-Sync {
    $localHead = Get-LocalHead
    if (-not $localHead) { return $false }
    $remoteHead = Get-RemoteHead
    if (-not $remoteHead) { Write-Log "cannot reach remote $Remote/$Branch (network/DNS?)" "WARN"; return $false }
    if ($localHead -eq $remoteHead) { return $true }

    $push = Invoke-PushOnce
    if ($push.ok) {
        $remoteHead2 = Get-RemoteHead
        if ($remoteHead2 -eq $localHead) { Write-Log "pushed: $localHead -> $Remote/$Branch"; return $true }
    } else {
        Write-Log ("push failed: {0}" -f $push.note) "WARN"
    }

    # Remote moved (or push refused): integrate then verify next round.
    & $GitExe -C $Repo pull --rebase --autostash $Remote $Branch 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Log "pull --rebase failed; will retry" "WARN" }
    return $false
}

# ---------------- one-shot -----------------
if (-not $Watch) {
    $changed = Invoke-Committing -CommitMessage $Message
    $synced = Resolve-Sync
    Write-Status @{ mode = "once"; committed = $changed; synced = $synced; local = (Get-LocalHead); remote = (Get-RemoteHead) }
    if ($synced) { exit 0 } else { exit 1 }
}

# ---------------- watch --------------------
$mutexName = "Global\WPGSKD-AutoPush-" + ($Repo -replace '[\\:\. ]', '_')
$mutex = New-Object System.Threading.Mutex($false, $mutexName)
if (-not $mutex.WaitOne(0)) {
    Write-Host "another watcher already running for $Repo"
    exit 0
}

Write-Log "watching $Repo (debounce ${DebounceSeconds}s, poll ${PollSeconds}s, retry ${RetrySeconds}s)"
$firstDirty = $null
$lastRemoteCheck = [datetime]::MinValue
$lastHeartbeat = [datetime]::MinValue
$lastState = ""
$remoteCheckSeconds = [Math]::Max($RetrySeconds, 15)

while ($true) {
    try {
        $dirty = Get-DirtyLines
        if ($dirty.Count -gt 0) {
            if ($null -eq $firstDirty) { $firstDirty = Get-Date }
            if (((Get-Date) - $firstDirty).TotalSeconds -ge $DebounceSeconds) {
                $didCommit = Invoke-Committing -CommitMessage $Message
                $firstDirty = $null
                if ($didCommit) { $lastRemoteCheck = [datetime]::MinValue }
            }
        } else {
            $firstDirty = $null
        }

        if (((Get-Date) - $lastRemoteCheck).TotalSeconds -ge $remoteCheckSeconds) {
            $lastRemoteCheck = Get-Date
            $localHead = Get-LocalHead
            $remoteHead = Get-RemoteHead
            if ($localHead -and $remoteHead -and $localHead -eq $remoteHead) {
                if ($lastState -ne "synced:$localHead") {
                    Write-Log "in sync: $localHead"
                    Write-Status @{ mode = "watch"; synced = $true; local = $localHead; remote = $remoteHead }
                    $lastState = "synced:$localHead"
                }
            } else {
                $ok = Resolve-Sync
                $localHead = Get-LocalHead
                $remoteHead = Get-RemoteHead
                if ($ok) {
                    Write-Log "in sync: $localHead"
                    Write-Status @{ mode = "watch"; synced = $true; local = $localHead; remote = $remoteHead }
                    $lastState = "synced:$localHead"
                } else {
                    Write-Status @{ mode = "watch"; synced = $false; local = $localHead; remote = $remoteHead; retry_in_s = $remoteCheckSeconds }
                    $lastState = "pending:$localHead"
                }
            }
        } elseif (((Get-Date) - $lastHeartbeat).TotalSeconds -ge 30) {
            $lastHeartbeat = Get-Date
            # idle heartbeat so the status file proves the watcher is alive
            Write-Status @{ mode = "watch"; synced = ($lastState -like "synced:*"); local = (Get-LocalHead); remote = $null; note = "idle heartbeat" }
        }
    } catch {
        Write-Log ("loop error: {0}" -f $_.Exception.Message) "ERROR"
    }
    Start-Sleep -Seconds $PollSeconds
}
