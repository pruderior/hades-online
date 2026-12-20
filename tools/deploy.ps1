# Hades Online - MIT License, Copyright (c) Hades Online contributors
#
# Installs the mod loader + mods into a Hades (Steam) folder, or removes exactly
# what a previous run installed.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\deploy.ps1 [-GameDir <dir>]
#              [-SelfTest] [-Demo | -Echo [-EchoDelayMs 120] [-EchoLossPct 0] [-EchoSnap]] [-Calibrate] [-MenuTest]
#              [-NoLoadout]   (with -Demo or -Echo: the offline test does not mirror the local loadout to the
#                            puppet, i.e. the "no remote loadout yet" path of a real network session)
#              [-SlotGuard] [-Goto RoomPreRun]   (goto: in the Online gamemode, switch from the House to that map once)
#              [-SaveTest [-SaveTestDelayS 8] [-SaveTestCount 1]]   (savetest: in the Online gamemode, N s after a House map
#                            loaded, re-enter it through the door function = the game's own save + load; count times)
#              [-Loopback guest|host [-LoopbackSource Profile2.sav] [-LoopbackPeers 1..3] [-LoopbackHz 60,144,90]
#                            [-LoopbackWeapons SpearWeapon,SwordWeapon,ShieldWeapon] [-LoopbackPatterns circle,eight,line]
#                            [-LoopbackTaps 0,900,0] [-LoopbackTapButtons 52,52,52 (52 attack, 55 Use)] [-LoopbackHolds 0,60,120 (ms held, 0 = one frame)]
#                            [-LoopbackStills 0,0,1 (1 = stand still)] [-LoopbackHeroFire (fakes send HeroFire per tap, 0.4.1) [-LoopbackFireWeapons ,,ShieldWeaponRush (weapon named in it; default: its weapon)]]
#                            [-LoopbackSaveDelayMs 8000 (guest role: the fake host answers the save request that much later)] [-LoopbackEvents "leave:B@40;join:B@55;hp:A@25=20;dead:C@45;alive:C@70"]]
#                            (loopback: this game plays a session against up to 3 in-process fake players on 127.0.0.1;
#                            guest = fake player A is the host: receive, verify, store and load its copy of LoopbackSource
#                            (read only), B/C are further guests; host = the fake guests verify the save this game sends;
#                            every fake player sends its own loadout, HeroSnaps and input at its own frame rate)
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\deploy.ps1 -Uninstall [-GameDir <dir>]
#
# The same script is shipped as install.ps1 inside the zip made by
# tools\package.ps1. It runs in one of two modes:
#   * repository mode (default): files come from the build outputs
#     (upstream\*\bin, native\build\bin\<Config>, mod\HadesOnline);
#   * package mode: the script's folder contains loader\ and Mods\ (the zip
#     layout), or -SourceDir points to such a folder.
#
# Layout written (both renderer folders get the loader):
#   <Game>\x64\Xinput9_1_0.dll, <Game>\x64\HadesModCore.dll        (HadesModLoader)
#   <Game>\x64Vk\Xinput9_1_0.dll, <Game>\x64Vk\HadesModCore.dll
#   <Game>\Content\Mods\TN_MainMenuAPI\*                          (HadesMainMenuAPI bin)
#   <Game>\Content\Mods\HadesOnline\HadesOnline.dll + mod\HadesOnline\** (init.lua, config.lua,
#                                                                  meta.sjson, scripts\coop\**, scripts\net\**)
#              [-Diag ""|noguard]   (diag: log every weapon/door function and local-loadout change; "noguard" also turns
#                            the puppet interaction gate OFF, to reproduce 0.3.0 defects A/B)
#              [-PuppetPos "12:door:391697 30:kit:BowWeapon"]   (puppetpos: teleport the PUPPET onto objects after a
#                            map load, seconds from the load; door:<id> | kit:<WeaponName> | id:<id>)
#              [-SteamTest [-SteamTestInvite]] [-SteamTestPendingJoin "<lobby id>@<s>"] [-LobbyPrivate] [-Lobby <id>]
#                            (0.5.0: steamtest.flag "selftest=1": the one-PC Steam self-test at the main menu - API, relay,
#                            lobby, SteamTransport loopback to the own SteamID, gate; invite=1 also opens the invite dialog;
#                            "pendingjoin=id@s": a join request s seconds after the first map load; -SteamTest* always adds
#                            lobbyprivate.flag = every lobby PRIVATE, no rich presence; -Lobby: lobby.flag = join that lobby)
#              [-LoopbackNoAutoJoin] (loopback host: the fakes join only through events; event joinlater:A@s=ms connects
#                            natively ms later from a timer thread, i.e. also while this game is paused or minimised)
#              [-MenuTestStartS <s>] (menutest: press "Start game" s seconds after Host / the loopback button)
#              [-MultiInstance] [-Instance2MenuTest] [-Instance2Diag ""]   (M2 stage 0: multiinstance.flag lets a second
#                            game start on this PC (hd.ps1 start -Instance 2); it is guest-only and reads <name>.2.flag:
#                            -Instance2MenuTest = menutest.2.flag "join" (instance 2 opens the Online page and joins
#                            127.0.0.1), -Instance2Diag = diag.2.flag)
#              [-Autopilot "rooms=5 runs=2 die=1 start=8 jump=A_Boss01"] [-Instance2DevDown "room=2 delay=6 weapon=SwordWeapon gates=1"]
#                            (M2 stage 1 dev, scripts/net/DevAutopilot.lua: autopilot.flag drives the host through
#                            runs - StartOver, Kill() the required enemies, remove the reward, use a door, KillHero
#                            after N rooms; devdown.2.flag: the guest instance downs its hero in the Nth followed room,
#                            takes a weapon in the courtyard, and calls the gated map-change functions)
#   <Game>\Content\Mods\HadesOnline\{selftest,demo,echo,noloadout,calibrate,menutest,slotguard,goto,savetest,loopback,diag,puppetpos}.flag
#                                                                  (dev switches, only if asked)
#   Every dev switch except selftest also turns on the native save-slot guard (slot 1 is never written).
#   <Game>\Content\Mods\HadesOnline.deploy-manifest.json           (what we installed; used by -Uninstall)
#
# M1: TN_CoopMod is no longer deployed (its code is merged into HadesOnline,
# DESIGN.md 6.1 decision 3). A previous deployment that contains it is removed
# through its manifest before installing, so the old files and the folders we
# created for them disappear.
#
# Safety rules: never overwrite or delete a file we did not install. If a target
# file already exists and is not listed in our manifest, nothing is copied and the
# script stops. -Uninstall removes only manifest files (and directories we created,
# if they are empty afterwards). The script refuses to run while Hades.exe runs.
[CmdletBinding()]
param(
    [string]$GameDir = '',
    [switch]$Uninstall,
    [switch]$SelfTest,
    [switch]$Demo,
    [switch]$Echo,
    [int]$EchoDelayMs = 120,
    [int]$EchoLossPct = 0,
    [switch]$EchoSnap,
    [switch]$NoLoadout,
    [switch]$SlotGuard,
    [string]$Goto = '',
    [switch]$Calibrate,
    [switch]$MenuTest,
    [switch]$SaveTest,
    [int]$SaveTestDelayS = 8,
    [int]$SaveTestCount = 1,
    [ValidateSet('', 'guest', 'host')]
    [string]$Loopback = '',
    [ValidatePattern('^Profile[1-4](_Temp)?\.sav$')]
    [string]$LoopbackSource = 'Profile2.sav',
    [ValidateRange(1, 3)]
    [int]$LoopbackPeers = 1,
    [ValidatePattern('^\d+(,\d+){0,2}$')]
    [string]$LoopbackHz = '60,144,90',
    [ValidatePattern('^\w+(,\w+){0,2}$')]
    [string]$LoopbackWeapons = 'SpearWeapon,SwordWeapon,ShieldWeapon',
    [ValidatePattern('^\w+(,\w+){0,2}$')]
    [string]$LoopbackPatterns = 'circle,eight,line',
    [ValidatePattern('^\d+(,\d+){0,2}$')]
    [string]$LoopbackTaps = '0,900,0',
    [ValidatePattern('^\d+(,\d+){0,2}$')]
    [string]$LoopbackTapButtons = '52,52,52',
    [ValidatePattern('^\d+(,\d+){0,2}$')]
    [string]$LoopbackHolds = '0,0,0',
    [ValidatePattern('^[01](,[01]){0,2}$')]
    [string]$LoopbackStills = '0,0,0',
    [switch]$LoopbackHeroFire,
    [ValidatePattern('^([\w:]*)(,[\w:]*){0,2}$')]
    [string]$LoopbackFireWeapons = '',
    [int]$LoopbackSaveDelayMs = 0,
    [ValidatePattern('^([a-z]+:[A-C]@\d+(=\d+)?;?)*$')]
    [string]$LoopbackEvents = '',
    [AllowEmptyString()][string]$Diag = $null,
    [string]$PuppetPos = '',
    [switch]$SteamTest,
    [switch]$SteamTestInvite,
    [ValidatePattern('^(\d*@\d+)?$')]
    [string]$SteamTestPendingJoin = '',
    [switch]$LobbyPrivate,
    [ValidatePattern('^\d*$')]
    [string]$Lobby = '',
    [switch]$LoopbackNoAutoJoin,
    [switch]$MultiInstance,
    [switch]$Instance2MenuTest,
    [AllowEmptyString()][string]$Instance2Diag = $null,
    [ValidatePattern('^[A-Za-z0-9_=@ ]*$')]
    [string]$Autopilot = '',
    [ValidatePattern('^[a-z0-9= ]*$')]
    [string]$Instance2DevDown = '',
    [int]$MenuTestStartS = 0,
    [string]$SourceDir = '',
    [switch]$NoUpdate,     # package mode: install this folder's version, do not look on GitHub for a newer one
    [ValidateSet('Release', 'Debug', 'RelWithDebInfo')]
    [string]$Config = 'Release'
)

