<#
.SYNOPSIS
  Creates backdated commits on a fixed list of days.

.EXAMPLE
  .\particular.ps1 -Dates 03-15,07-05 -DryRun

.EXAMPLE
  .\particular.ps1 -Dates 03-15,07-05 -Year 2025 -Rewind -Push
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
    [string]$AuthorName,
    [string]$AuthorEmail,
    [switch]$Rewind,        # reset to the commit before the earliest date first
    [switch]$Push,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
if ($MaxCommitsPerDay -lt $MinCommitsPerDay) { $MaxCommitsPerDay = $MinCommitsPerDay }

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

Push-Location $RepoPath
try {
    git rev-parse --git-dir *> $null
    if ($LASTEXITCODE -ne 0) { throw "Not a git repository: $RepoPath" }

    $dirty = @(git status --porcelain)
    if ($dirty.Count -gt 0) { throw "Working tree is dirty. Commit or stash first." }

    # ---- optional rewind to just before the earliest target ---------------
    if ($Rewind) {
        $earliest = $targets[0].ToString('yyyy-MM-dd HH:mm:ss')
        $sha = @(git rev-list -1 --before="$earliest" HEAD) | Select-Object -First 1
        if (-not $sha) { throw "No commit before $earliest on HEAD." }

        $backup = "backup-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Write-Host "Backup branch: $backup" -ForegroundColor DarkGray
        if (-not $DryRun) { git branch $backup HEAD }

        Write-Host "Rewinding HEAD to $sha" -ForegroundColor Yellow
        if (-not $DryRun) {
            git reset --hard $sha
            if ($LASTEXITCODE -ne 0) { throw "git reset failed." }
        }
    }

    # ---- write the commits ------------------------------------------------
    $total = 0
    foreach ($day in $targets) {
        $count = Get-Random -Minimum $MinCommitsPerDay -Maximum ($MaxCommitsPerDay + 1)
        $stamps = @(1..$count | ForEach-Object { Get-RandomTimeOn $day } | Sort-Object)

        foreach ($stamp in $stamps) {
            $iso  = $stamp.ToString("yyyy-MM-ddTHH:mm:sszzz")
            $name = "{0}-{1}-{2}.txt" -f $FilePrefix, $stamp.ToString("yyyyMMdd-HHmmss"), (Get-Random -Maximum 9999)
            $path = Join-Path $OutDir $name

            Write-Host ("{0}  {1}" -f $iso, $name) -ForegroundColor Cyan
            if ($DryRun) { $total++; continue }

            New-RandomContent -Stamp $stamp | Set-Content -Path $path -Encoding utf8
            git add -- $path
            if ($LASTEXITCODE -ne 0) { throw "git add failed for $path" }

            $saved = @{
                GIT_AUTHOR_DATE     = $env:GIT_AUTHOR_DATE
                GIT_COMMITTER_DATE  = $env:GIT_COMMITTER_DATE
                GIT_AUTHOR_NAME     = $env:GIT_AUTHOR_NAME
                GIT_AUTHOR_EMAIL    = $env:GIT_AUTHOR_EMAIL
                GIT_COMMITTER_NAME  = $env:GIT_COMMITTER_NAME
                GIT_COMMITTER_EMAIL = $env:GIT_COMMITTER_EMAIL
            }
            try {
                $env:GIT_AUTHOR_DATE    = $iso
                $env:GIT_COMMITTER_DATE = $iso
                if ($AuthorName)  { $env:GIT_AUTHOR_NAME = $AuthorName; $env:GIT_COMMITTER_NAME = $AuthorName }
                if ($AuthorEmail) { $env:GIT_AUTHOR_EMAIL = $AuthorEmail; $env:GIT_COMMITTER_EMAIL = $AuthorEmail }

                git -c commit.gpgsign=false commit --no-verify -m "$CommitMessage - $($stamp.ToString('yyyy-MM-dd HH:mm:ss'))"
                if ($LASTEXITCODE -ne 0) { throw "git commit failed for $stamp" }
            }
            finally {
                foreach ($k in $saved.Keys) {
                    if ($null -eq $saved[$k]) {
                        Remove-Item -Path "env:$k" -ErrorAction SilentlyContinue
                    } else {
                        Set-Item -Path "env:$k" -Value $saved[$k]
                    }
                }
            }
            $total++
        }
    }

    Write-Host "`nCreated $total commit(s) on $($targets.Count) day(s)." -ForegroundColor Green

    if ($Push -and -not $DryRun) {
        git push
        if ($LASTEXITCODE -ne 0) { Write-Warning "Push failed. After a rewind you may need: git push --force-with-lease" }
    }

    if (-not $DryRun) {
        Write-Host "`nVerify with:" -ForegroundColor DarkGray
        Write-Host "  git log --date=iso --format='%ad | %cd | %s'" -ForegroundColor DarkGray
    }
}
finally {
    Pop-Location
}cd