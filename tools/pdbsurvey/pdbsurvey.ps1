# Offline PDB survey (read-only). Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File pdbsurvey.ps1 [-Dll <path>] [-Out <dir>] [-Types a,b,c]
# Writes: all_symbols.tsv (Rva, Size, Tag, Name, Signature-for-functions-on-demand), types.txt (UDT layouts)
param(
    [string]$Dll = 'C:\Program Files (x86)\Steam\steamapps\common\Hades\x64\EngineWin64s.dll',
    [string]$Out = (Join-Path $PSScriptRoot 'out\x64'),
    [string[]]$Types = @('sgg::GamePadHandler','sgg::InputHandler','sgg::KeyboardHandler','sgg::MouseHandler',
                         'sgg::Player','sgg::PlayerAI','sgg::PlayerManager','sgg::InputManager'),
    [string]$TypeMask = '',
    [string]$DataMask = '',
    [string]$OutName = 'types.txt',
    [switch]$NoAll
)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition (Get-Content -Raw (Join-Path $PSScriptRoot 'PdbSurvey.cs'))
New-Item -ItemType Directory -Force $Out | Out-Null

$r = [PdbSurvey]::Init($Dll, [uint64]0x180000000)
Write-Host $r
$r | Out-File -Encoding utf8 (Join-Path $Out 'load.txt')
if (-not $r.StartsWith('OK')) { exit 1 }

if (-not $NoAll) {
    $all = [PdbSurvey]::EnumSymbols('*')
    Write-Host ("symbols: " + $all.Count)
    $sb = New-Object System.Text.StringBuilder
    foreach ($s in $all) {
        $sig = ''
        if ($s.Tag -eq 5) { $sig = [PdbSurvey]::FuncSig($s.TypeIndex) }
        [void]$sb.AppendLine(("{0:X8}`t{1:X}`t{2}`t{3}`t{4}" -f $s.Rva, $s.Size, $s.Tag, $s.Name, $sig))
    }
    [IO.File]::WriteAllText((Join-Path $Out 'all_symbols.tsv'), $sb.ToString(), [Text.Encoding]::UTF8)
}

# UDT layouts
$tsb = New-Object System.Text.StringBuilder
foreach ($t in ($Types | ForEach-Object { $_.Split(",") })) {
    $hits = [PdbSurvey]::EnumTypes($t)
    $udts = @($hits | Where-Object { $_.Tag -eq 11 -and $_.Name -eq $t })
    if ($udts.Count -eq 0) { [void]$tsb.AppendLine("== $t : NOT FOUND as UDT (hits=$($hits.Count))"); continue }
    $seen = @{}
    foreach ($u in $udts) {
        $lay = [PdbSurvey]::Layout($u.TypeIndex)
        if ($seen.ContainsKey($lay)) { continue }; $seen[$lay] = 1
        [void]$tsb.AppendLine("== $t (typeIndex $($u.TypeIndex))"); [void]$tsb.AppendLine($lay)
    }
}
if ($TypeMask) {
    foreach ($m in $TypeMask.Split(';')) {
        foreach ($h in [PdbSurvey]::EnumTypes($m)) {
            if ($h.Tag -eq 11) { [void]$tsb.AppendLine("== mask $m -> $($h.Name)"); [void]$tsb.AppendLine([PdbSurvey]::Layout($h.TypeIndex)) }
            elseif ($h.Tag -eq 12) { [void]$tsb.AppendLine([PdbSurvey]::EnumValues($h.TypeIndex)) }
        }
    }
}
if ($DataMask) {
    foreach ($m in $DataMask.Split(';')) {
        foreach ($s in [PdbSurvey]::EnumSymbols($m)) {
            if ($s.Tag -eq 7) { [void]$tsb.AppendLine(("GLOBAL {0} rva=0x{1:X} size=0x{2:X} type={3}" -f $s.Name, $s.Rva, $s.Size, [PdbSurvey]::TypeName($s.TypeIndex))) }
        }
    }
}
[IO.File]::WriteAllText((Join-Path $Out $OutName), $tsb.ToString(), [Text.Encoding]::UTF8)
[PdbSurvey]::Cleanup()
Write-Host "done -> $Out"
