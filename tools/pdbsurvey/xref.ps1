# Static xref of selected symbols (read-only). Requires out\<variant>\all_symbols.tsv from pdbsurvey.ps1.
#   powershell -NoProfile -ExecutionPolicy Bypass -File xref.ps1 [-Dll <path>] [-Out <dir>] [-Names a;b;c]
param(
    [string]$Dll = 'C:\Program Files (x86)\Steam\steamapps\common\Hades\x64\EngineWin64s.dll',
    [string]$Out = (Join-Path $PSScriptRoot 'out\x64'),
    [string]$Names = ''
)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition (Get-Content -Raw (Join-Path $PSScriptRoot 'XRef.cs'))
$tsv = Join-Path $Out 'all_symbols.tsv'
Write-Host ([XRef]::Load($Dll, $tsv))
if (-not $Names) {
    $Names = @(
        'getBoolForCurrentStateSDL','getBoolForPreviousStateSDL','getFloatForCurrentStateSDL','getFloatForPreviousStateSDL',
        'getBoolForCurrentStateTF','getBoolForPreviousStateTF','getAnyKeyDownInCurrentState','getAnyKeyDownInCurrentStateTF',
        'setBoolForCurrentState','setFloatForCurrentState','gamePadConnectedForIndex','getGamePadNameForIndex',
        'sgg::GamePadHandler::Handle','sgg::GamePadHandler::ResetValues','sgg::GamePadHandler::GetStickValue',
        'sgg::GamePadHandler::GetPreviousStickValue','sgg::GamePadHandler::CheckDirectionsAndApplyDeadZone',
        'sgg::InputHandler::HandleInput','sgg::InputHandler::GetState','sgg::InputHandler::HandleCursor','sgg::InputHandler::GetDirection',
        'sgg::InputHandler::InputHandler','sgg::InputHandler::FreeFormSelect',
        'sgg::Player::HandleInput','sgg::PlayerManager::HandleInput','sgg::PlayerManager::AssignController','sgg::PlayerManager::AddPlayer',
        'sgg::PlayerUnitInput::HandleInput','sgg::PlayerUnitInput::CheckWeaponControl','sgg::PlayerUnitInput::DirectMovement',
        'sgg::PlayerUnitInput::AttemptFireWeapon','sgg::PlayerUnitInput::ReticleMovement','sgg::PlayerUnitInput::CheckWeaponInput',
        'sgg::PlayerUnitInput::CalcTargetInfo','sgg::PlayerUnitInput::UpdateLock',
        'sgg::Unit::MoveInput','sgg::Weapon::RequestFire','sgg::Weapon::Fire',
        'sgg::InputSystemImplSDL::Update','sgg::GamePadState::Update','sgg::GamePadState::ReadButtons','sgg::KeyBoardState::Update',
        'InputSystemImpl::Update','initializeInputSystem','initInputSystemSDL',
        'mGamepadSate','pInputSystem','mKeyboardState','sgg::PlayerManager::INSTANCE','sgg::InputHandler::MouseControllerIndex',
        'sgg::GamePad::s_gamePads','sgg::ConfigOptions::UseNativeGaInput','sgg::ConfigOptions::UseNativeGaInputNoControllers',
        'sgg::ConfigOptions::IgnoreGamepads'
    ) -join ';'
}
$want = @{}; foreach ($n in $Names.Split(';')) { $want[$n] = 1 }
$targets = New-Object 'System.Collections.Generic.Dictionary[uint64,string]'
foreach ($line in [IO.File]::ReadLines($tsv)) {
    $p = $line.Split("`t")
    if ($p.Length -ge 4 -and $want.ContainsKey($p[3]) -and ($p[2] -eq '5' -or $p[2] -eq '7')) {
        $rva = [Convert]::ToUInt64($p[0], 16)
        $lab = "$($p[3]) [rva 0x$($p[0]) $($p[4])]"
        if ($targets.ContainsKey($rva)) { $targets[$rva] = $targets[$rva] + ' / ' + $lab } else { $targets[$rva] = $lab }
    }
}
$r = [XRef]::Scan($targets)
[IO.File]::WriteAllText((Join-Path $Out 'xref.txt'), $r, (New-Object Text.UTF8Encoding $false))
Write-Host "done -> $(Join-Path $Out 'xref.txt')"
