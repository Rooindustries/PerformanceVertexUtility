param(
    [string]$Source,
    [Parameter(Mandatory = $true)][string]$Out,
    [ValidateSet('All', 'RecoveryRace', 'ManualRace', 'Controls', 'LegacySelection')][string]$Scenario = 'All'
)

$ErrorActionPreference = 'Stop'
if (-not $Source) { $Source = Join-Path $PSScriptRoot '../../..' }
$results = New-Object System.Collections.Generic.List[object]
$checks = New-Object System.Collections.Generic.List[object]
$engine = Join-Path $Out 'engine'
New-Item -ItemType Directory -Path $engine -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $Source 'backend\native\Storage\RooIndustriesPublication.cs') -Destination $engine
foreach ($name in @('GameTuneSession.Common.ps1', 'ProcessProfile.Common.ps1', 'GovernorOwnership.Common.ps1', 'BrandCompatibility.Common.ps1', 'OperationState.Common.ps1', 'Stop-GameTuneSession.ps1', 'Get-GameTuneSessionStatus.ps1', 'FullLanguage.Common.ps1')) {
    Copy-Item -LiteralPath (Join-Path $Source "backend/scripts/$name") -Destination (Join-Path $engine $name)
}
Add-Type -TypeDefinition @'
using System;
public static class RooIndustriesNativeProcessControl {
    public static long Created;
    public static bool GetProcessTimes(IntPtr handle, out long created, out long exited, out long kernel, out long user) { created = Created; exited = 0; kernel = 0; user = 0; return true; }
    public static bool CloseHandle(IntPtr handle) { return true; }
}
'@
@'
function Enter-RooIndustriesGovernorGate { param([double]$Seconds = 30) return [Threading.Mutex]::new($true) }
function Exit-RooIndustriesGovernorGate { param($Gate) }
function Test-RooIndustriesGovernorOwnsControl { param($Process, $Control) return $false }
function Get-RooIndustriesProcessOperationControls { param($Process, [switch]$ForPreview) return @() }
function Get-RooIndustriesLocalDataRoot { return Join-Path $PSScriptRoot 'data' }
function Open-RooIndustriesProcessControlHandle { param($Process, $Access) return [IntPtr]1 }
function Get-Process {
    [CmdletBinding()]
    param([int]$Id)
    if ($null -ne $global:RooIndustriesTuneFixture -and $null -ne $global:RooIndustriesTuneFixture.liveController -and $Id -eq $PID) { return $global:RooIndustriesTuneFixture.liveController }
    return Microsoft.PowerShell.Management\Get-Process -Id $Id -ErrorAction SilentlyContinue
}
function Get-RooIndustriesGameTuneLiveProcessIdentity {
    param($Entry)
    $global:RooIndustriesTuneFixture.identityReads++
    if ($global:RooIndustriesTuneFixture.identityReads -eq $global:RooIndustriesTuneFixture.injectIdentity) {
        $global:RooIndustriesTuneFixture.state.($global:RooIndustriesTuneFixture.control) = $global:RooIndustriesTuneFixture.foreign
    }
    $state = $global:RooIndustriesTuneFixture.state
    return [pscustomobject]@{ exists = $true; matches = $true; instanceEnded = $false; process = (Get-Process -Id $PID); currentPriorityClass = $state.priorityClass; currentAffinityMask = $state.affinityMask; currentIoPriority = $state.ioPriority; currentMemoryPriority = $state.memoryPriority; currentGpuPriority = $state.gpuPriority; currentControlState = $state; reason = $null }
}
function Get-RooIndustriesProcessControlState {
    param($ProcessId, $Unused, [switch]$ReadGpu)
    return $global:RooIndustriesTuneFixture.state
}
function Get-RooIndustriesProcessControlReadback {
    param($Process, $Control)
    $global:RooIndustriesTuneFixture.readbacks++
    if ($global:RooIndustriesTuneFixture.readbacks -eq $global:RooIndustriesTuneFixture.injectReadback) {
        $global:RooIndustriesTuneFixture.state.($global:RooIndustriesTuneFixture.control) = $global:RooIndustriesTuneFixture.foreign
    }
    return $global:RooIndustriesTuneFixture.state.$Control
}
function Invoke-RooIndustriesProcessControlChange {
    param($Process, $Change)
    $current = Get-RooIndustriesProcessControlReadback $Process $Change.control
    if (-not (Test-RooIndustriesControlValueEqual $Change.control $current $Change.currentValue)) {
        throw 'The control changed externally; its current value was preserved.'
    }
    $global:RooIndustriesTuneFixture.writes.Add([pscustomobject]@{ control = $Change.control; expected = $Change.currentValue; value = $Change.proposedValue }) | Out-Null
    $global:RooIndustriesTuneFixture.state.($Change.control) = $Change.proposedValue
    $Change.outcome = 'applied'
}
'@ | Add-Content -LiteralPath (Join-Path $engine 'GameTuneSession.Common.ps1')
. (Join-Path $engine 'GameTuneSession.Common.ps1')

