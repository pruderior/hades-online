# Hades Online - MIT License, Copyright (c) Hades Online contributors
#
# Uploads this PC's Hades logs to the `test-logs` branch so the other PC (and its
# agent) can read them. Run it from a checkout of that branch, after closing Hades:
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\push-logs.ps1 -Pc pc2 -Note "second join attempt"
#
# What it uploads into <Pc>\<yyyyMMdd-HHmmss>\ :
#   HadesOnline.log   the mod log (the last -MaxMB megabytes when it is larger)
#   Hades.log         the game log with runs of repeated messages collapsed to one line
#                     plus a count (a 200 MB log full of one error becomes a few hundred KB)
#   meta.txt          PC tag, local time with UTC offset, note, original sizes
# Any extra file given with -Extra (for example a crash dump) is copied as is.
# It never deletes or changes the original logs.
param(
    [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9_-]{1,16}$')][string]$Pc,
    [string]$Note = '',
    [string]$LogDir = '',
    [int]$MaxMB = 20,
    [string[]]$Extra = @(),
    [string]$Trailer = '',
    [switch]$NoPush
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

function Invoke-Git {
    # git writes progress to stderr; do not let that stop the script.
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & git @args 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $old }
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed ($LASTEXITCODE): $($out -join ' | ')" }
    return $out
}

if ((Invoke-Git rev-parse --abbrev-ref HEAD) -ne 'test-logs') { throw 'run this from a checkout of the test-logs branch' }
if (Get-Process -Name Hades -ErrorAction SilentlyContinue) { Write-Warning 'Hades is still running: its logs may be incomplete.' }

if (-not $LogDir) {
    # "Documents" may be redirected (OneDrive): ask Windows where it is.
    $LogDir = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Saved Games\Hades'
}
if (-not (Test-Path -LiteralPath $LogDir)) { throw "log folder not found: $LogDir (pass -LogDir)" }

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$dest = Join-Path $PSScriptRoot (Join-Path $Pc $stamp)
New-Item -ItemType Directory -Force -Path $dest | Out-Null
$maxBytes = [int64]$MaxMB * 1MB
$meta = @("pc: $Pc", "local time: $(Get-Date -Format o)", "note: $Note")

# Mod log: whole file, or its tail when it is larger than the limit.
$modLog = Join-Path $LogDir 'HadesOnline.log'
if (Test-Path -LiteralPath $modLog) {
    $len = (Get-Item -LiteralPath $modLog).Length
    $out = Join-Path $dest 'HadesOnline.log'
    if ($len -le $maxBytes) {
        Copy-Item -LiteralPath $modLog -Destination $out
    } else {
        $fs = [IO.File]::Open($modLog, 'Open', 'Read', 'ReadWrite')
        try {
            [void]$fs.Seek(-$maxBytes, 'End')
            $buf = New-Object byte[] $maxBytes
            $read = 0
            while ($read -lt $maxBytes) { $n = $fs.Read($buf, $read, $maxBytes - $read); if ($n -le 0) { break }; $read += $n }
            [IO.File]::WriteAllBytes($out, $buf[0..($read - 1)])
        } finally { $fs.Dispose() }
    }
    $meta += "HadesOnline.log: original $len bytes" + $(if ($len -gt $maxBytes) { ", uploaded the last $MaxMB MB" } else { '' })
} else { $meta += 'HadesOnline.log: not found' }

# Game log: collapse runs of the same message (timestamp and numbers ignored).
$gameLog = Join-Path $LogDir 'Hades.log'
if (Test-Path -LiteralPath $gameLog) {
    $len = (Get-Item -LiteralPath $gameLog).Length
    $out = Join-Path $dest 'Hades.log'
    $fs = [IO.File]::Open($gameLog, 'Open', 'Read', 'ReadWrite')
    $reader = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
    $writer = New-Object IO.StreamWriter($out, $false, (New-Object Text.UTF8Encoding($false)))
    $stripTime = [regex]'^\S+ \S+ '
    $digits = [regex]'\d+'
    $lines = 0; $kept = 0; $prevKey = $null; $repeat = 0; $lastLine = $null
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            $lines++
            $key = $digits.Replace($stripTime.Replace($line, '', 1), 'N')
            if ($key -eq $prevKey) { $repeat++; $lastLine = $line; continue }
            if ($repeat -gt 0) { $writer.WriteLine("    ... repeated $repeat more times, last: $lastLine"); $kept++ }
            $writer.WriteLine($line); $kept++
            $prevKey = $key; $repeat = 0
        }
        if ($repeat -gt 0) { $writer.WriteLine("    ... repeated $repeat more times, last: $lastLine"); $kept++ }
    } finally { $writer.Dispose(); $reader.Dispose(); $fs.Dispose() }
    $outLen = (Get-Item -LiteralPath $out).Length
    $meta += "Hades.log: original $len bytes, $lines lines; uploaded $outLen bytes, $kept lines (repeats collapsed)"
    if ($outLen -gt $maxBytes) { Remove-Item -LiteralPath $out; $meta += "Hades.log: still larger than $MaxMB MB after collapsing, NOT uploaded" }
} else { $meta += 'Hades.log: not found' }

foreach ($f in $Extra) {
    if (-not (Test-Path -LiteralPath $f)) { $meta += "extra: $f not found"; continue }
    $len = (Get-Item -LiteralPath $f).Length
    if ($len -gt $maxBytes) { $meta += "extra: $f is $len bytes, larger than $MaxMB MB, NOT uploaded"; continue }
    Copy-Item -LiteralPath $f -Destination $dest
    $meta += "extra: $(Split-Path -Leaf $f) $len bytes"
}

$utf8 = New-Object Text.UTF8Encoding($false) # no BOM (Windows PowerShell's -Encoding utf8 adds one)
[IO.File]::WriteAllLines((Join-Path $dest 'meta.txt'), [string[]]$meta, $utf8)
$meta | ForEach-Object { Write-Output $_ }

$message = "logs: $Pc $stamp" + $(if ($Note) { " - $Note" } else { '' })
if ($Trailer) { $message += "`n`n$Trailer" }
$msgFile = Join-Path $env:TEMP "hades-logs-msg-$stamp.txt"
[IO.File]::WriteAllText($msgFile, $message, $utf8)
try {
    Invoke-Git add -- "$Pc/$stamp" | Out-Null
    # The commit author is the PC tag; the address is a placeholder that maps to no account.
    Invoke-Git -c "user.name=$Pc" -c "user.email=$Pc@hades-online.invalid" commit -q -F $msgFile | Out-Null
} finally { Remove-Item -LiteralPath $msgFile -ErrorAction SilentlyContinue }

if ($NoPush) { Write-Output "committed $Pc/$stamp (not pushed)"; return }
Invoke-Git pull -q --rebase origin test-logs | Out-Null
Invoke-Git push -q origin test-logs | Out-Null
Write-Output "pushed $Pc/$stamp to origin/test-logs"