$ErrorActionPreference = 'Stop'

if ($Demo -and $Echo) { throw '-Demo and -Echo are exclusive (demo.flag wins in the game)' }
if ($NoLoadout -and -not ($Demo -or $Echo)) {
    Write-Warning '-NoLoadout only changes the offline test (-Demo or -Echo); alone it only arms the save-slot guard'
}

function Find-HadesDir {
    $candidates = @('C:\Program Files (x86)\Steam\steamapps\common\Hades')
    try {
        $steam = (Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -Name SteamPath -ErrorAction Stop).SteamPath
        if ($steam) {
            $candidates += (Join-Path $steam 'steamapps\common\Hades')
            $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
            if (Test-Path -LiteralPath $vdf) {
                foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw), '"path"\s+"([^"]+)"')) {
                    $candidates += (Join-Path ($m.Groups[1].Value -replace '\\\\', '\') 'steamapps\common\Hades')
                }
            }
        }
    } catch { }
    foreach ($c in $candidates) { if (Test-Path -LiteralPath (Join-Path $c 'x64\Hades.exe')) { return $c } }
    return $null
}

# 0.6.11: install.cmd started from inside the zip (Windows runs it from a temp copy without the rest of the
# package): say so instead of a missing-file error
$isPackage = (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'loader')) -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'Mods'))
$isRepo = Test-Path -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'native\CMakeLists.txt')
if (-not $SourceDir -and -not $isPackage -and -not $isRepo) {
    Write-Host '请先把整个 zip 解压到一个文件夹，再双击解压出来的 install.cmd（不能在 zip 里面直接运行）。' -ForegroundColor Red
    Write-Host 'Unzip the whole package into a folder first, then run install.cmd from there (not from inside the zip).' -ForegroundColor Red
    throw "the package's loader\ and Mods\ folders are not next to install.ps1 ($PSScriptRoot)"
}

