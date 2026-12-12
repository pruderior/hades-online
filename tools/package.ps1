# Hades Online - MIT License, Copyright (c) Hades Online contributors
#
# Builds a zip for a second PC (a friend's, or a test machine):
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\package.ps1 [-Config Release] [-OutDir dist] [-SkipBuild]
#
# Zip layout (HadesOnline-<version>\...):
#   loader\Xinput9_1_0.dll, loader\HadesModCore.dll   (HadesModLoader; installed into x64 and x64Vk)
#   Mods\TN_MainMenuAPI\*                             (HadesMainMenuAPI)
#   Mods\HadesOnline\HadesOnline.dll + init.lua, config.lua, meta.sjson, scripts\**
#   install.ps1   (= tools\deploy.ps1; finds the zip layout next to itself)
#   install.cmd, uninstall.cmd, INSTALL.txt (English + Chinese), LICENSE, NOTICE
# No dev switch (*.flag) is ever packaged.
[CmdletBinding()]
param(
    [ValidateSet('Release', 'Debug', 'RelWithDebInfo')]
    [string]$Config = 'Release',
    [string]$OutDir = '',
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $root 'dist' }

if (-not $SkipBuild) {
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'build.ps1') -Config $Config
    if ($LASTEXITCODE -ne 0) { throw 'build failed' }
}

$meta = Get-Content -LiteralPath (Join-Path $root 'mod\HadesOnline\meta.sjson') -Raw
$version = if ($meta -match 'Version\s*=\s*"([^"]+)"') { $Matches[1] } else { '0.0.0' }
$name = "HadesOnline-$version"
$stage = Join-Path $OutDir $name
$zip = Join-Path $OutDir "$name.zip"

if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
New-Item -ItemType Directory -Path $stage -Force | Out-Null

function Copy-Into([string]$src, [string]$destRel) {
    if (-not (Test-Path -LiteralPath $src)) { throw "missing $src" }
    $dest = Join-Path $stage $destRel
    New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
    Copy-Item -LiteralPath $src -Destination $dest
}
function Copy-TreeInto([string]$srcDir, [string]$destRel) {
    $base = (Resolve-Path -LiteralPath $srcDir).Path.TrimEnd('\')
    foreach ($f in Get-ChildItem -LiteralPath $base -Recurse -File) {
        if ($f.Extension -eq '.flag') { continue }
        Copy-Into $f.FullName (Join-Path $destRel $f.FullName.Substring($base.Length + 1))
    }
}

Copy-Into (Join-Path $root 'upstream\HadesModLoader\bin\Xinput9_1_0.dll') 'loader\Xinput9_1_0.dll'
Copy-Into (Join-Path $root 'upstream\HadesModLoader\bin\HadesModCore.dll') 'loader\HadesModCore.dll'
Copy-TreeInto (Join-Path $root 'upstream\HadesMainMenuAPI\bin') 'Mods\TN_MainMenuAPI'
Copy-Into (Join-Path $root "native\build\bin\$Config\HadesOnline.dll") 'Mods\HadesOnline\HadesOnline.dll'
Copy-TreeInto (Join-Path $root 'mod\HadesOnline') 'Mods\HadesOnline'
Copy-Into (Join-Path $root 'tools\deploy.ps1') 'install.ps1'
Copy-Into (Join-Path $root 'LICENSE') 'LICENSE.txt'
Copy-Into (Join-Path $root 'NOTICE') 'NOTICE.txt'

$cmdInstall = @'
@echo off
rem Hades Online installer: copies the mod loader and mods into the Hades folder.
rem Usage: install.cmd  [-GameDir "D:\SteamLibrary\steamapps\common\Hades"]
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
pause
'@
$cmdUninstall = @'
@echo off
rem Hades Online uninstaller: removes exactly the files install.cmd installed.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" -Uninstall %*
pause
'@
Set-Content -LiteralPath (Join-Path $stage 'install.cmd') -Value $cmdInstall -Encoding ASCII
Set-Content -LiteralPath (Join-Path $stage 'uninstall.cmd') -Value $cmdUninstall -Encoding ASCII

# INSTALL.txt (English + Chinese) is kept as UTF-8 in tools\package\INSTALL.txt.
$install = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'package\INSTALL.txt') -Raw -Encoding UTF8).Replace('{VERSION}', $version)
# UTF-8 with BOM so Notepad shows the Chinese text correctly.
[System.IO.File]::WriteAllText((Join-Path $stage 'INSTALL.txt'), $install.Replace("`n", "`r`n").Replace("`r`r`n", "`r`n"), (New-Object System.Text.UTF8Encoding($true)))

