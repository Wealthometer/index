#Requires -Version 5.1
<#
.SYNOPSIS
  Backdates commits by moving the system clock to each target day, committing, then restoring it.

.NOTES
  Run from an elevated PowerShell window. The clock is restored in a finally block.

.EXAMPLE
  .\particular.ps1 -Dates 03-15,07-05 -DryRun

.EXAMPLE
  .\particular.ps1 -Dates 03-15,07-05 -Push
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$Dates,   # "MM-dd" or "yyyy-MM-dd"
    [int]$Year = (Get-Date).Year,
    [int]$MinCommitsPerDay = 1,
    [int]$MaxCommitsPerDay = 2,
    [string]$RepoPath = ".",
    [string]$CommitMessage = "Auto-generated commit",
    [string]$FilePrefix = "auto",
    [string]$OutDir = ".",
    [switch]$Push,
    [switch]$DryRun,
    [bool]$RestoreClock = $true,
    [bool]$StopTimeService = $true
)

$ErrorActionPreference = "Stop"
if ($MaxCommitsPerDay -lt $MinCommitsPerDay) { $MaxCommitsPerDay = $MinCommitsPerDay }

# ---- admin check ---------------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $DryRun) {
    throw "Changing the system clock needs elevation. Reopen PowerShell as Administrator."
}

# ---- parse + normalise the target days -----------------------------------
$targets = foreach ($raw in $Dates) {
    $raw = $raw.Trim()
    $formats = @("MM-dd", "M-d", "yyyy-MM-dd", "yyyy-M-d")
    $parsed = [datetime]::MinValue
    $ok = $false
    foreach ($f in $formats) {
        if ([datetime]::TryParseExact($raw, $f, $null, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            $ok = $true
            break
        }
    }
    if (-not $ok) { throw "Unrecognised date: $raw" }
    if ($parsed.Year -eq 1) { $parsed = [datetime]::new($Year, $parsed.Month, $parsed.Day) }
    $parsed.Date
}
$targets = @($targets | Sort-Object -Unique)

$today = (Get-Date).Date
foreach ($t in $targets) {
    if ($t -gt $today) { Write-Warning "$($t.ToString('yyyy-MM-dd')) is in the future." }
}

function New-RandomContent {
    param([datetime]$Stamp)
    switch (Get-Random -InputObject @("code", "text", "json")) {
        "code" {
            $fn = Get-Random -Maximum 9999
            $a  = Get-Random -Maximum 100
            $b  = Get-Random -Maximum 10
            @"
// Generated $($Stamp.ToString('u'))
function randomFunction$fn() {
    const result = $a;
    return result * $b;
}
export default randomFunction$fn;
"@
        }
        "text" {
            $lines = foreach ($i in 0..(Get-Random -Minimum 3 -Maximum 10)) {
                "Random line $i :: $(-join ((97..122) + (65..90) | Get-Random -Count 12 | ForEach-Object { [char]$_ }))"
            }
            $lines -join "`n"
        }
        "json" {
            @"
{
    "id": $(Get-Random -Maximum 1000),
    "timestamp": "$($Stamp.ToString('yyyy-MM-ddTHH:mm:ss'))",
    "data": "$(-join ((97..122) + (65..90) | Get-Random -Count 20 | ForEach-Object { [char]$_ }))",
    "value": $(Get-Random -Maximum 100)
}
"@
        }
    }
}

function Get-RandomTimeOn {
    param([datetime]$Day)
    $d = $Day.AddHours((Get-Random -Minimum 8 -Maximum 22))
    $d = $d.AddMinutes((Get-Random -Minimum 0 -Maximum 60))
    $d = $d.AddSeconds((Get-Random -Minimum 0 -Maximum 60))
    $d
}

$original = Get-Date
$timeServiceWasRunning = $false
Push-Location $RepoPath
try {
    git rev-parse --git-dir *> $null
    if ($LASTEXITCODE -ne 0) { throw "Not a git repository: $RepoPath" }

    $dirty = @(git status --porcelain)
    if ($dirty.Count -gt 0) { throw "Working tree is dirty. Commit or stash first." }

    Write-Host "Real time is $($original.ToString('yyyy-MM-dd HH:mm:ss'))." -ForegroundColor DarkGray

    if ($StopTimeService -and -not $DryRun) {
        $svc = Get-Service w32time -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            $timeServiceWasRunning = $true
            Write-Host "Stopping w32time so it can't resync mid-run." -ForegroundColor DarkGray
            Stop-Service w32time -Force -ErrorAction SilentlyContinue
        }
    }

    $total = 0
    foreach ($day in $targets) {
        $count = Get-Random -Minimum $MinCommitsPerDay -Maximum ($MaxCommitsPerDay + 1)
        $stamps = @(1..$count | ForEach-Object { Get-RandomTimeOn $day } | Sort-Object)

        foreach ($stamp in $stamps) {
            $name = "{0}-{1}-{2}.txt" -f $FilePrefix, $stamp.ToString("yyyyMMdd-HHmmss"), (Get-Random -Maximum 9999)
            $path = Join-Path $OutDir $name

            Write-Host ("Clock -> {0}   {1}" -f $stamp.ToString('yyyy-MM-dd HH:mm:ss'), $name) -ForegroundColor Cyan
            if ($DryRun) { $total++; continue }

            Set-Date -Date $stamp -DisplayHint DateTime | Out-Null

            $check = Get-Date
            if ([math]::Abs(($check - $stamp).TotalMinutes) -gt 2) {
                throw "Clock did not take the new value (wanted $stamp, got $check)."
            }

            New-RandomContent -Stamp $stamp | Set-Content -Path $path -Encoding utf8
            git add -- $path
            if ($LASTEXITCODE -ne 0) { throw "git add failed for $path" }

            git -c commit.gpgsign=false commit --no-verify -m "$CommitMessage - $($stamp.ToString('yyyy-MM-dd HH:mm:ss'))"
            if ($LASTEXITCODE -ne 0) { throw "git commit failed for $stamp" }

            $total++
        }
    }

    Write-Host "`nCreated $total commit(s) on $($targets.Count) day(s)." -ForegroundColor Green

    if ($Push -and -not $DryRun) {
        git push
        if ($LASTEXITCODE -ne 0) { Write-Warning "Push failed." }
    }
}
finally {
    if ($RestoreClock -and -not $DryRun) {
        Write-Host "`nRestoring clock to $($original.ToString('yyyy-MM-dd HH:mm:ss'))..." -ForegroundColor Yellow
        Set-Date -Date $original | Out-Null

        if ($timeServiceWasRunning) {
            Start-Service w32time -ErrorAction SilentlyContinue
        }
        w32tm /resync *> $null

        $now = Get-Date
        Write-Host "Clock is now $($now.ToString('yyyy-MM-dd HH:mm:ss'))." -ForegroundColor Yellow
        if ([math]::Abs(($now - $original).TotalMinutes) -gt 5) {
            Write-Warning "Clock may still be off. Check with: w32tm /resync"
        }
    }
    Pop-Location
}