if (-not $GameDir) {
    $GameDir = Find-HadesDir
    if (-not $GameDir) {
        Write-Host '找不到 Hades 的游戏文件夹。请用：install.cmd -GameDir "D:\SteamLibrary\steamapps\common\Hades"' -ForegroundColor Red
        throw 'Hades folder not found; pass -GameDir "<...>\steamapps\common\Hades"'
    }
}
$GameDir = (Resolve-Path -LiteralPath $GameDir).Path.TrimEnd('\')
$modsDir = Join-Path $GameDir 'Content\Mods'
$manifestPath = Join-Path $modsDir 'HadesOnline.deploy-manifest.json'
Write-Host "game folder: $GameDir"

foreach ($probe in 'x64\Hades.exe', 'x64Vk\Hades.exe', 'Content\Scripts\Main.lua') {
    if (-not (Test-Path (Join-Path $GameDir $probe))) { throw "$GameDir does not look like a Hades install (missing $probe)" }
}
$running = Get-Process -Name Hades -ErrorAction SilentlyContinue
if ($running) {
    Write-Host 'Hades 正在运行，请先关闭游戏再安装。' -ForegroundColor Red
    throw "Hades is running (pid $($running.Id -join ', ')); close it first"
}

function Get-Sha256([string]$path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash }

# 0.6.11: the version in a meta.sjson (the installed one and the package's)
function Get-ModVersion([string]$meta) {
    if (-not (Test-Path -LiteralPath $meta)) { return $null }
    $m = [regex]::Match((Get-Content -LiteralPath $meta -Raw), 'Version\s*=\s*"([^"]+)"')
    if ($m.Success) { return $m.Groups[1].Value } else { return $null }
}
$installedVersion = Get-ModVersion (Join-Path $modsDir 'HadesOnline\meta.sjson')

# 0.6.11: a manifest that cannot be read (cut off, edited) counts as none; it is kept as *.bad
$script:manifestBad = $false
function Read-Manifest {
    if (-not (Test-Path -LiteralPath $manifestPath)) { return $null }
    try {
        $m = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if (-not $m -or -not $m.files) { throw 'no file list in it' }
        return $m
    } catch {
        $script:manifestBad = $true
        Write-Warning "the install record $manifestPath cannot be read ($_): treated as missing"
        return $null
    }
}

function Remove-Installed($manifest) {
    $removed = 0
    foreach ($f in @($manifest.files)) {
        $full = Join-Path $GameDir $f.path
        if (Test-Path -LiteralPath $full) {
            if ((Get-Sha256 $full) -ne $f.sha256) {
                Write-Warning "removing $($f.path) although it changed since install"
            }
            Remove-Item -LiteralPath $full -Force
            $removed++
        }
    }
    if (Test-Path -LiteralPath $manifestPath) { Remove-Item -LiteralPath $manifestPath -Force }
    # Directories we created, deepest first, only if empty now.
    $dirs = @($manifest.createdDirs) | Sort-Object { $_.Length } -Descending
    foreach ($d in $dirs) {
        $full = Join-Path $GameDir $d
        if (Test-Path -LiteralPath $full) {
            if (@(Get-ChildItem -LiteralPath $full -Force).Count -eq 0) {
                Remove-Item -LiteralPath $full -Force
            } else {
                Write-Warning "kept $d (not empty: $((Get-ChildItem -LiteralPath $full -Force | Select-Object -ExpandProperty Name) -join ', '))"
            }
        }
    }
    Write-Host "removed $removed file(s)"
}

$existing = Read-Manifest

if ($Uninstall) {
    if (-not $existing) {
        if (Test-Path -LiteralPath (Join-Path $modsDir 'HadesOnline')) {
            Write-Host '没有找到安装记录：请先运行新版的 install.cmd（它会接管旧文件），再运行 uninstall.cmd。' -ForegroundColor Yellow
            Write-Host 'No install record: run install.cmd of the new package first (it takes the old files over), then uninstall.cmd.' -ForegroundColor Yellow
        }
        Write-Host "nothing to uninstall (no $manifestPath)"; return
    }
    Remove-Installed $existing
    Write-Host '卸载完成。' -ForegroundColor Green
    Write-Host 'uninstall OK' -ForegroundColor Green
    return
}

# ---------------------------------------------------------------- newest release (package mode)
# 0.6.13: install.cmd installs the NEWEST release: it reads the version on the repository's main branch; if that is newer
# than this folder's version, that release's zip is downloaded,
# unpacked next to this folder and ITS installer runs (-NoUpdate). No network, GitHub not reachable, or nothing
# newer: this folder's version is installed as before. Never with dev switches or -SourceDir; off with -NoUpdate.
$UpdateRepo = 'pruderior/hades-online'
$devAsked = @($PSBoundParameters.Keys | Where-Object { $_ -notin 'GameDir', 'Verbose', 'Debug', 'Config' }).Count -gt 0
if ($isPackage -and -not $NoUpdate -and -not $devAsked) {
    $localVersion = Get-ModVersion (Join-Path $PSScriptRoot 'Mods\HadesOnline\meta.sjson')
    $updateDir = $null
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Write-Host "正在检查最新版本 / checking GitHub for the newest release (this folder: $localVersion) ..."
        # (not the GitHub API: it allows few anonymous requests per hour and address. The version on the main
        # branch names the newest release; its zip has a fixed address.)
        $meta = Invoke-WebRequest -Uri "https://raw.githubusercontent.com/$UpdateRepo/main/mod/HadesOnline/meta.sjson" -UseBasicParsing -Headers @{ 'User-Agent' = 'HadesOnline-installer' } -TimeoutSec 15
        $best = $null
        if ([string]$meta.Content -match 'Version\s*=\s*"(\d+\.\d+\.\d+)"') { $best = [pscustomobject]@{ Version = [version]$Matches[1] } }
        if ($best -and $localVersion -and $best.Version -gt [version]$localVersion) {
            $url = "https://github.com/$UpdateRepo/releases/download/v$($best.Version)/HadesOnline-$($best.Version).zip"
            $dlRoot = Join-Path (Split-Path -Parent $PSScriptRoot) "HadesOnline-$($best.Version)"
            if (Test-Path -LiteralPath $dlRoot) { $dlRoot = Join-Path $env:TEMP ("HadesOnline-$($best.Version)-" + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
            $zip = "$dlRoot.download.zip"
            Write-Host "发现新版本 $($best.Version)，正在下载 / newer release $($best.Version): downloading ..." -ForegroundColor Yellow
            Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -Headers @{ 'User-Agent' = 'HadesOnline-installer' } -TimeoutSec 120
            $tmp = "$dlRoot.unzip"
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
            Expand-Archive -LiteralPath $zip -DestinationPath $tmp
            Remove-Item -LiteralPath $zip -Force
            $inner = Get-ChildItem -LiteralPath $tmp -Recurse -Filter install.ps1 -File | Select-Object -First 1
            if (-not $inner -or -not (Test-Path -LiteralPath (Join-Path $inner.DirectoryName 'Mods\HadesOnline\meta.sjson'))) { throw 'the downloaded package has no installer' }
            Move-Item -LiteralPath $inner.DirectoryName -Destination $dlRoot
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host "新版本已解压到 / unpacked to $dlRoot ; 开始安装 / installing it"
            $updateDir = $dlRoot
        } else {
            Write-Host "已是最新 / nothing newer on GitHub (newest there: $(if ($best) { $best.Version } else { 'none found' }))"
        }
    } catch {
        Write-Warning "无法从 GitHub 获取最新版本，改为安装本文件夹里的 $localVersion / could not get the newest release from GitHub ($_): installing this folder's $localVersion"
    }
    if ($updateDir) {
        # (outside the try: a failure of that installer is its own, not a reason to install the older one)
        $innerScript = Join-Path $updateDir 'install.ps1'
        $innerArgs = @{ GameDir = $GameDir }
        if ((Get-Command $innerScript).Parameters.ContainsKey('NoUpdate')) { $innerArgs.NoUpdate = $true }
        & $innerScript @innerArgs
        return
    }
}

# ---------------------------------------------------------------- sources
if (-not $SourceDir -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'loader')) -and
    (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'Mods'))) {
    $SourceDir = $PSScriptRoot
}
if ($SourceDir) {
    $SourceDir = (Resolve-Path -LiteralPath $SourceDir).Path
    Write-Host "package mode: files from $SourceDir"
    $loaderBin = Join-Path $SourceDir 'loader'
    $menuApiDir = Join-Path $SourceDir 'Mods\TN_MainMenuAPI'
    $onlineDll = Join-Path $SourceDir 'Mods\HadesOnline\HadesOnline.dll'
    $onlineDir = Join-Path $SourceDir 'Mods\HadesOnline'
} else {
    $root = Split-Path -Parent $PSScriptRoot
    Write-Host "repository mode: files from $root"
    $loaderBin = Join-Path $root 'upstream\HadesModLoader\bin'
    $menuApiDir = Join-Path $root 'upstream\HadesMainMenuAPI\bin'
    $onlineDll = Join-Path $root "native\build\bin\$Config\HadesOnline.dll"
    $onlineDir = Join-Path $root 'mod\HadesOnline'
}

