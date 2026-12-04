$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
. (Join-Path $PSScriptRoot 'GameTuneSession.Common.ps1')
$suffix = [guid]::NewGuid().ToString('N').Substring(0, 6)
$root = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-write-intent-' + $suffix)
$failures = New-Object System.Collections.Generic.List[string]
$owned = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$passes = 0
function Check([bool]$Ok, [string]$Message) {
    if ($Ok) { $script:passes++; Write-Host "PASS $Message" }
    else { $failures.Add($Message) | Out-Null; Write-Host "FAIL $Message" }
}
function Wait-For([string]$Step, [scriptblock]$Probe) {
    $deadline = [datetime]::UtcNow.AddSeconds(45)
    while ([datetime]::UtcNow -lt $deadline) {
        $value = & $Probe
        if ($value) { return $value }
        Start-Sleep -Milliseconds 100
    }
    throw "The disposable session did not reach its checkpoint: $Step."
}
function Priority($Process) { $Process.Refresh(); return [string]$Process.PriorityClass }
function Probe([string]$Directory) {
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $exe = Join-Path $Directory 'RooIndustriesRecoveryProbe.exe'
    Copy-Item "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" $exe
    $arguments = @('-NoProfile', '-WindowStyle', 'Hidden', '-Command', 'Start-Sleep -Seconds 600')
    $process = Start-Process $exe -ArgumentList $arguments -WindowStyle Hidden -PassThru
    $owned.Add($process) | Out-Null
    Start-Sleep -Milliseconds 800
    $process.PriorityClass = 'Normal'
    return $process
}
function Status($Run, [switch]$Recover) {
    $script = Join-Path $PSScriptRoot 'Get-GameTuneSessionStatus.ps1'
    if ($Recover) { return (& $script -SessionPath $Run.Path -RecoverInterrupted | ConvertFrom-Json) }
    return (& $script -SessionPath $Run.Path | ConvertFrom-Json)
}
try {
    New-Item -ItemType Directory -Path $root | Out-Null
    Set-RooIndustriesValidationNormalPriority
    $kill = 'Stop-Process -Id $PID -Force'
    $startScript = Join-Path $PSScriptRoot 'Start-GameTuneSession.ps1'
    $probeName = 'RooIndustriesRecoveryProbe.exe'
    $foreign = 'Another program changed a saved app setting. Its value was kept; review the session before restoring.'
    $kept = "Left as another program set it: $probeName CPU priority (High), $probeName memory priority (3)."
    $probeProfile = [pscustomobject]@{
        schemaVersion = 1
        profileId = 'recovery-probe'
        name = 'Recovery probe'
        profileKind = 'process-controls'
        foregroundGame = @{ ruleId = 'recovery-game'; processNames = @($probeName); priorityClass = 'AboveNormal' }
        protectedCatalogPath = (Join-Path $PSScriptRoot '..\profiles\protected-processes.json')
        targetGames = @()
        rules = @()
        safeCandidates = @()
        protectedCompanions = @()
        protectedPreviewProcessNames = @()
    }
    function Memory($Process) { return (Get-RooIndustriesProcessMemoryPriority $Process).value }
    function Outcome([string]$Path, [string]$Control) {
        $changes = @((Read-RooIndustriesJsonFile $Path).snapshots | ForEach-Object { $_.controlChanges })
        return [string]@($changes | Where-Object control -eq $Control)[0].outcome
    }
    function StartedWith([string]$Folder, [string]$Hook, [string]$Script, [hashtable]$Parameters) {
        $process = Start-RooIndustriesHeldGameTune $Folder $Hook $Script $Parameters
        $owned.Add($process) | Out-Null
        return $process
    }
    function Stopped($Process) {
        $exited = $Process.WaitForExit(60000)
        Stop-RooIndustriesValidationProcess $Process
        return ($exited -and $Process.ExitCode -ne 0)
    }
    function KilledBy([string]$Folder, [string]$Hook, [string]$Script, [hashtable]$Parameters) {
        return Stopped (StartedWith $Folder $Hook $Script $Parameters)
    }
    function OnBreak([string]$Command, [string]$When, [string]$Then) {
        return "Set-PSBreakpoint -Command $Command -Action { if ($When) { $Then } } | Out-Null"
    }
    foreach ($control in 'priorityClass', 'memoryPriority') {
        $write = 'Write-RooIndustriesGameTuneJsonFile'
        $onInvoke = OnBreak 'Invoke-RooIndustriesProcessControlChange' "`$change.control -eq '$control'" $kill
        $intent = "`$change.control -eq '$control' -and `$change.outcome -eq 'applyIntent'"
        $result = "`$change.control -eq '$control' -and `$change.outcome -eq 'applied'"
        $later = 'Invoke-RooIndustriesProcessControlChange, New-RooIndustriesGameTuneChangedItem'
        $next = OnBreak $later '$global:rooKill' $kill
        $mark = "Set-PSBreakpoint -Command $write -Action { if (`$global:rooKill) { $kill } " +
            "elseif ($result) { `$global:rooKill = `$true } } | Out-Null"
        $points = @(
            @{ name = 'before-intent'; hook = (OnBreak $write $intent $kill) + '; ' + $onInvoke; outcome = 'pending' },
            @{ name = 'after-intent'; hook = $onInvoke; outcome = 'applyIntent' },
            @{ name = 'after-change'; hook = (OnBreak $write $result $kill); outcome = 'applyIntent'; changed = $true },
            @{ name = 'after-result'; hook = $mark + '; ' + $next; outcome = 'applied'; changed = $true }
        )
        foreach ($point in $points) {
            foreach ($other in $false, $true) {
                $name = 'killed-' + $control + '-' + $point.name + $(if ($other) { '-other' } else { '' })
                $directory = Join-Path $root $name
                $game = Probe $directory
                Set-RooIndustriesProcessMemoryPriority $game 2
                $profile = Join-Path $directory 'profile.json'
                $state = Join-Path $directory 'state'
                $reviewPath = Join-Path $directory 'review.json'
                Write-RooIndustriesOperationJson $probeProfile $profile
                $start = Join-Path $PSScriptRoot 'Start-GameTuneSession.ps1'
                $review = & $start -ProfilePath $profile -PollIntervalSeconds 1 -MaxDurationSeconds 1 | ConvertFrom-Json
                Write-RooIndustriesOperationJson $review.review $reviewPath
                $parameters = @{ ProfilePath = $profile; StateRoot = $state; PollIntervalSeconds = 1; MaxDurationSeconds = 120 }
                $parameters += @{ ReviewPath = $reviewPath; ReviewSha256 = (Get-FileHash $reviewPath).Hash; ConfirmApply = $true }
                $killed = KilledBy $directory $point.hook $startScript $parameters
                $path = Get-RooIndustriesGameTuneLatestSessionFile (Join-Path $state 'game-tune-sessions')
                $run = [pscustomobject]@{ Path = $path; Game = $game }
                $backupPath = [string](Read-RooIndustriesJsonFile $path).backupManifestPath
                $live = if ($control -eq 'priorityClass') { Priority $game } else { Memory $game }
                $expected = @{ priorityClass = @('Normal', 'AboveNormal'); memoryPriority = @(2, 5) }[$control]
                $saved = Outcome $backupPath $control
                $expected = $expected[[int]$point.changed]
                $landed = $killed -and $saved -ceq $point.outcome -and [string]$live -eq [string]$expected
                Check $landed "$name stops the controller there"
                if ($other) {
                    $game.PriorityClass = 'High'
                    Set-RooIndustriesProcessMemoryPriority $game 3
                }
                $reopen = Status $run -Recover
                $values = (Priority $game) + ' ' + (Memory $game)
                if ($other) {
                    $issue = @($reopen.errors | Where-Object code -eq 'GAME_TUNE_RECOVERY_NEEDS_ATTENTION')
                    $refused = $reopen.failed -and $reopen.restorable -and [string]$issue[0].message -ceq $foreign
                    $refused = $refused -and $values -eq 'High 3'
                    Check $refused "$name reopening keeps the other program's values and offers Restore"
                    $stop = Join-Path $PSScriptRoot 'Stop-GameTuneSession.ps1'
                    $pressed = & $stop -SessionPath $path -ConfirmApply | ConvertFrom-Json
                    $after = Status $run
                    $summary = 'Game Tune restore completed with 0 restored item(s) and 0 skipped item(s). ' + $kept
                    $closed = $pressed.status -eq 'completed' -and -not $pressed.restorable
                    $closed = $closed -and $after.completed -and -not $after.restorable
                    $said = $pressed.result.summary -ceq $summary
                    $values = (Priority $game) + ' ' + (Memory $game)
                    $closed = $closed -and $said -and $values -eq 'High 3'
                    Check $closed "$name Restore keeps the other values, says so and closes"
                } else {
                    $done = $reopen.completed -and $reopen.recoveryPerformed -and -not $reopen.restorable
                    $done = $done -and @($reopen.errors).Count -eq 0 -and $values -eq 'Normal 2'
                    $restored = if ($control -eq 'memoryPriority' -or $point.changed) { 1 } else { 0 }
                    $said = "Game Tune restore completed with $restored restored item(s) and 0 skipped item(s)."
                    $done = $done -and [string]@($reopen.latestLogs)[-1].message -ceq $said
                    Check $done "$name reopening puts back the original values, says so and offers no Restore"
                }
                if ((Read-RooIndustriesJsonFile $path).restorable) {
                    & (Join-Path $PSScriptRoot 'Stop-GameTuneSession.ps1') -SessionPath $path -ConfirmApply | Out-Null
                }
                Stop-RooIndustriesValidationProcess $game
            }
        }
    }
    $directory = Join-Path $root 'killed-profile-after-change'
    $game = Probe $directory
    $memory = Memory $game
    $profile = Join-Path $directory 'profile.json'
    $state = Join-Path $directory 'state'
    Write-RooIndustriesOperationJson $probeProfile $profile
    $hook = OnBreak 'Write-RooIndustriesOperationJson' "`$change.outcome -eq 'applied'" $kill
    $apply = Join-Path $PSScriptRoot 'Apply-ProcessProfile.ps1'
    $parameters = @{ ProfilePath = $profile; TargetGameProcessName = $probeName; StateRoot = $state; ConfirmApply = $true }
    $killed = KilledBy $directory $hook $apply $parameters
    $backups = Join-Path $state 'process-profile-backups'
    $backupPath = @(Get-ChildItem -LiteralPath $backups -Filter 'backup.json' -Recurse -File)[0].FullName
    $saved = Outcome $backupPath 'priorityClass'
    $landed = $killed -and $saved -ceq 'applyIntent' -and (Priority $game) -eq 'AboveNormal'
    Check $landed 'A profile Apply stops after changing CPU priority, before saving its result'
    $restoreScript = Join-Path $PSScriptRoot 'Restore-ProcessProfileBackup.ps1'
    $restore = & $restoreScript -BackupPath $backupPath -ConfirmApply | ConvertFrom-Json
    $finished = $restore.status -eq 'success' -and $restore.result.restorePendingCount -eq 0
    $said = $restore.result.summary -ceq 'Restore completed for 1 app(s).'
    $back = (Priority $game) -eq 'Normal' -and (Memory $game) -eq $memory
    Check ($finished -and $said -and $back) 'Restore after that profile Apply puts back CPU priority and finishes'
    Stop-RooIndustriesValidationProcess $game

    $raised = $probeProfile | ConvertTo-Json -Depth 5 | ConvertFrom-Json
    $raised.foregroundGame.priorityClass = 'High'
    $retarget = "`$change.proposedValue -eq 'High'"
    $mark = "Set-PSBreakpoint -Command Write-RooIndustriesGameTuneJsonFile -Action { if (`$global:rooKill) { $kill } " +
        "elseif ($retarget -and `$change.outcome -eq 'pending') { `$global:rooKill = `$true } } | Out-Null"
    $beforeWrite = OnBreak 'Invoke-RooIndustriesProcessControlChange' $retarget $kill
    $afterWrite = OnBreak 'Write-RooIndustriesGameTuneJsonFile' "$retarget -and `$change.outcome -eq 'applied'" $kill
    $points = @(
        @{ name = 'after-plan'; hook = $mark; outcome = 'applied'; target = 'AboveNormal'; live = 'AboveNormal' },
        @{ name = 'after-intent'; hook = $beforeWrite; outcome = 'applyIntent'; target = 'High'; live = 'AboveNormal' },
        @{ name = 'after-change'; hook = $afterWrite; outcome = 'applyIntent'; target = 'High'; live = 'High' }
    )
    foreach ($point in $points) {
        foreach ($other in $false, $true) {
            $name = 'retarget-' + $point.name + $(if ($other) { '-other' } else { '' })
            $directory = Join-Path $root $name
            $game = Probe $directory
            Set-RooIndustriesProcessMemoryPriority $game 2
            $profile = Join-Path $directory 'profile.json'
            $state = Join-Path $directory 'state'
            Write-RooIndustriesOperationJson $probeProfile $profile
            $parameters = @{ ProfilePath = $profile; StateRoot = $state; PollIntervalSeconds = 1; MaxDurationSeconds = 120; ConfirmApply = $true }
            $controller = StartedWith $directory $point.hook $startScript $parameters
            $sessions = Join-Path $state 'game-tune-sessions'
            $path = Wait-For "$name first CPU priority apply" {
                try {
                    $found = Get-RooIndustriesGameTuneLatestSessionFile $sessions
                    $session = Read-RooIndustriesJsonFile $found
                    $applied = (Outcome $session.backupManifestPath 'priorityClass') -ceq 'applied'
                    if ([int]$session.pollCount -ge 1 -and $applied) { $found }
                } catch { $null }
            }
            Wait-RooIndustriesGameTuneHold $controller $directory
            Write-RooIndustriesOperationJson $raised $profile
            $killed = Stopped $controller
            $run = [pscustomobject]@{ Path = $path; Game = $game }
            $backupPath = [string](Read-RooIndustriesJsonFile $path).backupManifestPath
            $records = @((Read-RooIndustriesJsonFile $backupPath).snapshots | ForEach-Object { $_.controlChanges })
            $record = @($records | Where-Object control -eq 'priorityClass')
            $landed = $killed -and $record.Count -eq 1 -and $record[0].outcome -ceq $point.outcome
            $landed = $landed -and $record[0].proposedValue -ceq $point.target -and (Priority $game) -eq $point.live
            Check $landed "$name stops the controller there"
            if ($other) { $game.PriorityClass = 'BelowNormal' }
            $reopen = Status $run -Recover
            $values = (Priority $game) + ' ' + (Memory $game)
            if ($other) {
                $issue = @($reopen.errors | Where-Object code -eq 'GAME_TUNE_RECOVERY_NEEDS_ATTENTION')
                $refused = $reopen.failed -and $reopen.restorable -and [string]$issue[0].message -ceq $foreign
                $refused = $refused -and $values -eq 'BelowNormal 5'
                Check $refused "$name reopening keeps the other program's value and offers Restore"
                $stop = Join-Path $PSScriptRoot 'Stop-GameTuneSession.ps1'
                $pressed = & $stop -SessionPath $path -ConfirmApply | ConvertFrom-Json
                $after = Status $run
                $summary = 'Game Tune restore completed with 1 restored item(s) and 0 skipped item(s). Left as another ' +
                    "program set it: $probeName CPU priority (BelowNormal)."
                $closed = $pressed.status -eq 'completed' -and -not $pressed.restorable
                $closed = $closed -and $after.completed -and -not $after.restorable -and $pressed.result.summary -ceq $summary
                $closed = $closed -and (Priority $game) + ' ' + (Memory $game) -eq 'BelowNormal 2'
                Check $closed "$name Restore keeps the other value, puts back the rest, says so and closes"
            } else {
                $said = 'Game Tune restore completed with 1 restored item(s) and 0 skipped item(s).'
                $done = $reopen.completed -and $reopen.recoveryPerformed -and -not $reopen.restorable
                $done = $done -and @($reopen.errors).Count -eq 0 -and $values -eq 'Normal 2'
                $done = $done -and [string]@($reopen.latestLogs)[-1].message -ceq $said
                Check $done "$name reopening puts back the original values, says so and offers no Restore"
            }
            if ((Read-RooIndustriesJsonFile $path).restorable) {
                & (Join-Path $PSScriptRoot 'Stop-GameTuneSession.ps1') -SessionPath $path -ConfirmApply | Out-Null
            }
            Stop-RooIndustriesValidationProcess $game
        }
    }

    function CpuRecord([string]$Path) {
        $backup = [string](Read-RooIndustriesJsonFile $Path).backupManifestPath
        $records = @((Read-RooIndustriesJsonFile $backup).snapshots | ForEach-Object { $_.controlChanges })
        return @($records | Where-Object control -eq 'priorityClass')[0]
    }
    function Targeted([string]$Name, [string]$Original, [string[]]$Targets, [string]$Final, [string]$Hook) {
        $directory = Join-Path $root $Name
        $game = Probe $directory
        $game.PriorityClass = $Original
        Set-RooIndustriesProcessMemoryPriority $game 2
        $profile = Join-Path $directory 'profile.json'
        $state = Join-Path $directory 'state'
        $data = $probeProfile | ConvertTo-Json -Depth 5 | ConvertFrom-Json
        $data.foregroundGame.priorityClass = $Targets[0]
        Write-RooIndustriesOperationJson $data $profile
        $parameters = @{ ProfilePath = $profile; StateRoot = $state; PollIntervalSeconds = 1; MaxDurationSeconds = 120; ConfirmApply = $true }
        $controller = StartedWith $directory $Hook $startScript $parameters
        $sessions = Join-Path $state 'game-tune-sessions'
        $next = @($Targets | Select-Object -Skip 1) + @($Final | Where-Object { $_ })
        $index = 0
        foreach ($target in $Targets) {
            $path = Wait-For "$Name CPU priority $target apply" {
                try {
                    $found = Get-RooIndustriesGameTuneLatestSessionFile $sessions
                    $cpu = CpuRecord $found
                    if ($cpu.outcome -ceq 'applied' -and $cpu.proposedValue -ceq $target) { $found }
                } catch { $null }
            }
            Wait-RooIndustriesGameTuneHold $controller $directory
            if ($index -lt $next.Count) {
                $data.foregroundGame.priorityClass = $next[$index]
                Write-RooIndustriesOperationJson $data $profile
            }
            $index++
        }
        return [pscustomobject]@{ Path = $path; Game = $game; Controller = $controller; Folder = $directory }
    }
    function Closed($Run, [string]$Name, [string]$Kept) {
        $values = (Priority $Run.Game) + ' ' + (Memory $Run.Game)
        $stop = Join-Path $PSScriptRoot 'Stop-GameTuneSession.ps1'
        $pressed = & $stop -SessionPath $Run.Path -ConfirmApply | ConvertFrom-Json
        $after = Status $Run
        $summary = 'Game Tune restore completed with 1 restored item(s) and 0 skipped item(s). Left as another ' +
            "program set it: $probeName CPU priority ($Kept)."
        $closed = $values -eq "$Kept 5" -and $pressed.status -eq 'completed' -and -not $pressed.restorable
        $closed = $closed -and $after.completed -and -not $after.restorable -and $pressed.result.summary -ceq $summary
        $closed = $closed -and (Priority $Run.Game) + ' ' + (Memory $Run.Game) -eq "$Kept 2"
        Check $closed "$Name Restore keeps $Kept, puts back the rest, says so and closes"
        Stop-RooIndustriesValidationProcess $Run.Game
    }
    function Refused($Run, [string]$Name, [string]$Kept) {
        $reopen = Status $Run -Recover
        $issue = @($reopen.errors | Where-Object code -eq 'GAME_TUNE_RECOVERY_NEEDS_ATTENTION')
        $refused = $reopen.failed -and $reopen.restorable -and [string]$issue[0].message -ceq $foreign
        Check ($refused -and (Priority $Run.Game) -eq $Kept) "$Name reopening keeps $Kept and offers Restore"
        Closed $Run $Name $Kept
    }

    $run = Targeted 'old-value-recover' 'Normal' @('AboveNormal', 'High') '' ''
    Stop-RooIndustriesValidationProcess $run.Controller
    $run.Game.PriorityClass = 'AboveNormal'
    Refused $run 'old-value-recover' 'AboveNormal'

    $run = Targeted 'old-value-restore' 'Normal' @('AboveNormal', 'High') '' ''
    Complete-RooIndustriesGameTuneHold $run.Controller $run.Folder
    $ended = $run.Controller.ExitCode -eq 0
    $run.Game.PriorityClass = 'AboveNormal'
    $offered = (Status $run).restorable
    Check ($ended -and $offered) 'old-value-restore keeps Restore after the session ends'
    Closed $run 'old-value-restore' 'AboveNormal'

    foreach ($kept in 'Normal', 'AboveNormal') {
        $name = 'third-target-other-' + $kept
        $run = Targeted $name 'BelowNormal' @('Normal', 'AboveNormal', 'High') '' ''
        Stop-RooIndustriesValidationProcess $run.Controller
        $run.Game.PriorityClass = $kept
        Refused $run $name $kept
    }

    $count = "`$global:rooReads = 1 + [int]`$global:rooReads"
    $idle = "$count; if (`$global:rooReads -eq 2) { `$Process.PriorityClass = 'Idle' }"
    $interfere = OnBreak 'Get-RooIndustriesProcessControlReadback' $retarget $idle
    $failedSaved = "Set-PSBreakpoint -Command Write-RooIndustriesGameTuneJsonFile -Action { if (`$global:rooKill) { $kill } " +
        "elseif ($retarget -and `$change.outcome -eq 'failed') { `$global:rooKill = `$true } } | Out-Null"
    foreach ($back in $false, $true) {
        $name = 'failed-retarget' + $(if ($back) { '-back' } else { '' })
        $run = Targeted $name 'Normal' @('AboveNormal') 'High' ($interfere + '; ' + $failedSaved)
        $killed = Stopped $run.Controller
        $cpu = CpuRecord $run.Path
        $landed = $killed -and $cpu.outcome -ceq 'failed' -and $cpu.proposedValue -ceq 'High'
        $landed = $landed -and $cpu.writtenValue -ceq 'AboveNormal' -and (Priority $run.Game) -eq 'Idle'
        Check $landed "$name stops after the failed write is saved"
        if ($back) { $run.Game.PriorityClass = 'AboveNormal' }
        $reopen = Status $run -Recover
        $said = 'Game Tune restore completed with 1 restored item(s) and 0 skipped item(s).'
        if (-not $back) { $said += " Left as another program set it: $probeName CPU priority (Idle)." }
        $values = (Priority $run.Game) + ' ' + (Memory $run.Game)
        $expected = if ($back) { 'Normal 2' } else { 'Idle 2' }
        $done = $reopen.completed -and $reopen.recoveryPerformed -and -not $reopen.restorable
        $done = $done -and @($reopen.errors).Count -eq 0 -and $values -eq $expected
        $done = $done -and [string]@($reopen.latestLogs)[-1].message -ceq $said
        Check $done "$name reopening finishes, says what it kept and offers no Restore"
        Stop-RooIndustriesValidationProcess $run.Game
    }

    $patched = Join-Path $root 'readback-throws'
    Copy-Item -LiteralPath $PSScriptRoot -Destination (Join-Path $patched 'scripts') -Recurse
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\profiles') -Destination (Join-Path $patched 'profiles') -Recurse
    $writer = Join-Path $patched 'scripts\ProcessProfile.Common.ps1'
    $readback = '        $actual = Get-RooIndustriesProcessControlReadback $Process $control'
    $text = [IO.File]::ReadAllText($writer)
    if (-not $text.Contains($readback)) { throw 'The process writer readback was not found.' }
    $throw = "        if (`$control -eq 'priorityClass') { throw 'Windows could not read back CPU priority.' }"
    [IO.File]::WriteAllText($writer, $text.Replace($readback, $throw + "`r`n" + $readback))
    $from = Join-Path $patched 'scripts\Start-GameTuneSession.ps1'
    foreach ($ended in $false, $true) {
        $name = 'readback-throws-' + $(if ($ended) { 'restore' } else { 'recover' })
        $directory = Join-Path $root $name
        $game = Probe $directory
        Set-RooIndustriesProcessMemoryPriority $game 2
        $profile = Join-Path $directory 'profile.json'
        $state = Join-Path $directory 'state'
        Write-RooIndustriesOperationJson $probeProfile $profile
        $parameters = @{ ProfilePath = $profile; StateRoot = $state; PollIntervalSeconds = 1; MaxDurationSeconds = 120; ConfirmApply = $true }
        $controller = StartedWith $directory '' $from $parameters
        $sessions = Join-Path $state 'game-tune-sessions'
        $path = Wait-For "$name first poll" {
            try {
                $found = Get-RooIndustriesGameTuneLatestSessionFile $sessions
                if ([int](Read-RooIndustriesJsonFile $found).pollCount -ge 1) { $found }
            } catch { $null }
        }
        if ($ended) {
            Complete-RooIndustriesGameTuneHold $controller $directory
            $stopped = $controller.ExitCode -eq 0
        }
        else {
            Wait-RooIndustriesGameTuneHold $controller $directory
            Stop-RooIndustriesValidationProcess $controller
            $stopped = $controller.HasExited
        }
        $cpu = CpuRecord $path
        $landed = $stopped -and $cpu.outcome -ceq 'failed' -and $cpu.proposedValue -ceq 'AboveNormal'
        $landed = $landed -and (Priority $game) -eq 'AboveNormal' -and (Memory $game) -eq 5
        Check $landed "$name the write landed but its readback failed"
        $run = [pscustomobject]@{ Path = $path; Game = $game }
        $said = 'Game Tune restore completed with 1 restored item(s) and 0 skipped item(s).'
        if ($ended) {
            $offered = (Status $run).restorable
            $stop = Join-Path $PSScriptRoot 'Stop-GameTuneSession.ps1'
            $pressed = & $stop -SessionPath $path -ConfirmApply | ConvertFrom-Json
            $after = Status $run
            $done = $offered -and $pressed.status -eq 'completed' -and -not $pressed.restorable
            $done = $done -and $after.completed -and -not $after.restorable -and $pressed.result.summary -ceq $said
        } else {
            $reopen = Status $run -Recover
            $done = $reopen.completed -and $reopen.recoveryPerformed -and -not $reopen.restorable
            $done = $done -and @($reopen.errors).Count -eq 0 -and [string]@($reopen.latestLogs)[-1].message -ceq $said
        }
        $done = $done -and (Priority $game) + ' ' + (Memory $game) -eq 'Normal 2'
        Check $done "$name puts back the original CPU priority, says so and offers no Restore"
        Stop-RooIndustriesValidationProcess $game
    }

    $variants = Join-Path $root 'session-variants'
    Copy-Item -LiteralPath $PSScriptRoot -Destination (Join-Path $variants 'scripts') -Recurse
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\profiles') -Destination (Join-Path $variants 'profiles') -Recurse
    function Variant([string]$Name, [string]$Find, [string]$Replace) {
        $text = [IO.File]::ReadAllText($startScript)
        if (-not $text.Contains($Find)) { throw "The session code for $Name was not found." }
        $path = Join-Path $variants "scripts\$Name.ps1"
        [IO.File]::WriteAllText($path, $text.Replace($Find, $Replace))
        return $path
    }
    $secondClock = Variant 'Start-SecondClock' '($stopwatch.Elapsed.TotalSeconds + $PollIntervalSeconds)' '($stopwatch.ElapsedMilliseconds / 1000 + $PollIntervalSeconds)'
    $afterLoop = '    $sessionStatus = if ($errors.Count -gt 0) {'
    $crash = Variant 'Start-CrashAfterLoop' $afterLoop ("    exit 23`r`n" + $afterLoop)
    $noResult = Variant 'Start-NoResult' $afterLoop ("    exit 0`r`n" + $afterLoop)
    $ownEnd = 'The game-tune session ended on its own before the test released it.'
    $expired = 'The game-tune session hold expired before the test released it.'
    foreach ($case in @(
            @{ name = 'hold-second-clock'; script = $secondClock; seconds = 240; poll = 1; said = $ownEnd },
            @{ name = 'hold-expired'; script = $startScript; seconds = 0; poll = 1; said = $expired },
            @{ name = 'hold-late-wait'; script = $startScript; seconds = 5; poll = 60; pause = 'held'; said = $expired },
            @{ name = 'hold-late-release'; script = $startScript; seconds = 5; poll = 60; pause = 'hold'; said = $expired },
            @{ name = 'hold-release-across-poll'; script = $startScript; seconds = 4; poll = 8; said = '' },
            @{ name = 'hold-stale-result'; script = $noResult; seconds = 240; poll = 1; stale = (Join-Path $root 'hold-release-across-poll\result.json'); said = 'The game-tune session left no complete result for this run after its release.' },
            @{ name = 'hold-crash-after-release'; script = $crash; seconds = 240; poll = 1; said = 'The game-tune session exited with code * after its release.' })) {
        $directory = Join-Path $root $case.name
        $game = Probe $directory
        $profile = Join-Path $directory 'profile.json'
        $state = Join-Path $directory 'state'
        Write-RooIndustriesOperationJson $probeProfile $profile
        if ($case.stale) { Copy-Item -LiteralPath $case.stale -Destination (Join-Path $directory 'result.json') }
        $parameters = @{ ProfilePath = $profile; StateRoot = $state; PollIntervalSeconds = $case.poll; MaxDurationSeconds = $case.poll; ConfirmApply = $true }
        $controller = Start-RooIndustriesHeldGameTune $directory '' $case.script $parameters $case.seconds
        $owned.Add($controller) | Out-Null
        $pause = $null
        if ($case.pause) {
            $message = ''
            try { Wait-RooIndustriesGameTuneHold $controller $directory } catch { $message = $_.Exception.Message }
            Check ($message -eq '') "$($case.name) is held before its deadline: $message"
            $pause = Set-PSBreakpoint -Variable $case.pause -Mode Write -Action { Start-Sleep -Milliseconds 5500 }
        }
        $message = ''
        try {
            if ($case.seconds -eq 0 -or $case.pause -eq 'held') { Wait-RooIndustriesGameTuneHold $controller $directory }
            else { Complete-RooIndustriesGameTuneHold $controller $directory }
        } catch { $message = $_.Exception.Message } finally { if ($pause) { Remove-PSBreakpoint -Breakpoint $pause } }
        Check ($message -clike $case.said) "$($case.name) gives its verdict by name: $message"
        if ($case.pause) {
            Check (-not (Test-Path -LiteralPath (Join-Path $directory 'release'))) "$($case.name) writes no release after its deadline"
            Stop-RooIndustriesValidationProcess $controller
        }
        else { Check ($controller.WaitForExit(60000)) "$($case.name) session ends within 60 s" }
        $path = Get-RooIndustriesGameTuneLatestSessionFile (Join-Path $state 'game-tune-sessions')
        if ($path -and (Read-RooIndustriesJsonFile $path).restorable) {
            & (Join-Path $PSScriptRoot 'Stop-GameTuneSession.ps1') -SessionPath $path -ConfirmApply | Out-Null
        }
        Stop-RooIndustriesValidationProcess $game
    }
} catch {
    $failures.Add($_.Exception.Message + ' :: ' + $_.ScriptStackTrace) | Out-Null
    Write-Host ('FAIL ' + $_.Exception.Message + ' :: ' + $_.ScriptStackTrace)
} finally {
    foreach ($process in $owned) {
        try { Stop-RooIndustriesValidationProcess $process } catch { $failures.Add($_.Exception.Message) | Out-Null }
    }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
Write-Host "Write intent recovery: $passes passed, $($failures.Count) failed."
if ($failures.Count) { exit 1 }
