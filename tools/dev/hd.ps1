# Hades Online - MIT License, Copyright (c) Hades Online contributors
#
# Dev-only test helper (one PC). See HadesDev.cs.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\dev\hd.ps1 start [-Vk] [-Steam] [-GameArgs "+connect_lobby 1"]
#                                         start the game (x64 or x64Vk), print pid; -Steam: through steam.exe -applaunch 1145360
#                                         (the game gets the Steam API only this way: a direct start has none)
#   ... hd.ps1 capture -Out <file.jpg|png> [-Scale 0.25] [-Full]
#   ... hd.ps1 fg | windows
#   ... hd.ps1 focus | minimize           window calls only (no input): Hades to the front / to the background
#   ... hd.ps1 script -File <steps.txt>  |  -Steps "move 0.5 0.5","click"
#   ... hd.ps1 close                      WM_CLOSE to the Hades window (clean shutdown)
# Input is sent only while the Hades process owns the foreground window
# (checked before every single event).
param(
    [Parameter(Position = 0, Mandatory = $true)][string]$Cmd,
    [int]$HadesPid = 0,
    [string]$Out = '',
    [double]$Scale = 0.25,
    [switch]$Full,
    [string]$File = '',
    [string[]]$Steps = @(),
    [switch]$Vk,
    [switch]$Steam,        # start: through Steam (steam.exe -applaunch 1145360), so the game gets the Steam API
    [string]$GameArgs = ''  # start: extra command-line arguments for the game (e.g. "+connect_lobby 123")
)
$ErrorActionPreference = 'Stop'
Add-Type -Path (Join-Path $PSScriptRoot 'HadesDev.cs') -ReferencedAssemblies System.Drawing

$game = 'C:\Program Files (x86)\Steam\steamapps\common\Hades'

if ($Cmd -eq 'start') {
    $running = Get-Process -Name Hades -ErrorAction SilentlyContinue
    if ($running) { throw "Hades already runs (pid $($running.Id -join ','))" }
    if ($Steam) {
        # read-only: where steam.exe is (HKCU\Software\Valve\Steam SteamExe); Steam starts the game with its
        # own launch options; extra arguments follow -applaunch <appid>
        $steamExe = (Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -Name SteamExe -ErrorAction Stop).SteamExe
        $argList = @('-applaunch', '1145360')
        if ($GameArgs) { $argList += ($GameArgs -split ' ') }
        Start-Process -FilePath $steamExe -ArgumentList $argList | Out-Null
        $deadline = (Get-Date).AddSeconds(150)
        while ((Get-Date) -lt $deadline -and -not (Get-Process -Name Hades -ErrorAction SilentlyContinue)) { Start-Sleep -Milliseconds 500 }
        $h = @(Get-Process -Name Hades -ErrorAction SilentlyContinue)
        if ($h.Count -eq 0) { throw 'Steam did not start Hades within 150 s' }
        Write-Output "started through Steam: pid $($h[0].Id) ($steamExe -applaunch 1145360 $GameArgs)"
        return
    }
    $dir = Join-Path $game ($(if ($Vk) { 'x64Vk' } else { 'x64' }))
    $sp = @{ FilePath = (Join-Path $dir 'Hades.exe'); WorkingDirectory = $dir; PassThru = $true }
    if ($GameArgs) { $sp.ArgumentList = ($GameArgs -split ' ') }
    $p = Start-Process @sp
    Write-Output "started pid $($p.Id) from $dir $GameArgs"
    return
}

if ($HadesPid -eq 0) {
    $procs = @(Get-Process -Name Hades -ErrorAction SilentlyContinue)
    if ($procs.Count -ne 1) { throw "expected exactly one Hades process, found $($procs.Count); pass -HadesPid" }
    $HadesPid = $procs[0].Id
}

switch ($Cmd) {
    'capture' { [HadesDev]::Capture($HadesPid, $Out, $Scale, [bool]$Full) }
    'fg' { [HadesDev]::Foreground() }
    'focus' { [HadesDev]::Focus($HadesPid) }        # window call only: bring Hades to the front
    'minimize' { [HadesDev]::Minimize($HadesPid) }  # window call only: send Hades to the background
    'windows' { [HadesDev]::ListWindows($HadesPid) }
    'script' {
        # -Steps through "powershell -File" arrives as one string: ';' or ',' separate steps.
        $lines = if ($File) { Get-Content -LiteralPath $File } else { @($Steps | ForEach-Object { $_ -split '[;,]' }) }
        [HadesDev]::RunScript($HadesPid, [string[]]$lines)
    }
    'close' {
        $p = Get-Process -Id $HadesPid
        if ($p.CloseMainWindow()) { Write-Output "WM_CLOSE sent to pid $HadesPid" } else { Write-Output "no main window for pid $HadesPid" }
    }
    default { throw "unknown command $Cmd" }
}