# ---------------------------------------------------------------- plan
$plan = New-Object System.Collections.Generic.List[object]
function Add-File([string]$src, [string]$destRel) {
    if (-not (Test-Path -LiteralPath $src)) { throw "missing $src (run tools\build.ps1)" }
    foreach ($p in $plan) { if ($p.Dest -ieq $destRel) { return } }
    $plan.Add([pscustomobject]@{ Src = $src; Dest = $destRel })
}
function Add-Tree([string]$srcDir, [string]$destRel, [string[]]$exclude = @()) {
    if (-not (Test-Path -LiteralPath $srcDir)) { throw "missing $srcDir (run tools\build.ps1)" }
    $base = (Resolve-Path -LiteralPath $srcDir).Path.TrimEnd('\')
    foreach ($f in Get-ChildItem -LiteralPath $base -Recurse -File) {
        if ($exclude -contains $f.Name -or $f.Name -like '*.flag') { continue }
        Add-File $f.FullName (Join-Path $destRel $f.FullName.Substring($base.Length + 1))
    }
}

foreach ($variant in 'x64', 'x64Vk') {
    Add-File (Join-Path $loaderBin 'Xinput9_1_0.dll') "$variant\Xinput9_1_0.dll"
    Add-File (Join-Path $loaderBin 'HadesModCore.dll') "$variant\HadesModCore.dll"
}
Add-Tree $menuApiDir 'Content\Mods\TN_MainMenuAPI'
Add-File $onlineDll 'Content\Mods\HadesOnline\HadesOnline.dll'
# The mod tree; *.flag files are dev switches and only come from the switches below.
Add-Tree $onlineDir 'Content\Mods\HadesOnline' @('selftest.flag', 'demo.flag', 'echo.flag', 'calibrate.flag', 'menutest.flag', 'slotguard.flag', 'goto.flag', 'savetest.flag', 'noloadout.flag', 'loopback.flag', 'diag.flag', 'puppetpos.flag', 'steamtest.flag', 'lobbyprivate.flag', 'lobby.flag')

$flags = [ordered]@{}
if ($SelfTest) { $flags['selftest'] = 'run the HadesOnline loopback self-test once per game start' }
if ($Demo) { $flags['demo'] = 'demo driver feeds the puppet''s virtual gamepad slot (dev switch)' }
if ($Echo) { $flags['echo'] = "delay_ms=$EchoDelayMs loss_pct=$EchoLossPct port=27019" + $(if ($EchoSnap) { ' snap=1' } else { '' }) }
if ($NoLoadout) { $flags['noloadout'] = 'offline test: the puppet does NOT mirror the local loadout (no remote loadout, dev switch)' }
if ($Goto) { $flags['goto'] = $Goto }
if ($SlotGuard) { $flags['slotguard'] = 'dev save-slot guard only (also implied by every other dev switch)' }
if ($Calibrate) { $flags['calibrate'] = 'log slot 0 gamepad changes and synthesized frames (dev switch)' }
if ($SaveTest) { $flags['savetest'] = "delay_s=$SaveTestDelayS count=$SaveTestCount (dev switch: re-enter the House map through the door function = save + load)" }
if ($Loopback) {
    if ($Loopback -eq 'guest' -and $LoopbackSource -match '^Profile1') { throw 'slot 1 is the real save: -LoopbackSource must not be Profile1*' }
    $port = if ($Loopback -eq 'guest') { 27018 } else { 27016 }
    $flags['loopback'] = "role=$Loopback port=$port source=$LoopbackSource peers=$LoopbackPeers hz=$LoopbackHz weapons=$LoopbackWeapons patterns=$LoopbackPatterns taps=$LoopbackTaps tapbuttons=$LoopbackTapButtons holds=$LoopbackHolds stills=$LoopbackStills" + $(if ($LoopbackHeroFire) { ' herofire=1' } else { '' }) + $(if ($LoopbackFireWeapons) { " firew=$LoopbackFireWeapons" } else { '' }) + $(if ($LoopbackSaveDelayMs -gt 0) { " savedelay=$LoopbackSaveDelayMs" } else { '' }) + $(if ($LoopbackEvents) { " events=$LoopbackEvents" } else { '' }) + $(if ($LoopbackNoAutoJoin) { ' autojoin=0' } else { '' })
}
if ($PSBoundParameters.ContainsKey('Diag')) { $flags['diag'] = "diag $Diag (dev switch: weapon/door/use logging)" }
if ($PuppetPos) {
    if ($PuppetPos -notmatch '^(\s*\d+:(door|kit|id):[\w]+\s*)+$') { throw "-PuppetPos: steps like '12:door:391697 30:kit:BowWeapon'" }
    $flags['puppetpos'] = $PuppetPos
}
if ($MenuTest) { $flags['menutest'] = 'open the Online page and press Host once, without input (dev switch)' + $(if ($MenuTestStartS -gt 0) { " start=$MenuTestStartS" } else { '' }) }
if ($SteamTest -or $SteamTestPendingJoin) {
    $flags['steamtest'] = (@($(if ($SteamTest) { 'selftest=1' }), $(if ($SteamTestInvite) { 'invite=1' }), $(if ($SteamTestPendingJoin) { "pendingjoin=$SteamTestPendingJoin" })) | Where-Object { $_ }) -join ' '
    $LobbyPrivate = $true   # every lobby of an automated test is PRIVATE
}
if ($LobbyPrivate) { $flags['lobbyprivate'] = 'lobbies are created PRIVATE (invite only, invisible to friends), no rich presence (dev switch)' }
if ($PSBoundParameters.ContainsKey('Lobby')) { $flags['lobby'] = $Lobby }
# M2 stage 0 (S5): a second game on this PC (tools\dev\hd.ps1 start -Instance 2) as a guest-only dev instance.
# Instance 2 reads <name>.2.flag instead of <name>.flag; its save guard (kill on slot 1) is always on.
if ($MultiInstance -or $Instance2MenuTest -or $PSBoundParameters.ContainsKey('Instance2Diag')) {
    $flags['multiinstance'] = 'a second game on this PC may start (instance 2+, guest-only, dev switch)'
}
if ($Instance2MenuTest) { $flags['menutest.2'] = 'join' }
if ($PSBoundParameters.ContainsKey('Instance2Diag')) { $flags['diag.2'] = "diag $Instance2Diag (instance 2)" }
if ($PSBoundParameters.ContainsKey('Autopilot')) { $flags['autopilot'] = $(if ($Autopilot) { $Autopilot } else { 'rooms=5 runs=2 die=1 start=8' }) }
if ($PSBoundParameters.ContainsKey('Instance2DevDown')) {
    $flags['multiinstance'] = 'a second game on this PC may start (instance 2+, guest-only, dev switch)'
    $flags['devdown.2'] = $(if ($Instance2DevDown) { $Instance2DevDown } else { 'room=2 delay=6' })
}

# ---------------------------------------------------------------- pre-flight
$newVersion = Get-ModVersion (Join-Path $onlineDir 'meta.sjson')
if ($installedVersion) { Write-Host "更新 / updating Hades Online: $installedVersion -> $newVersion" }
else { Write-Host "安装 / installing Hades Online $newVersion" }
$ours = @{}
if ($existing) { foreach ($f in @($existing.files)) { $ours[$f.path.ToLowerInvariant()] = $true } }
# 0.6.11: Hades Online files without an install record (the record was deleted, cut off or unreadable, or the
# files were copied by hand): the mod's own folder (Content\Mods\HadesOnline, used by nothing else) is moved to
# a backup before installing; any other file is taken over only if it is identical to this package's file
# (the loader and the menu API have been the same in every release). Anything else still stops the install.
$orphanModDir = (-not $existing) -and ((Test-Path -LiteralPath (Join-Path $modsDir 'HadesOnline\HadesOnline.dll')) -or
    (Test-Path -LiteralPath (Join-Path $modsDir 'HadesOnline\init.lua')))
$adopted = 0
$conflicts = @()
foreach ($p in $plan) {
    $full = Join-Path $GameDir $p.Dest
    if (-not (Test-Path -LiteralPath $full) -or $ours.ContainsKey($p.Dest.ToLowerInvariant())) { continue }
    if ($orphanModDir -and $p.Dest -like 'Content\Mods\HadesOnline\*') { continue }
    if ((Get-Sha256 $full) -eq (Get-Sha256 $p.Src)) { $adopted++; continue }
    $conflicts += $p.Dest
}
foreach ($name in $flags.Keys) {
    $flagRel = "Content\Mods\HadesOnline\$name.flag"
    if ($orphanModDir) { continue }
    if ((Test-Path -LiteralPath (Join-Path $GameDir $flagRel)) -and -not $ours.ContainsKey($flagRel.ToLowerInvariant())) { $conflicts += $flagRel }
}
if ($conflicts.Count -gt 0) {
    Write-Host '下面这些文件已经存在，但不是 Hades Online 安装的（可能是别的 mod 或别的 mod 加载器），为安全起见什么都没有改：' -ForegroundColor Red
    Write-Host 'These target files already exist and were not installed by this script:' -ForegroundColor Red
    $conflicts | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    Write-Host '先卸载那个 mod（或把这些文件移走），再运行 install.cmd。' -ForegroundColor Red
    throw 'refusing to overwrite files that are not ours; nothing was changed'
}
if ($adopted -gt 0) { Write-Host "taken over $adopted file(s) identical to this package's (an earlier install without its record)" }
if ($script:manifestBad -and (Test-Path -LiteralPath $manifestPath)) {
    Move-Item -LiteralPath $manifestPath -Destination "$manifestPath.bad" -Force
    Write-Host "the unreadable install record is kept as $manifestPath.bad"
}
if ($orphanModDir) {
    # next to the installer (package) or in build\ (repository); copied, not moved: it may be another drive
    $backupRoot = if ($SourceDir) { $SourceDir } else { Join-Path (Split-Path -Parent $PSScriptRoot) 'build' }
    $backup = Join-Path $backupRoot ('old-HadesOnline-' + $(if ($installedVersion) { $installedVersion } else { 'unknown' }) + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Force -Path $backup | Out-Null
    Copy-Item -Path (Join-Path $modsDir 'HadesOnline\*') -Destination $backup -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $modsDir 'HadesOnline') -Recurse -Force
    Write-Host "旧版 Hades Online（$(if ($installedVersion) { $installedVersion } else { '版本未知' })，没有安装记录）的文件已备份到：$backup" -ForegroundColor Yellow
    Write-Host "old Hades Online files without an install record: backed up to $backup" -ForegroundColor Yellow
}

# Remove the previous deployment first so files dropped from the plan disappear
# too (M0 deployments contain Content\Mods\TN_CoopMod).
if ($existing) {
    $oldCoop = @(@($existing.files) | Where-Object { $_.path -like 'Content\Mods\TN_CoopMod\*' }).Count
    Write-Host "removing previous deployment ($(@($existing.files).Count) files; $oldCoop of them TN_CoopMod)"
    Remove-Installed $existing
    if (Test-Path -LiteralPath (Join-Path $modsDir 'TN_CoopMod')) {
        Write-Warning 'Content\Mods\TN_CoopMod still exists (it contains files this script did not install); it would register Coop* functions twice - remove it by hand'
    }
}

# ---------------------------------------------------------------- install
$createdDirs = New-Object System.Collections.Generic.List[string]
if ($existing) {
    # Keep the record of directories an earlier run created (e.g. Content\Mods)
    # if they still exist, so -Uninstall can remove them later.
    foreach ($d in @($existing.createdDirs)) { if (Test-Path -LiteralPath (Join-Path $GameDir $d)) { $createdDirs.Add($d) } }
}
function Ensure-Dir([string]$rel) {
    $full = Join-Path $GameDir $rel
    if (Test-Path -LiteralPath $full) { return }
    $parent = Split-Path -Parent $rel
    if ($parent) { Ensure-Dir $parent }
    New-Item -ItemType Directory -Path $full | Out-Null
    $createdDirs.Add($rel)
}

$installed = New-Object System.Collections.Generic.List[object]
function Write-Manifest {
    $m = [pscustomobject]@{
        tool        = 'hades-online tools\deploy.ps1'
        installedAt = (Get-Date).ToString('s')
        gameDir     = $GameDir
        files       = $installed.ToArray()
        createdDirs = $createdDirs.ToArray()
    }
    $m | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
}

Ensure-Dir 'Content\Mods'
try {
    foreach ($p in $plan) {
        Ensure-Dir (Split-Path -Parent $p.Dest)
        $dest = Join-Path $GameDir $p.Dest
        Copy-Item -LiteralPath $p.Src -Destination $dest
        $installed.Add([pscustomobject]@{ path = $p.Dest; sha256 = (Get-Sha256 $dest) })
        Write-Manifest   # keep the manifest current, so a failure half-way can still be uninstalled
    }
    # 0.6.4: dev switches written by hand or by test scripts (menutest.3.flag, ...) are not in the
    # manifest; an install sets exactly the switches asked for, so every other *.flag goes
    Get-ChildItem -LiteralPath (Join-Path $GameDir 'Content\Mods\HadesOnline') -Filter '*.flag' -File -ErrorAction SilentlyContinue |
        Where-Object { -not $flags.Contains($_.BaseName) } | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Force
            Write-Host "removed leftover dev switch $($_.Name)"
        }
    foreach ($name in $flags.Keys) {
        $flagRel = "Content\Mods\HadesOnline\$name.flag"
        $dest = Join-Path $GameDir $flagRel
        Set-Content -LiteralPath $dest -Value $flags[$name] -Encoding ASCII
        $installed.Add([pscustomobject]@{ path = $flagRel; sha256 = (Get-Sha256 $dest) })
    }
    Write-Manifest
} catch {
    Write-Manifest
    Write-Host "install failed: $_ ; run deploy.ps1 -Uninstall to roll back" -ForegroundColor Red
    throw
}

Write-Host "installed $($installed.Count) file(s) into $GameDir"
foreach ($i in $installed) { Write-Verbose "  $($i.path)" }
if ($flags.Count) { Write-Host "dev switches ON: $(($flags.Keys | ForEach-Object { "$_.flag" }) -join ', ')" -ForegroundColor Yellow }
else { Write-Host 'dev switches: none' }
Write-Host "manifest: $manifestPath"
if (-not $flags.Count) { Write-Host "安装完成：Hades Online $newVersion。" -ForegroundColor Green }
Write-Host 'deploy OK' -ForegroundColor Green