function Check([bool]$Condition, [string]$Message) {
    $checks.Add([pscustomobject]@{ passed = $Condition; message = $Message }) | Out-Null
    Write-Host "$(if ($Condition) { 'PASS' } else { 'FAIL' }) $Message"
}

function Invoke-RestoreCase {
    param([string]$Name, [string]$Mode, [object[]]$Controls, [string]$Conflict = '', [int]$InjectIdentity = 0, [int]$InjectReadback = 0, [switch]$Original, [string]$Outcome = 'applied', [switch]$MissingApplied, [switch]$MissingOriginal, [switch]$Written, $Foreign = $null)
    $directory = Join-Path $Out $Name
    $sessionPath = Join-Path $directory 'session.json'
    $backupPath = Join-Path $directory 'backup.json'
    $state = [pscustomobject]@{ priorityClass = 'Normal'; affinityMask = 15; ioPriority = 'Normal'; memoryPriority = 5; gpuPriority = 'Normal'; gpuPriorityAvailable = $true; memoryPriorityAvailable = $true; ioPriorityAvailable = $true; exists = $true }
    $snapshot = [pscustomobject]@{ processId = $PID; processName = ([Diagnostics.Process]::GetCurrentProcess().ProcessName + '.exe'); executablePath = 'C:\Games\FixtureGame.exe'; processStartTimeUtc = '2026-10-23T00:00:00Z'; capturedAtUtc = '2026-10-23T00:00:01Z'; controlChanges = @() }
    foreach ($control in $Controls) {
        $state.($control.name) = if ($Original) { $control.original } else { $control.applied }
        $snapshot | Add-Member -NotePropertyName $control.field -NotePropertyValue $(if ($MissingOriginal) { $null } else { $control.original })
        $snapshot.controlChanges += [pscustomobject]@{ control = $control.name; currentValue = $control.original; proposedValue = if ($MissingApplied) { $null } elseif ($Written) { $control.foreign } else { $control.applied }; action = 'set'; outcome = $Outcome }
        if ($Written) { $snapshot.controlChanges[-1] | Add-Member -NotePropertyName writtenValue -NotePropertyValue $control.applied }
    }
    $foreign = if ($null -ne $Foreign) { $Foreign } elseif ($Conflict) { ($Controls | Where-Object name -eq $Conflict).foreign } else { $null }
    $global:RooIndustriesTuneFixture = @{ state = $state; control = $Conflict; foreign = $foreign; identityReads = 0; readbacks = 0; injectIdentity = $InjectIdentity; injectReadback = $InjectReadback; writes = (New-Object System.Collections.Generic.List[object]) }
    $session = [pscustomobject]@{ sessionId = $Name; profileId = 'fixture-profile'; sessionStatus = 'completed'; status = 'completed'; startedAtUtc = '2026-10-23T00:00:00Z'; ownerProcessId = $PID; ownerStartTimeUtc = '2001-01-01T00:00:00Z'; workerProcessId = $PID; workerStartTimeUtc = '2001-01-01T00:00:00Z'; recoverWhenOwnerEnds = $true; completedAtUtc = $null; backupManifestPath = $backupPath; sessionPath = $sessionPath; restorable = $true; restoredItems = @(); skippedItems = @(); logs = @(); errors = @() }
    $backup = [pscustomobject]@{ actionId = 'performance.gameTune.startSession'; dryRun = $false; backupId = 'fixture-backup'; createdAtUtc = '2026-10-23T00:00:00Z'; sessionId = $Name; profileId = 'fixture-profile'; snapshots = @($snapshot) }
    Write-RooIndustriesGameTuneJsonFile $session $sessionPath
    Write-RooIndustriesGameTuneJsonFile $backup $backupPath
    $backupHash = (Get-FileHash -LiteralPath $backupPath).Hash
    $sessionHash = (Get-FileHash -LiteralPath $sessionPath).Hash
    $birth = [DateTime]::MinValue
    [void][DateTime]::TryParse([string](Get-RooIndustriesPropertyValue (Read-RooIndustriesJsonFile $backupPath).snapshots[0] 'processStartTimeUtc' ''), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$birth)
    [RooIndustriesNativeProcessControl]::Created = $birth.ToUniversalTime().ToFileTimeUtc()
    if ($Mode -eq 'Recovery') {
        $result = Repair-RooIndustriesInterruptedGameTuneSession (Read-RooIndustriesJsonFile $sessionPath) $sessionPath
    } elseif ($Mode -eq 'Preview') {
        $result = & (Join-Path $engine 'Stop-GameTuneSession.ps1') -SessionPath $sessionPath | ConvertFrom-Json
    } else {
        $result = & (Join-Path $engine 'Stop-GameTuneSession.ps1') -SessionPath $sessionPath -ConfirmApply | ConvertFrom-Json
    }
    $saved = Read-RooIndustriesJsonFile $sessionPath
    $writes = @($global:RooIndustriesTuneFixture.writes.ToArray())
    $results.Add([pscustomobject]@{ name = $Name; state = $state; writes = $writes; result = $result; saved = $saved }) | Out-Null
    if ($Conflict) {
        Check ((Test-RooIndustriesControlValueEqual $Conflict $state.$Conflict $foreign) -and @($writes | Where-Object control -eq $Conflict).Count -eq 0) "$Name preserves the foreign $Conflict without a write"
        if ($Outcome -eq 'applied') {
            Check (-not $saved.restorable -and $saved.sessionStatus -eq 'completed' -and @($saved.leftAsSetItems | Where-Object { $_.control -eq $Conflict -and (Test-RooIndustriesControlValueEqual $Conflict $_.currentValue $foreign) }).Count -eq 1) "$Name lists the control left as another program set it and finishes the restore"
        } else {
            $keptControls = @($Controls | Where-Object { $_.name -eq $Conflict -or ($Outcome -eq 'pending' -and -not $Written) })
            $kept = @($keptControls | ForEach-Object {
                $value = if ($_.name -eq $Conflict) { $foreign } else { $_.applied }
                $snapshot.processName + ' ' + $labels[$_.name] + ' (' + $value + ')'
            }) -join ', '
            $restored = if (@($Controls).Count -gt $keptControls.Count) { '1 restored' } else { '0 restored' }
            $left = @($saved.leftAsSetItems)
            $conflictItem = @($left | Where-Object control -ceq $Conflict)
            $closed = -not $saved.restorable -and -not $result.restorable -and $saved.sessionStatus -eq 'completed'
            $named = $left.Count -eq $keptControls.Count -and $conflictItem.Count -eq 1 -and $conflictItem[0].reason -ceq $script:RooIndustriesLeftAsSet
            $named = $named -and (Test-RooIndustriesControlValueEqual $Conflict $conflictItem[0].currentValue $foreign)
            $said = $result.result.summary -ceq ($summary.Replace('0 restored', $restored) + ' Left as another program set it: ' + $kept + '.')
            Check ($closed -and $named -and $said) "$Name keeps the $Outcome control as another program set it, says so and finishes"
        }
        if ($Mode -eq 'Recovery') {
            $before = [IO.File]::ReadAllText($sessionPath)
            $again = Repair-RooIndustriesInterruptedGameTuneSession $saved $sessionPath
            Check ($again.sessionStatus -eq $saved.sessionStatus -and [IO.File]::ReadAllText($sessionPath) -ceq $before -and (Test-RooIndustriesControlValueEqual $Conflict $state.$Conflict $foreign)) "$Name does not automatically retry or rewrite the session"
        } elseif ($Controls.Count -gt 1) {
            $again = & (Join-Path $engine 'Stop-GameTuneSession.ps1') -SessionPath $sessionPath -ConfirmApply | ConvertFrom-Json
            Check ($again.restorable -eq $saved.restorable -and (Test-RooIndustriesControlValueEqual $Conflict $state.$Conflict $foreign) -and $global:RooIndustriesTuneFixture.writes.Count -eq $writes.Count) "$Name keeps the conflict on repeated Stop without rewriting restored controls"
        }
    } elseif ($Mode -eq 'Preview' -or $Original) {
        Check ($writes.Count -eq 0) "$Name writes no controls"
        if ($Mode -eq 'Preview') { Check ($saved.sessionStatus -eq 'completed' -and $saved.restorable -and $result.dryRun) "$Name preserves the session during preview" }
        else { Check (-not $saved.restorable -and $result.result.summary -ceq $summary) "$Name needs no further restore and says so" }
    } elseif ($Written -and $Outcome -eq 'applied') {
        $kept = @($Controls | ForEach-Object { $snapshot.processName + ' ' + $labels[$_.name] + ' (' + $_.applied + ')' }) -join ', '
        $kept = $summary + ' Left as another program set it: ' + $kept + '.'
        $refused = 'Another program changed a saved app setting. Its value was kept; review the session before restoring.'
        $said = if ($Mode -eq 'Recovery') { $saved.restorable -and [string]@($saved.errors)[-1].message -ceq $refused }
        else { -not $saved.restorable -and $saved.sessionStatus -eq 'completed' -and $result.result.summary -ceq $kept }
        Check ($writes.Count -eq 0 -and $said) "$Name keeps an older value it no longer owns as another program set it"
    } elseif ($Written) {
        $closed = -not $saved.restorable -and $saved.sessionStatus -eq 'completed' -and @($saved.leftAsSetItems).Count -eq 0
        $restored = 'Restored the interrupted game session from its saved backup.'
        $said = if ($Mode -eq 'Recovery') { [string]@($saved.logs)[-1].message -ceq $restored }
        else { -not $result.restorable -and $result.result.summary -ceq $summary.Replace('0 restored', '1 restored') }
        Check ($closed -and $said) "$Name puts back every control from a value it wrote earlier, says so and finishes"
    } elseif ($MissingApplied -or $MissingOriginal) {
        $reason = if ($MissingOriginal) { 'Invalid original priorityClass' } else { 'Invalid saved priorityClass value' }
        $message = [string]$result.errors[0].message
        Check ($writes.Count -eq 0 -and $saved.restorable -and $result.restorable -and $result.status -eq 'failed' -and
            $message.Contains([IO.Path]::GetFullPath($backupPath)) -and $message.Contains($reason) -and
            (Get-FileHash -LiteralPath $sessionPath).Hash -ceq $sessionHash) "$Name identifies the missing value and keeps the session and settings intact"
    } elseif ($Outcome -eq 'pending') {
        $kept = @($Controls | ForEach-Object { $snapshot.processName + ' ' + $labels[$_.name] + ' (' + $_.applied + ')' }) -join ', '
        $left = @($saved.leftAsSetItems | Where-Object { $_.reason -ceq $script:RooIndustriesLeftAsSet })
        $closed = $writes.Count -eq 0 -and -not $saved.restorable -and -not $result.restorable -and $saved.sessionStatus -eq 'completed'
        $kept = $summary + ' Left as another program set it: ' + $kept + '.'
        $said = $left.Count -eq $Controls.Count -and $result.result.summary -ceq $kept
        Check ($closed -and $said) "$Name keeps each control it never confirmed writing as another program set it, says so and finishes"
    } elseif ($Outcome -cin 'applyIntent', 'failed') {
        $closed = -not $saved.restorable -and -not $result.restorable -and $saved.sessionStatus -eq 'completed'
        $said = @($saved.leftAsSetItems).Count -eq 0 -and $result.result.summary -ceq $summary.Replace('0 restored', '1 restored')
        Check ($closed -and $said) "$Name restores every control it was about to change and finishes"
    }
    foreach ($control in $Controls) {
        if ($Mode -eq 'Preview' -or $MissingApplied -or $MissingOriginal -or $control.name -eq $Conflict) { continue }
        if (-not $Original -and (($Outcome -eq 'pending' -and -not $Written) -or ($Written -and $Outcome -eq 'applied'))) {
            Check ((Test-RooIndustriesControlValueEqual $control.name $state.($control.name) $control.applied) -and @($writes | Where-Object control -eq $control.name).Count -eq 0) "$Name keeps unconfirmed $($control.name) at its current value"
            continue
        }
        Check ((Test-RooIndustriesControlValueEqual $control.name $state.($control.name) $control.original) -and @($writes | Where-Object { $_.control -eq $control.name -and -not (Test-RooIndustriesControlValueEqual $control.name $_.expected $control.applied) }).Count -eq 0) "$Name restores $($control.name) only from its saved applied value"
    }
    Check ((Test-Path -LiteralPath $backupPath) -and (Get-FileHash -LiteralPath $backupPath).Hash -ceq $backupHash) "$Name keeps the original backup intact"
}

