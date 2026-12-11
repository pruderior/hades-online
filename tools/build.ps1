# Hades Online - MIT License, Copyright (c) Hades Online contributors
#
# Builds the upstream projects we deploy (HadesModLoader, HadesMainMenuAPI) and
# our native HadesOnline project, Release x64. HadesCoopMod is used as source
# only (merged into native\src\coop and mod\HadesOnline\scripts\coop).
# Windows PowerShell 5.1 compatible:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 [-Config Release] [-Clean] [-Test]
#
# Outputs:
#   upstream\<repo>\bin\...                      (upstream "install" target; gitignored upstream)
#   native\build\bin\<Config>\HadesOnline.dll, net_selftest.exe
[CmdletBinding()]
param(
    [ValidateSet('Release', 'Debug', 'RelWithDebInfo')]
    [string]$Config = 'Release',
    [switch]$Clean,
    [switch]$Test,
    [switch]$SkipUpstream
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

function Find-CMake {
    $cmd = Get-Command cmake.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $candidates = @()
    if (Test-Path $vswhere) {
        $paths = & $vswhere -products * -latest -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        foreach ($p in $paths) { $candidates += (Join-Path $p 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe') }
    }
    $candidates += 'C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    throw 'cmake.exe not found (install VS Build Tools 2022 with the C++ CMake component)'
}

function Invoke-Checked([string]$what, [scriptblock]$block) {
    Write-Host "==> $what" -ForegroundColor Cyan
    & $block
    if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" }
}

$cmake = Find-CMake
Write-Host "cmake: $cmake"

# Submodules must be present (libs/json of HadesModLoader uses an SSH URL upstream).
foreach ($probe in @('upstream\HadesModLoader\libs\json\json.h',
                     'upstream\HadesModLoader\libs\libdetours\Detours\src\detours.h',
                     'upstream\HadesMainMenuAPI\libs\lua-5.2.2\lua\lua.h',
                     'native\third_party\enet\include\enet\enet.h')) {
    if (-not (Test-Path (Join-Path $root $probe))) {
        throw "Missing $probe. Run: git -c url.`"https://github.com/`".insteadOf=`"git@github.com:`" submodule update --init --recursive"
    }
}

$projects = @()
if (-not $SkipUpstream) {
    # HadesCoopMod is no longer built: its code is merged into native\src\coop (M1).
    foreach ($repo in 'HadesModLoader', 'HadesMainMenuAPI') {
        $projects += [pscustomobject]@{ Name = $repo; Src = (Join-Path $root "upstream\$repo"); Install = $true }
    }
}
$projects += [pscustomobject]@{ Name = 'HadesOnline (native)'; Src = (Join-Path $root 'native'); Install = $false }

foreach ($p in $projects) {
    $build = Join-Path $p.Src 'build'   # "build" is gitignored in every upstream repo and in ours
    if ($Clean -and (Test-Path $build)) {
        Write-Host "removing $build"
        Remove-Item -Recurse -Force $build
    }
    Invoke-Checked "configure $($p.Name)" { & $cmake -S $p.Src -B $build -G 'Visual Studio 17 2022' -A x64 | Out-Host }
    if ($p.Install) {
        Invoke-Checked "build $($p.Name)" { & $cmake --build $build --config $Config --target install -- /m /v:minimal /nologo | Out-Host }
    } else {
        Invoke-Checked "build $($p.Name)" { & $cmake --build $build --config $Config -- /m /v:minimal /nologo | Out-Host }
    }
}

$outputs = @(
    'upstream\HadesModLoader\bin\Xinput9_1_0.dll',
    'upstream\HadesModLoader\bin\HadesModCore.dll',
    'upstream\HadesMainMenuAPI\bin\HadesMainMenuApiLib.dll',
    "native\build\bin\$Config\HadesOnline.dll",
    "native\build\bin\$Config\net_selftest.exe"
)
Write-Host '==> outputs' -ForegroundColor Cyan
foreach ($o in $outputs) {
    $f = Join-Path $root $o
    if (-not (Test-Path $f)) { throw "expected output missing: $o" }
    $i = Get-Item $f
    Write-Host ('  {0,-55} {1,9} bytes  {2}' -f $o, $i.Length, $i.LastWriteTime)
}

if ($Test) {
    Invoke-Checked 'net_selftest' { & (Join-Path $root "native\build\bin\$Config\net_selftest.exe") | Out-Host }
}
Write-Host 'build OK' -ForegroundColor Green
