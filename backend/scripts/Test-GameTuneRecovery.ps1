param([switch]$InMemory, [string]$OutRoot = '')

$ErrorActionPreference = 'Stop'
if ($InMemory) {
    $source = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    if ([string]::IsNullOrWhiteSpace($OutRoot)) { $OutRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-game-tune-ownership-' + [guid]::NewGuid().ToString('N').Substring(0, 6)) }
    & (Join-Path $source 'tools/validation/GameTune/Test-GameTuneRecoveryOwnership.ps1') -Source $source -Out $OutRoot
    exit $LASTEXITCODE
}
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
. (Join-Path $PSScriptRoot 'GameTuneSession.Common.ps1')
$root = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-tune-recovery-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$failures = New-Object System.Collections.Generic.List[string]
$owned = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$passes = 0
function Check([bool]$Ok, [string]$Message) {
    if ($Ok) { $script:passes++; Write-Host "PASS $Message" }
    else { $failures.Add($Message) | Out-Null; Write-Host "FAIL $Message" }
}
function Wait-For([scriptblock]$Probe) {
    $deadline = [datetime]::UtcNow.AddSeconds(45)
    while ([datetime]::UtcNow -lt $deadline) { $value = & $Probe; if ($value) { return $value }; Start-Sleep -Milliseconds 100 }
    throw 'The disposable session did not reach its checkpoint.'
}
function Priority($Process) { $Process.Refresh(); return [string]$Process.PriorityClass }
function Probe([string]$Directory) {
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $exe = Join-Path $Directory 'RooIndustriesRecoveryProbe.exe'
    Copy-Item "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" $exe
    $process = Start-Process $exe -ArgumentList '-NoProfile','-WindowStyle','Hidden','-Command','Start-Sleep -Seconds 600' -WindowStyle Hidden -PassThru
    $owned.Add($process) | Out-Null
    Start-Sleep -Milliseconds 800
    $process.PriorityClass = 'Normal'
    return $process
}
function Interrupted([string]$Name, [switch]$AppOwner, [int]$Duration = 120) {
    $directory = Join-Path $root $Name
    $game = Probe $directory
    $profile = Join-Path $directory 'profile.json'
    $state = Join-Path $directory 'state'
    $reviewPath = Join-Path $directory 'review.json'
    $scripts = $PSScriptRoot.Replace("'", "''")
    $profileData = [pscustomobject]@{ schemaVersion = 1; profileId = 'recovery-probe'; name = 'Recovery probe'; profileKind = 'process-controls'; foregroundGame = @{ ruleId = 'recovery-game'; processNames = @('RooIndustriesRecoveryProbe.exe'); priorityClass = 'AboveNormal'; reason = 'Disposable recovery probe.' }; protectedCatalogPath = (Join-Path $PSScriptRoot '..\profiles\protected-processes.json'); targetGames = @(); rules = @(); safeCandidates = @(); protectedCompanions = @(); protectedPreviewProcessNames = @() }
    Write-RooIndustriesOperationJson $profileData $profile
    $review = & (Join-Path $PSScriptRoot 'Start-GameTuneSession.ps1') -ProfilePath $profile -PollIntervalSeconds 1 -MaxDurationSeconds 1 | ConvertFrom-Json
    $reviewArgs = ''
    if ($null -ne $review.review) {
        Write-RooIndustriesOperationJson $review.review $reviewPath
        $reviewArgs = " -ReviewPath '$reviewPath' -ReviewSha256 '$((Get-FileHash $reviewPath).Hash)'"
    }
    $command = "& '$scripts\Start-GameTuneSession.ps1' -ProfilePath '$profile' -StateRoot '$state' -PollIntervalSeconds 1 -MaxDurationSeconds 120$reviewArgs -ConfirmApply"
    $appController = $null
    if ($AppOwner) {
        $appController = Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile','-WindowStyle','Hidden','-Command','Start-Sleep -Seconds 600' -WindowStyle Hidden -PassThru
        $owned.Add($appController) | Out-Null
        $command += " -ControllerProcessId $($appController.Id) -ControllerStartTimeUtc '$($appController.StartTime.ToUniversalTime().ToString('o'))'"
    }
    $command = $command.Replace('-MaxDurationSeconds 120', "-MaxDurationSeconds $Duration")
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $controller = Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile','-EncodedCommand',$encoded -WindowStyle Hidden -PassThru
    $owned.Add($controller) | Out-Null
    $sessionPath = Wait-For { $path = Get-RooIndustriesGameTuneLatestSessionFile (Join-Path $state 'game-tune-sessions'); if ($path -and (Priority $game) -eq 'AboveNormal') { $path } }
    Wait-For { try { $saved = Read-RooIndustriesJsonFile $sessionPath; $backup = [string]$saved.backupManifestPath; [int]$saved.pollCount -ge 1 -and $backup -and (Test-Path -LiteralPath $backup) -and @((Read-RooIndustriesJsonFile $backup).snapshots | ForEach-Object { $_.controlChanges } | Where-Object outcome -eq 'applied').Count } catch { $false } } | Out-Null
    return [pscustomobject]@{ Game = $game; Controller = $controller; App = $appController; Path = $sessionPath; Directory = $directory }
}
function Status($Run, [switch]$Recover) {
    if ($Recover) { return (& (Join-Path $PSScriptRoot 'Get-GameTuneSessionStatus.ps1') -SessionPath $Run.Path -RecoverInterrupted | ConvertFrom-Json) }
    return (& (Join-Path $PSScriptRoot 'Get-GameTuneSessionStatus.ps1') -SessionPath $Run.Path | ConvertFrom-Json)
}
function Finish($Run) {
    Stop-RooIndustriesValidationProcess $Run.Controller
    Stop-RooIndustriesValidationProcess $Run.App
    $session = Read-RooIndustriesJsonFile $Run.Path
    if ($session.restorable) { & (Join-Path $PSScriptRoot 'Stop-GameTuneSession.ps1') -SessionPath $Run.Path -ConfirmApply | Out-Null }
    Stop-RooIndustriesValidationProcess $Run.Game
}
try {
    New-Item -ItemType Directory -Path $root | Out-Null
    Set-RooIndustriesValidationNormalPriority
    $run = Interrupted 'crash'
    $active = Status $run -Recover
    Check ($active.active -and (Priority $run.Game) -eq 'AboveNormal') 'A live controller remains active and tuned during recovery reads'
    $saved = Read-RooIndustriesJsonFile $run.Path
    Check ($saved.ownerProcessId -eq $run.Controller.Id -and $saved.ownerStartTimeUtc) 'The session records its controller identity before changing the probe'
    Stop-RooIndustriesValidationProcess $run.Controller
    $readOnly = Status $run
    Check ($readOnly.active -and (Priority $run.Game) -eq 'AboveNormal') 'A plain status read does not change process controls'
    $recovered = Status $run -Recover
    Check ($recovered.completed -and $recovered.recoveryPerformed -and -not $recovered.restorable -and (Priority $run.Game) -eq 'Normal') 'Restarting the app after a controller crash restores the original priority and reports changed readings'
    $bytes = [IO.File]::ReadAllBytes($run.Path)
    $again = Status $run -Recover
    Check ($again.completed -and -not $again.recoveryPerformed -and [Convert]::ToBase64String($bytes) -eq [Convert]::ToBase64String([IO.File]::ReadAllBytes($run.Path))) 'Repeated app refreshes leave the recovered session and cached readings unchanged'
    Finish $run

    $run = Interrupted 'restarted-game'
    Stop-RooIndustriesValidationProcess $run.Controller
    Stop-RooIndustriesValidationProcess $run.Game
    $replacement = Probe (Join-Path $run.Directory 'replacement')
    $recovered = Status $run -Recover
    Check ($recovered.completed -and -not $recovered.restorable -and (Priority $replacement) -eq 'Normal') 'After all original processes end, recovery leaves a replacement game unchanged'
    Stop-RooIndustriesValidationProcess $replacement
    Finish $run

    $run = Interrupted 'foreign-value'
    Stop-RooIndustriesValidationProcess $run.Controller
    $run.Game.PriorityClass = 'High'
    $failed = Status $run -Recover
    Check ($failed.failed -and $failed.restorable -and (Priority $run.Game) -eq 'High' -and @($failed.errors | Where-Object code -eq 'GAME_TUNE_RECOVERY_NEEDS_ATTENTION').Count -eq 1) 'Recovery preserves another program value and retains the backup with a clear error'
    $run.Game.PriorityClass = 'AboveNormal'
    $again = Status $run -Recover
    Check ($again.failed -and (Priority $run.Game) -eq 'AboveNormal') 'A failed recovery does not retry on later refreshes'
    Finish $run

    $run = Interrupted 'owner-id-reused'
    Stop-RooIndustriesValidationProcess $run.Controller
    $session = Read-RooIndustriesJsonFile $run.Path
    $session | Add-Member ownerProcessId $PID -Force
    $session | Add-Member ownerStartTimeUtc ((Get-Process -Id $PID).StartTime.ToUniversalTime().AddSeconds(-30).ToString('o')) -Force
    Write-RooIndustriesOperationJson $session $run.Path
    $recovered = Status $run -Recover
    Check ($recovered.completed -and (Priority $run.Game) -eq 'Normal') 'A reused controller process ID cannot keep an interrupted session active'
    Finish $run

    $run = Interrupted 'missing-backup'
    Stop-RooIndustriesValidationProcess $run.Controller
    $session = Read-RooIndustriesJsonFile $run.Path
    $backupBytes = [IO.File]::ReadAllBytes($session.backupManifestPath)
    Remove-Item -LiteralPath $session.backupManifestPath
    $failed = Status $run -Recover
    Check ($failed.failed -and $failed.restorable -and (Priority $run.Game) -eq 'AboveNormal') 'A missing backup keeps the process unchanged and reports recovery attention'
    [IO.File]::WriteAllBytes($session.backupManifestPath, $backupBytes)
    Finish $run

    $run = Interrupted 'app-crash' -AppOwner
    Stop-RooIndustriesValidationProcess $run.App
    $exited = $run.Controller.WaitForExit(15000)
    $after = Status $run
    Check ($exited -and $after.completed -and -not $after.restorable -and (Priority $run.Game) -eq 'Normal') 'An app crash makes its live backend restore the game without another app launch'
    Finish $run

    $run = Interrupted 'backend-crash' -AppOwner
    Stop-RooIndustriesValidationProcess $run.Controller
    $recovered = Status $run -Recover
    Check ($recovered.completed -and -not $run.App.HasExited -and (Priority $run.Game) -eq 'Normal') 'An app refresh recovers a crashed backend even while the app owner is still alive'
    Finish $run

    $run = Interrupted 'completed-before-app-crash' -AppOwner -Duration 2
    $exited = $run.Controller.WaitForExit(15000)
    $before = Status $run -Recover
    Check ($exited -and $before.restorable -and (Priority $run.Game) -eq 'AboveNormal') 'A completed session keeps its Restore while its app is still open'
    Stop-RooIndustriesValidationProcess $run.App
    $recovered = Status $run -Recover
    Check ($recovered.completed -and $recovered.recoveryPerformed -and -not $recovered.restorable -and (Priority $run.Game) -eq 'Normal') 'Reopening the app also recovers a session that finished just before the app crashed and reports changed readings'
    Finish $run

    $run = Interrupted 'hidden-restore' -AppOwner -Duration 2
    Check ($run.Controller.WaitForExit(15000)) 'The first session completes before another Start'
    $profile = Join-Path $run.Directory 'profile.json'
    $state = Join-Path $run.Directory 'state'
    $reviewPath = Join-Path $run.Directory 'second-review.json'
    $review = & (Join-Path $PSScriptRoot 'Start-GameTuneSession.ps1') -ProfilePath $profile -PollIntervalSeconds 1 -MaxDurationSeconds 1 | ConvertFrom-Json
    $arguments = @{}
    if ($null -ne $review.review) {
        Write-RooIndustriesOperationJson $review.review $reviewPath
        $arguments = @{ ReviewPath = $reviewPath; ReviewSha256 = (Get-FileHash $reviewPath).Hash }
    }
    $second = & (Join-Path $PSScriptRoot 'Start-GameTuneSession.ps1') -ProfilePath $profile -StateRoot $state -PollIntervalSeconds 1 -MaxDurationSeconds 1 -ControllerProcessId $run.App.Id -ControllerStartTimeUtc $run.App.StartTime.ToUniversalTime().ToString('o') @arguments -ConfirmApply | ConvertFrom-Json
    Check ($second.status -eq 'completed' -and -not $second.restorable -and -not [string]::IsNullOrWhiteSpace($second.sessionPath) -and (Test-Path -LiteralPath $second.sessionPath -PathType Leaf) -and $second.sessionPath -ne $run.Path) 'A second Start on the tuned game creates a separate empty session'
    $before = & (Join-Path $PSScriptRoot 'Get-GameTuneSessionStatus.ps1') -StateRoot $state -RecoverInterrupted | ConvertFrom-Json
    Check ($before.restorable -and $before.sessionPath -eq $run.Path) 'A newer empty session cannot hide the older Restore'
    Stop-RooIndustriesValidationProcess $run.App
    $after = & (Join-Path $PSScriptRoot 'Get-GameTuneSessionStatus.ps1') -StateRoot $state -RecoverInterrupted | ConvertFrom-Json
    $original = Status $run
    Check ($after.recoveryPerformed -and -not $original.restorable -and (Priority $run.Game) -eq 'Normal') 'Reopening recovers the older session behind the newer empty session'
    Finish $run

    $run = Interrupted 'unreadable-controller' -AppOwner -Duration 2
    Check ($run.Controller.WaitForExit(15000)) 'The controller identity fixture finishes tuning'
    Stop-RooIndustriesValidationProcess $run.App
    $session = Read-RooIndustriesJsonFile $run.Path
    $session.ownerStartTimeUtc = 'unreadable'
    Write-RooIndustriesOperationJson $session $run.Path
    $failed = Status $run -Recover
    Check ($failed.failed -and $failed.restorable -and (Priority $run.Game) -eq 'AboveNormal' -and @($failed.errors | Where-Object code -eq 'GAME_TUNE_RECOVERY_NEEDS_ATTENTION').Count -eq 1) 'An unreadable app controller keeps its backup and reports recovery attention'
    Finish $run

    $run = Interrupted 'unreadable-identity'
    Stop-RooIndustriesValidationProcess $run.Controller
    $session = Read-RooIndustriesJsonFile $run.Path
    $backupBytes = [IO.File]::ReadAllBytes($session.backupManifestPath)
    $backup = Read-RooIndustriesJsonFile $session.backupManifestPath
    foreach ($snapshot in @($backup.snapshots)) { $snapshot.processStartTimeUtc = $null }
    Write-RooIndustriesOperationJson $backup $session.backupManifestPath
    $failed = Status $run -Recover
    Check ($failed.failed -and $failed.restorable -and (Priority $run.Game) -eq 'AboveNormal') 'An unverified saved process identity keeps its value and backup'
    [IO.File]::WriteAllBytes($session.backupManifestPath, $backupBytes)
    Finish $run

    $kill = 'Stop-Process -Id $PID -Force'
    $scripts = $PSScriptRoot.Replace("'", "''")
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
    function StartedWith([string]$Hook, [string]$Command) {
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Hook + '; ' + $Command))
        $shell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $arguments = @('-NoProfile', '-EncodedCommand', $encoded)
        $process = Start-Process $shell -ArgumentList $arguments -WindowStyle Hidden -PassThru
        $owned.Add($process) | Out-Null
        return $process
    }
    function Stopped($Process) {
        $exited = $Process.WaitForExit(60000)
        Stop-RooIndustriesValidationProcess $Process
        return ($exited -and $Process.ExitCode -ne 0)
    }
    function KilledBy([string]$Hook, [string]$Command) { return Stopped (StartedWith $Hook $Command) }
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
                $reviewArgs = "-ReviewPath '$reviewPath' -ReviewSha256 '$((Get-FileHash $reviewPath).Hash)'"
                $command = "& '$scripts\Start-GameTuneSession.ps1' -ProfilePath '$profile' -StateRoot '$state' " +
                    "-PollIntervalSeconds 1 -MaxDurationSeconds 120 $reviewArgs -ConfirmApply"
                $killed = KilledBy $point.hook $command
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
    $command = "& '$scripts\Apply-ProcessProfile.ps1' -ProfilePath '$profile' -TargetGameProcessName '$probeName' " +
        "-StateRoot '$state' -ConfirmApply"
    $killed = KilledBy $hook $command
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
            $command = "& '$scripts\Start-GameTuneSession.ps1' -ProfilePath '$profile' -StateRoot '$state' " +
                "-PollIntervalSeconds 1 -MaxDurationSeconds 120 -ConfirmApply"
            $controller = StartedWith $point.hook $command
            $sessions = Join-Path $state 'game-tune-sessions'
            $path = Wait-For {
                try {
                    $found = Get-RooIndustriesGameTuneLatestSessionFile $sessions
                    $session = Read-RooIndustriesJsonFile $found
                    $applied = (Outcome $session.backupManifestPath 'priorityClass') -ceq 'applied'
                    if ([int]$session.pollCount -ge 1 -and $applied) { $found }
                } catch { $null }
            }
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
    function Targeted([string]$Name, [string]$Original, [string[]]$Targets, [string]$Final, [string]$Hook, [int]$Duration) {
        $directory = Join-Path $root $Name
        $game = Probe $directory
        $game.PriorityClass = $Original
        Set-RooIndustriesProcessMemoryPriority $game 2
        $profile = Join-Path $directory 'profile.json'
        $state = Join-Path $directory 'state'
        $data = $probeProfile | ConvertTo-Json -Depth 5 | ConvertFrom-Json
        $data.foregroundGame.priorityClass = $Targets[0]
        Write-RooIndustriesOperationJson $data $profile
        $command = "& '$scripts\Start-GameTuneSession.ps1' -ProfilePath '$profile' -StateRoot '$state' " +
            "-PollIntervalSeconds 1 -MaxDurationSeconds $Duration -ConfirmApply"
        $controller = StartedWith $Hook $command
        $sessions = Join-Path $state 'game-tune-sessions'
        $next = @($Targets | Select-Object -Skip 1) + @($Final | Where-Object { $_ })
        $index = 0
        foreach ($target in $Targets) {
            $path = Wait-For {
                try {
                    $found = Get-RooIndustriesGameTuneLatestSessionFile $sessions
                    $cpu = CpuRecord $found
                    if ($cpu.outcome -ceq 'applied' -and $cpu.proposedValue -ceq $target) { $found }
                } catch { $null }
            }
            if ($index -lt $next.Count) {
                $data.foregroundGame.priorityClass = $next[$index]
                Write-RooIndustriesOperationJson $data $profile
            }
            $index++
        }
        return [pscustomobject]@{ Path = $path; Game = $game; Controller = $controller }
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

    $run = Targeted 'old-value-recover' 'Normal' @('AboveNormal', 'High') '' '' 120
    Stop-RooIndustriesValidationProcess $run.Controller
    $run.Game.PriorityClass = 'AboveNormal'
    Refused $run 'old-value-recover' 'AboveNormal'

    $run = Targeted 'old-value-restore' 'Normal' @('AboveNormal', 'High') '' '' 12
    $ended = $run.Controller.WaitForExit(60000) -and $run.Controller.ExitCode -eq 0
    $run.Game.PriorityClass = 'AboveNormal'
    $offered = (Status $run).restorable
    Check ($ended -and $offered) 'old-value-restore keeps Restore after the session ends'
    Closed $run 'old-value-restore' 'AboveNormal'

    foreach ($kept in 'Normal', 'AboveNormal') {
        $name = 'third-target-other-' + $kept
        $run = Targeted $name 'BelowNormal' @('Normal', 'AboveNormal', 'High') '' '' 120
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
        $run = Targeted $name 'Normal' @('AboveNormal') 'High' ($interfere + '; ' + $failedSaved) 120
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
} catch {
    $failures.Add($_.Exception.Message + ' :: ' + $_.ScriptStackTrace) | Out-Null
    Write-Host ('FAIL ' + $_.Exception.Message + ' :: ' + $_.ScriptStackTrace)
} finally {
    foreach ($process in $owned) { try { Stop-RooIndustriesValidationProcess $process } catch { $failures.Add($_.Exception.Message) | Out-Null } }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
Write-Host "Game Tune recovery: $passes passed, $($failures.Count) failed."
if ($failures.Count) { exit 1 }