# 0.6.0: line-ending check (0.5.1 shipped once from a core.autocrlf=true checkout: init.lua and 60 other
# files with CRLF, and the mod did not load). Every packaged text file of the mod (Mods\HadesOnline: .lua,
# .sjson, .json, .txt, .md, .cfg) and install.ps1 (= tools\deploy.ps1) must not contain a CR byte when the
# repository's copy (the git index, `git ls-files --eol`: i/lf or i/none) has none. Not checked:
# Mods\TN_MainMenuAPI (upstream build output; upstream's files are CRLF in every released package and load),
# install.cmd / uninstall.cmd / INSTALL.txt (written CRLF on purpose here, for cmd.exe and Notepad).
$eol = @{}
foreach ($line in (& git -C $root ls-files --eol -- 'mod/HadesOnline' 'tools/deploy.ps1')) {
    if ($line -match '^i/(\S*)\s+w/\S*\s+attr/\S*\s+(.+)$') { $eol[$Matches[2].Trim()] = $Matches[1] }
}
if ($eol.Count -eq 0) { throw 'line-ending check: git ls-files returned nothing (not a git checkout?)' }
$textExt = @('.lua', '.sjson', '.json', '.txt', '.md', '.cfg')
$checks = @()
$modStage = Join-Path $stage 'Mods\HadesOnline'
foreach ($f in Get-ChildItem -LiteralPath $modStage -Recurse -File) {
    if ($textExt -notcontains $f.Extension.ToLowerInvariant()) { continue }
    $checks += [pscustomobject]@{ Staged = $f.FullName; Repo = 'mod/HadesOnline/' + $f.FullName.Substring($modStage.Length + 1).Replace('\', '/') }
}
$checks += [pscustomobject]@{ Staged = (Join-Path $stage 'install.ps1'); Repo = 'tools/deploy.ps1' }
$bad = @()
foreach ($c in $checks) {
    $bytes = [System.IO.File]::ReadAllBytes($c.Staged)
    $cr = [Array]::IndexOf($bytes, [byte]13) -ge 0
    $index = $eol[$c.Repo]
    if ($null -eq $index) { $bad += "$($c.Repo): not in the git index"; continue }
    if ($cr -and ($index -eq 'lf' -or $index -eq 'none' -or $index -eq '')) { $bad += "$($c.Repo): CR in the package, the repository copy has none (i/$index)" }
}
if ($bad.Count -gt 0) {
    $bad | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    throw "line-ending check FAILED: $($bad.Count) of $($checks.Count) packaged text file(s) (check the checkout: core.autocrlf must be false)"
}
Write-Host "line-ending check: $($checks.Count) packaged text files (Mods\HadesOnline *$($textExt -join ' *'), install.ps1): no CR where the repository has none"

Compress-Archive -Path $stage -DestinationPath $zip -CompressionLevel Optimal
$files = @(Get-ChildItem -LiteralPath $stage -Recurse -File)
Write-Host "staged $($files.Count) files in $stage"
Write-Host ("package: {0} ({1:N0} bytes)" -f $zip, (Get-Item -LiteralPath $zip).Length)
Write-Host 'package OK' -ForegroundColor Green
