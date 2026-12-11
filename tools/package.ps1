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

Compress-Archive -Path $stage -DestinationPath $zip -CompressionLevel Optimal
$files = @(Get-ChildItem -LiteralPath $stage -Recurse -File)
Write-Host "staged $($files.Count) files in $stage"
Write-Host ("package: {0} ({1:N0} bytes)" -f $zip, (Get-Item -LiteralPath $zip).Length)
Write-Host 'package OK' -ForegroundColor Green