$labels = @{ priorityClass = 'CPU priority'; affinityMask = 'CPU affinity'; ioPriority = 'I/O priority' }
$labels += @{ memoryPriority = 'memory priority'; gpuPriority = 'GPU priority' }
$summary = 'Game Tune restore completed with 0 restored item(s) and 0 skipped item(s).'
try {
    $controls = @(
        @{ name = 'priorityClass'; field = 'originalPriorityClass'; original = 'Normal'; applied = 'AboveNormal'; foreign = 'High' },
        @{ name = 'affinityMask'; field = 'originalAffinityMask'; original = 15; applied = 7; foreign = 3 },
        @{ name = 'ioPriority'; field = 'originalIoPriority'; original = 'Normal'; applied = 'Low'; foreign = 'VeryLow' },
        @{ name = 'memoryPriority'; field = 'originalMemoryPriority'; original = 5; applied = 3; foreign = 1 },
        @{ name = 'gpuPriority'; field = 'originalGpuPriority'; original = 'Normal'; applied = 'AboveNormal'; foreign = 'High' }
    )
    if ($Scenario -in 'All', 'RecoveryRace') { Invoke-RestoreCase 'recovery-preflight-race' 'Recovery' @($controls[0]) -Conflict priorityClass -InjectIdentity 2 }
    if ($Scenario -in 'All', 'ManualRace') {
        Invoke-RestoreCase 'manual-preview-race' 'Manual' @($controls[0]) -Conflict priorityClass -InjectIdentity 1
        Invoke-RestoreCase 'manual-setter-race' 'Manual' @($controls[0]) -Conflict priorityClass -InjectReadback 1
        Invoke-RestoreCase 'manual-final-read-race' 'Manual' @($controls[0]) -Conflict priorityClass -InjectReadback 2
        Invoke-RestoreCase 'manual-original-race' 'Manual' @($controls[0]) -Conflict priorityClass -InjectReadback 1 -Original
    }
    if ($Scenario -in 'All', 'Controls') {
        foreach ($control in $controls) {
            Invoke-RestoreCase ($control.name + '-foreign') 'Manual' @($control) -Conflict $control.name -InjectIdentity 1
            Invoke-RestoreCase ($control.name + '-pending-foreign') 'Manual' @($control) -Conflict $control.name -InjectIdentity 1 -Outcome pending
            Invoke-RestoreCase ($control.name + '-intent-foreign') 'Manual' @($control) -Conflict $control.name -InjectIdentity 1 -Outcome applyIntent
        }
        Invoke-RestoreCase 'owned-controls' 'Manual' $controls
        Invoke-RestoreCase 'already-original' 'Manual' $controls -Original
        Invoke-RestoreCase 'pending-applied' 'Manual' $controls -Outcome pending
        Invoke-RestoreCase 'pending-original' 'Manual' $controls -Outcome pending -Original
        Invoke-RestoreCase 'intent-applied' 'Manual' $controls -Outcome applyIntent
        Invoke-RestoreCase 'intent-original' 'Manual' $controls -Outcome applyIntent -Original
        foreach ($outcome in 'applied', 'applyIntent', 'pending', 'failed') {
            Invoke-RestoreCase ('retarget-' + $outcome) 'Manual' $controls -Outcome $outcome -Written
        }
        Invoke-RestoreCase 'retarget-recovery' 'Recovery' $controls -Outcome applyIntent -Written
        Invoke-RestoreCase 'retarget-applied-recovery' 'Recovery' $controls -Outcome applied -Written
        Invoke-RestoreCase 'retarget-failed-foreign' 'Manual' @($controls[0]) -Outcome failed -Written -Conflict priorityClass -InjectIdentity 1 -Foreign 'Idle'
        Invoke-RestoreCase 'failed-before-write' 'Manual' $controls -Outcome failed -Original
        Invoke-RestoreCase 'failed-after-write' 'Manual' $controls -Outcome failed
        Invoke-RestoreCase 'failed-write-foreign' 'Manual' $controls -Outcome failed -Conflict priorityClass -InjectIdentity 1
        Invoke-RestoreCase 'missing-applied' 'Manual' $controls -MissingApplied
        Invoke-RestoreCase 'missing-original' 'Manual' $controls -MissingOriginal
        Invoke-RestoreCase 'mixed-controls' 'Manual' $controls -Conflict ioPriority -InjectIdentity 1
        Invoke-RestoreCase 'preview-only' 'Preview' $controls
    }
    if ($Scenario -in 'All', 'LegacySelection') {
        $stateRoot = Join-Path $Out 'legacy-state'
        if (Test-Path -LiteralPath $stateRoot) { Remove-Item -LiteralPath $stateRoot -Recurse -Force }
        $oldPath = Join-Path $stateRoot 'game-tune-sessions/legacy-before-first-write/session.json'
        $newPath = Join-Path $stateRoot 'game-tune-sessions/current-with-backup/session.json'
        foreach ($item in @(@{ path = $oldPath; id = 'legacy-before-first-write'; status = 'running'; restorable = $false; started = '2026-10-22T01:00:00Z' }, @{ path = $newPath; id = 'current-with-backup'; status = 'completed'; restorable = $true; started = '2026-10-23T01:00:00Z' })) {
            $data = Read-RooIndustriesJsonFile (Join-Path $Source 'backend/samples/game-tune-session-confirmed.sample.json')
            $data.sessionId = $item.id; $data.sessionPath = $item.path; $data.status = $item.status; $data.sessionStatus = $item.status; $data.startedAtUtc = $item.started; $data.restorable = $item.restorable
            $data.backupManifestPath = if ($item.restorable) { Join-Path (Split-Path $item.path -Parent) 'backup.json' } else { $null }
            if (-not $item.restorable) { $data.changedItems = @(); $data.pollCount = 0 }
            Write-RooIndustriesGameTuneJsonFile $data $item.path
            if ($item.restorable) { Write-RooIndustriesGameTuneJsonFile ([pscustomobject]@{ actionId = 'performance.gameTune.startSession'; dryRun = $false; backupId = 'current-backup'; sessionId = $item.id; profileId = $data.profileId; snapshots = @(@{ processId = 123; processName = 'FixtureGame.exe'; processStartTimeUtc = $item.started; capturedAtUtc = $item.started; originalPriorityClass = 'Normal' }) }) $data.backupManifestPath }
        }
        $oldBytes = [IO.File]::ReadAllText($oldPath)
        $newBytes = [IO.File]::ReadAllText($newPath)
        foreach ($recover in @($false, $true, $true, $true)) {
            $status = & (Join-Path $engine 'Get-GameTuneSessionStatus.ps1') -StateRoot $stateRoot -RecoverInterrupted:$recover | ConvertFrom-Json
            $results.Add($status) | Out-Null
            Check ($status.sessionId -eq 'current-with-backup' -and $status.restorable -and -not $status.active -and -not $status.recoveryPerformed -and @($status.errors).Count -eq 0) "Upgrade refresh with recovery=$recover keeps the newer Restore"
        }
        $explicit = & (Join-Path $engine 'Get-GameTuneSessionStatus.ps1') -SessionPath $oldPath -RecoverInterrupted | ConvertFrom-Json
        Check ($explicit.sessionId -eq 'legacy-before-first-write' -and [IO.File]::ReadAllText($oldPath) -ceq $oldBytes -and [IO.File]::ReadAllText($newPath) -ceq $newBytes -and (Test-Path -LiteralPath (Join-Path (Split-Path $newPath -Parent) 'backup.json'))) 'The legacy record remains addressable and both journals and the current backup remain intact'
        $legacy = Read-RooIndustriesJsonFile $oldPath
        $global:RooIndustriesTuneFixture = @{ liveController = [pscustomobject]@{ StartTime = [datetime]'2026-10-23T00:00:00Z' } }
        $legacy | Add-Member ownerProcessId $PID
        $legacy | Add-Member ownerStartTimeUtc $global:RooIndustriesTuneFixture.liveController.StartTime.ToUniversalTime().ToString("yyyy/MM/dd HH:mm:ss.fffffff'Z'")
        Write-RooIndustriesGameTuneJsonFile $legacy $oldPath
        $live = & (Join-Path $engine 'Get-GameTuneSessionStatus.ps1') -StateRoot $stateRoot -RecoverInterrupted | ConvertFrom-Json
        Check ($live.sessionId -eq $legacy.sessionId -and $live.active) 'A verified live controller still takes active preference'
    }
} finally {
    [pscustomobject]@{ scenario = $Scenario; checks = @($checks.ToArray()); results = @($results.ToArray()) } | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath (Join-Path $Out 'result.json') -Encoding UTF8
    Remove-Variable -Name RooIndustriesTuneFixture -Scope Global -ErrorAction SilentlyContinue
}
$failed = @($checks | Where-Object { -not $_.passed }).Count
Write-Host "Game Tune ownership: $($checks.Count - $failed) passed, $failed failed."
if ($failed) { exit 1 }
exit 0
