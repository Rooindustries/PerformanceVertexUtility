$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')

$failures = New-Object System.Collections.Generic.List[string]
$passes = New-Object System.Collections.Generic.List[string]
function Add-Check([bool]$Condition, [string]$Pass, [string]$Fail) {
    if ($Condition) { $passes.Add($Pass) | Out-Null; Write-Host "PASS $Pass" }
    else { $failures.Add($Fail) | Out-Null; Write-Host "FAIL $Fail" }
}
function Write-Json([string]$Path, [object]$Value) {
    New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force | Out-Null
    $Value | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath $Path -Encoding UTF8
}
function Invoke-Stop([string]$Script, [string]$SessionId, [string]$SessionPath, [string]$BackupPath, [string]$OutputPath, [switch]$Confirm, [string]$StateRoot = '') {
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script, '-OutputPath', $OutputPath)
    foreach ($pair in @(@('-SessionId', $SessionId), @('-SessionPath', $SessionPath), @('-BackupPath', $BackupPath), @('-StateRoot', $StateRoot))) { if ($pair[1]) { $arguments += $pair } }
    if ($Confirm) { $arguments += '-ConfirmApply' }
    & powershell.exe @arguments | Out-Null
    $exitCode = $LASTEXITCODE
    $json = if (Test-Path -LiteralPath $OutputPath) { Get-Content -LiteralPath $OutputPath -Raw | ConvertFrom-Json } else { $null }
    return [pscustomobject]@{ ExitCode = $exitCode; Json = $json }
}
function Invoke-Status([string]$Name, [string]$SessionId, [string]$StateRoot, [string]$OutputPath) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot $Name) -SessionId $SessionId -StateRoot $StateRoot -OutputPath $OutputPath | Out-Null
    return Get-Content -LiteralPath $OutputPath -Raw | ConvertFrom-Json
}
function New-SessionFixture([string]$Root, [string]$Kind, [string]$SessionId, [string]$ProfileId) {
    $directory = Join-Path $Root $SessionId
    $sessionPath = Join-Path $directory 'session.json'
    $backupPath = Join-Path $directory 'backup.json'
    $actionId = if ($Kind -eq 'game') { 'performance.gameTune.startSession' } else { 'performance.governor.startSession' }
    Write-Json $backupPath ([pscustomobject]@{
        schemaVersion = 1; backupId = "$Kind-$SessionId-backup"; actionId = $actionId
        sessionId = $SessionId; profileId = $ProfileId; dryRun = $false; snapshots = @()
    })
    Write-Json $sessionPath ([pscustomobject]@{
        schemaVersion = 1; sessionId = $SessionId; profileId = $ProfileId; dryRun = $false
        sessionStatus = 'completed'; status = 'completed'; sessionPath = $sessionPath
        backupManifestPath = $backupPath; restorable = $true; restoredItems = @(); skippedItems = @(); activeRestraints = @(); completedAtUtc = $null
    })
    return [pscustomobject]@{ SessionId = $SessionId; ProfileId = $ProfileId; SessionPath = $sessionPath; BackupPath = $backupPath }
}

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$stateRoot = Join-Path $repoRoot 'backend\state'
$stateBefore = if (Test-Path -LiteralPath $stateRoot) { @(Get-ChildItem -LiteralPath $stateRoot -Force -Recurse).Count } else { 0 }
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-session-binding-' + [guid]::NewGuid().ToString('N'))
$fixture = $null
try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    foreach ($kind in @('game', 'governor')) {
        $script = Join-Path $PSScriptRoot $(if ($kind -eq 'game') { 'Stop-GameTuneSession.ps1' } else { 'Stop-ProcessGovernorSession.ps1' })
        $a = New-SessionFixture $tempRoot $kind "$kind-a" "$kind-profile-a"
        $b = New-SessionFixture $tempRoot $kind "$kind-b" "$kind-profile-b"
        $aSessionHash = (Get-FileHash -LiteralPath $a.SessionPath -Algorithm SHA256).Hash
        $bSessionHash = (Get-FileHash -LiteralPath $b.SessionPath -Algorithm SHA256).Hash

        $matchedOutput = Join-Path $tempRoot "$kind-matched.json"
        $matched = Invoke-Stop $script $a.SessionId $a.SessionPath $a.BackupPath $matchedOutput
        Add-Check ($matched.ExitCode -eq 0 -and $matched.Json.status -eq 'preview' -and $matched.Json.sessionId -ceq $a.SessionId -and [string]::Equals([IO.Path]::GetFullPath($matched.Json.sessionPath), [IO.Path]::GetFullPath($a.SessionPath), [StringComparison]::OrdinalIgnoreCase) -and [string]::Equals([IO.Path]::GetFullPath($matched.Json.backupManifestPath), [IO.Path]::GetFullPath($a.BackupPath), [StringComparison]::OrdinalIgnoreCase)) "$kind restore preview retains exact session and backup identity" "$kind restore preview lost its exact session/backup identity"

        $mismatchOutput = Join-Path $tempRoot "$kind-mismatch.json"
        $mismatch = Invoke-Stop $script $b.SessionId $b.SessionPath $a.BackupPath $mismatchOutput
        Add-Check ($mismatch.ExitCode -ne 0 -and $mismatch.Json.status -eq 'failed' -and $mismatch.Json.errors[0].blocking -eq $true -and (Get-FileHash -LiteralPath $a.SessionPath -Algorithm SHA256).Hash -eq $aSessionHash -and (Get-FileHash -LiteralPath $b.SessionPath -Algorithm SHA256).Hash -eq $bSessionHash) "$kind restore rejects cross-session backup binding without changing either session" "$kind restore accepted or mutated a cross-session backup binding"

        $idMismatchOutput = Join-Path $tempRoot "$kind-id-mismatch.json"
        $idMismatch = Invoke-Stop $script $b.SessionId $a.SessionPath $a.BackupPath $idMismatchOutput
        Add-Check ($idMismatch.ExitCode -ne 0 -and $idMismatch.Json.status -eq 'failed' -and (Get-FileHash -LiteralPath $a.SessionPath -Algorithm SHA256).Hash -eq $aSessionHash) "$kind restore rejects a SessionId that disagrees with SessionPath and backup" "$kind restore accepted a mismatched SessionId"
        $backupBytes = [IO.File]::ReadAllBytes($a.BackupPath)
        foreach ($invalid in @('wrong-action','dry-run','missing-dry-run')) {
            $changedBackup = Get-Content -LiteralPath $a.BackupPath -Raw | ConvertFrom-Json
            if ($invalid -eq 'wrong-action') { $changedBackup.actionId = 'performance.applyProfile' }
            elseif ($invalid -eq 'dry-run') { $changedBackup.dryRun = $true }
            else { $changedBackup.PSObject.Properties.Remove('dryRun') }
            Write-Json $a.BackupPath $changedBackup
            $invalidResult = Invoke-Stop $script $a.SessionId $a.SessionPath $a.BackupPath (Join-Path $tempRoot "$kind-$invalid.json") -Confirm
            Add-Check ($invalidResult.ExitCode -ne 0 -and $invalidResult.Json.status -eq 'failed' -and (Get-FileHash -LiteralPath $a.SessionPath -Algorithm SHA256).Hash -eq $aSessionHash) "$kind rejects $invalid backup before updating the session" "$kind accepted $invalid backup"
            [IO.File]::WriteAllBytes($a.BackupPath, $backupBytes)
        }
        $retry = New-SessionFixture $tempRoot $kind "$kind-retry" "$kind-retry-profile"
        $retryBackup = Get-Content -LiteralPath $retry.BackupPath -Raw | ConvertFrom-Json
        $retryBackup.snapshots = @([pscustomobject]@{ processId=2147483646; processName='RooIndustriesAbsentSessionFixture'; executablePath=(Join-Path $tempRoot 'never-created.exe'); originalPriorityClass='Normal'; processStartTimeUtc='2000-01-01T00:00:00Z' })
        Write-Json $retry.BackupPath $retryBackup
        $failedRestore = Invoke-Stop $script $retry.SessionId $retry.SessionPath $retry.BackupPath (Join-Path $tempRoot "$kind-incomplete.json") -Confirm
        $retrySaved = Get-Content -LiteralPath $retry.SessionPath -Raw | ConvertFrom-Json
        Add-Check ($failedRestore.Json.result.status -eq 'rolledBack' -and -not $failedRestore.Json.restorable -and -not $retrySaved.restorable -and $failedRestore.Json.result.changedItems.Count -eq 0 -and @($failedRestore.Json.skippedItems | Where-Object { $_.outcome -eq 'alreadyClosed' }).Count -eq 1) "$kind restore of an app that already closed finishes without changing a process" "$kind restore of an app that already closed did not finish"
        $runner = Get-Process -Id $PID
        $unverified = New-SessionFixture $tempRoot $kind "$kind-unverified" "$kind-unverified-profile"
        $unverifiedBackup = Get-Content -LiteralPath $unverified.BackupPath -Raw | ConvertFrom-Json
        $unverifiedBackup.snapshots = @([pscustomobject]@{ processId=$PID; processName=$runner.ProcessName; executablePath=$runner.Path; originalPriorityClass='Normal'; processStartTimeUtc='not-recorded' })
        Write-Json $unverified.BackupPath $unverifiedBackup
        $priorityBefore = [string]$runner.PriorityClass
        $unverifiedRestore = Invoke-Stop $script $unverified.SessionId $unverified.SessionPath $unverified.BackupPath (Join-Path $tempRoot "$kind-unverified.json") -Confirm
        $unverifiedSaved = Get-Content -LiteralPath $unverified.SessionPath -Raw | ConvertFrom-Json
        $runner.Refresh()
        Add-Check ($unverifiedRestore.Json.result.status -eq 'failed' -and $unverifiedRestore.Json.restorable -and $unverifiedSaved.restorable -and $unverifiedRestore.Json.result.changedItems.Count -eq 0 -and [string]$runner.PriorityClass -eq $priorityBefore) "$kind incomplete restore of a running app it can't verify keeps its recovery record without changing it" "$kind incomplete restore of an unverified running app discarded recovery evidence or changed it"
        $confirmedOutput = Join-Path $tempRoot "$kind-confirmed.json"
        $confirmed = Invoke-Stop $script $a.SessionId $a.SessionPath $a.BackupPath $confirmedOutput -Confirm
        $saved = Get-Content -LiteralPath $a.SessionPath -Raw | ConvertFrom-Json
        Add-Check ($confirmed.ExitCode -eq 0 -and -not $confirmed.Json.dryRun -and $confirmed.Json.result.status -eq 'rolledBack' -and $confirmed.Json.sessionPath -eq $a.SessionPath -and -not $saved.restorable -and $saved.status -eq 'completed') "$kind confirmed empty restore updates the exact session record" "$kind confirmed empty restore failed to update its session record"

        $stateFolder = Join-Path $tempRoot "$kind-state"
        $crafted = New-SessionFixture (Join-Path $stateFolder $(if ($kind -eq 'game') { 'game-tune-sessions' } else { 'process-governor-sessions' })) $kind "$kind-crafted" "$kind-crafted-profile"
        $outsideId = "..\..\$kind-outside."
        $outsideSession = Join-Path $tempRoot "$kind-outside\session.json"
        $craftedBackup = Get-Content -LiteralPath $crafted.BackupPath -Raw | ConvertFrom-Json
        $craftedBackup.sessionId = $outsideId
        Write-Json $crafted.BackupPath $craftedBackup
        $decoy = Get-Content -LiteralPath $crafted.SessionPath -Raw | ConvertFrom-Json
        $decoy.sessionId = $outsideId
        $decoy.sessionPath = ''
        Write-Json $outsideSession $decoy
        $outsideHash = (Get-FileHash -LiteralPath $outsideSession -Algorithm SHA256).Hash
        $escape = Invoke-Stop $script '' '' $crafted.BackupPath (Join-Path $tempRoot "$kind-outside.json") -Confirm -StateRoot $stateFolder
        $rewritten = (Get-FileHash -LiteralPath $outsideSession -Algorithm SHA256).Hash -ne $outsideHash -or (Test-Path -LiteralPath (Join-Path $tempRoot "$kind-outside\events.jsonl"))
        Add-Check ($escape.ExitCode -ne 0 -and [string]$escape.Json.errors[0].message -clike 'STATE_ID_NOT_SEGMENT:*' -and -not $rewritten) "$kind restore refuses a saved session id that is not one folder name" "$kind restore followed a saved session id outside its state folder: decoy rewritten=$rewritten"
    }
    $policyOutput = Join-Path $tempRoot 'policy-outside.json'
    Write-Json (Join-Path $tempRoot 'policy-outside\session.json') ([pscustomobject]@{ schemaVersion = 1; sessionId = '..\..\policy-outside.'; profileId = 'policy-profile'; sessionStatus = 'completed'; status = 'completed'; restorable = $true })
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Get-ProcessPolicySessionStatus.ps1') -SessionId '..\..\policy-outside.' -StateRoot (Join-Path $tempRoot 'policy-state') -OutputPath $policyOutput | Out-Null
    $policy = Get-Content -LiteralPath $policyOutput -Raw | ConvertFrom-Json
    Add-Check ($policy.status -eq 'failed' -and [string]$policy.errors[0].message -clike 'STATE_ID_NOT_SEGMENT:*') 'process policy status refuses a session id that is not one folder name' "process policy status read a session outside its state folder: returned $($policy.status) $($policy.sessionPath)"
    foreach ($route in @(@('Get-GameTuneSessionStatus.ps1', 'game-tune-sessions'), @('Get-ProcessGovernorSessionStatus.ps1', 'process-governor-sessions'), @('Get-ProcessPolicySessionStatus.ps1', 'process-policy-sessions'))) {
        $statusRoot = Join-Path $tempRoot ('status-' + $route[1])
        $latest = New-SessionFixture (Join-Path $statusRoot $route[1]) 'game' 'latest-session' 'latest-profile'
        $blank = Invoke-Status $route[0] ' ' $statusRoot (Join-Path $statusRoot 'blank.json')
        Add-Check ($blank.status -eq 'failed' -and [string]$blank.errors[0].message -clike 'STATE_ID_NOT_SEGMENT:*') "$($route[0]) refuses a blank session id by name" "$($route[0]) answered a blank session id: returned $($blank.status) $($blank.sessionPath)"
        Write-Json (Join-Path $statusRoot "$($route[1])\other-session\session.json") (Get-Content -LiteralPath $latest.SessionPath -Raw | ConvertFrom-Json)
        $alias = Invoke-Status $route[0] 'other-session' $statusRoot (Join-Path $statusRoot 'alias.json')
        Add-Check ($alias.status -eq 'failed' -and [string]$alias.errors[0].message -clike 'STATE_ID_NOT_SEGMENT:*') "$($route[0]) refuses a folder whose saved session has another id" "$($route[0]) answered with another session's record: returned $($alias.status) $($alias.sessionPath)"
    }

    New-RooIndustriesFixtureFolder $tempRoot
    $fixtureExe = Join-Path $tempRoot 'RooStateIdFixture.exe'
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') -Destination $fixtureExe
    $fixture = Start-Process -FilePath $fixtureExe -ArgumentList '-t 127.0.0.1' -WindowStyle Hidden -PassThru
    $applyProfile = Get-Content -LiteralPath (Join-Path $repoRoot 'backend\profiles\game-session.profile.json') -Raw | ConvertFrom-Json
    $applyProfile.protectedCatalogPath = Join-Path $repoRoot 'backend\profiles\protected-processes.json'
    $applyProfile.foregroundGame.processNames = @(); $applyProfile.targetGames = @()
    $applyProfile.rules = @(@{ ruleId = 'state-id-fixture'; enabled = $true; match = @{ processNames = @('RooStateIdFixture.exe') }; action = @{ actionType = 'setPriority'; priorityClass = 'BelowNormal' } })
    $applyProfilePath = Join-Path $tempRoot 'apply-profile.json'
    function Invoke-Apply([string]$Name, [string]$ProfileId, [string[]]$Recovery = @()) {
        $applyProfile.profileId = $ProfileId
        Write-Json $applyProfilePath $applyProfile
        $fixture.PriorityClass = 'Normal'
        $output = Join-Path $tempRoot "$Name.json"
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Apply-ProcessProfile.ps1') -ProfilePath $applyProfilePath -StateRoot (Join-Path $tempRoot 'apply-state') -OutputPath $output -ConfirmApply @Recovery | Out-Null
        $fixture.Refresh()
        $json = Get-Content -LiteralPath $output -Raw | ConvertFrom-Json
        return [pscustomobject]@{ Refused = [string]$json.errors[0].message -clike 'STATE_ID_NOT_SEGMENT:*'; Priority = [string]$fixture.PriorityClass }
    }
    $byId = Invoke-Apply 'apply-profile-id' 'x\..\..\..\escape'
    $escaped = @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter 'escape-*').Count -gt 0
    Add-Check ($byId.Refused -and -not $escaped -and $byId.Priority -eq 'Normal') 'profile apply refuses a profile id that is not one folder name before changing the process' "profile apply wrote its backup outside the state folder: escaped=$escaped priority=$($byId.Priority)"
    $generation = [guid]::NewGuid().ToString('N')
    $journal = Join-Path $tempRoot 'apply-journal\process-apply.json'
    $spacedBackup = Join-Path $tempRoot "apply-journal\process-profile-backups\ $generation\backup.json"
    Write-Json $journal ([pscustomobject]@{ generation = " $generation"; path = $spacedBackup })
    $byJournal = Invoke-Apply 'apply-journal' 'state-id-fixture' @('-RecoveryJournal', $journal, '-RecoveryGeneration', " $generation")
    $written = Test-Path -LiteralPath $spacedBackup
    Add-Check ($byJournal.Refused -and -not $written -and $byJournal.Priority -eq 'Normal') 'profile apply refuses a generation that is not the id the app made' "profile apply used a generation the app did not make: backup written=$written priority=$($byJournal.Priority)"
    $lockFolder = Join-Path $tempRoot 'apply-journal-unlocked'
    $beforeLock = Invoke-Apply 'apply-before-lock' 'state-id-fixture' @('-RecoveryJournal', (Join-Path $lockFolder 'process-apply.json'), '-RecoveryGeneration', $generation.ToUpperInvariant())
    $locked = Test-Path -LiteralPath $lockFolder
    Add-Check ($beforeLock.Refused -and -not $locked) 'profile apply checks the generation before taking the apply lock' "profile apply took the apply lock before checking the generation: lock folder made=$locked"

    foreach ($case in @(@('cleanup-empty', 'fixture-good', '---'), @('cleanup-shared', 'fixture a', 'fixture-a'))) {
        $cleanupRoot = Join-Path $tempRoot $case[0]
        $items = @(foreach ($index in 1, 2) {
            $target = Join-Path $cleanupRoot "leftover-$index.txt"
            Write-Json $target 'fixture leftover'
            [pscustomobject]@{ itemId = $case[$index]; type = 'file'; target = $target; protected = $false }
        })
        Write-Json (Join-Path $cleanupRoot 'official.json') ([pscustomobject]@{ commands = @() })
        Write-Json (Join-Path $cleanupRoot 'manifest.json') ([pscustomobject]@{ manifestId = $case[0]; appId = 'fixture:state-id'; items = $items })
        $output = Join-Path $cleanupRoot 'result.json'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Invoke-UninstallCleanupExecution.ps1') -OfficialPreviewPath (Join-Path $cleanupRoot 'official.json') -CleanupManifestPath (Join-Path $cleanupRoot 'manifest.json') -FixtureRoot $cleanupRoot -OutputPath $output -ConfirmApply -AllowDisposableFixtureApply -OfficialUninstallCommandApproved -CleanupDeletionManifestApproved | Out-Null
        $cleanup = Get-Content -LiteralPath $output -Raw | ConvertFrom-Json
        $kept = @($items | Where-Object { Test-Path -LiteralPath $_.target }).Count
        $backedUp = Test-Path -LiteralPath (Join-Path $cleanupRoot '_roo-cleanup-backup')
        Add-Check ([string]$cleanup.errors[0].message -clike 'STATE_ID_NOT_SEGMENT:*' -and $kept -eq 2 -and -not $backedUp) "$($case[0]) checks every backup name before the first copy or delete" "$($case[0]) copied or deleted before checking every backup name: kept $kept of 2, backup folder made=$backedUp"
    }

    $protectedHost = Join-Path $tempRoot 'protected-host'
    foreach ($name in 'Optimizer.Host.dll', 'hostpolicy.dll', 'Optimizer.Host.exe') { Write-Json (Join-Path $protectedHost $name) '' }
    $protectedPreview = Join-Path $tempRoot 'protected-preview.json'
    $operation = [guid]::NewGuid()
    $canonical = $operation.ToString('N')
    foreach ($form in @(@('canonical', $canonical), @('upper case', $canonical.ToUpperInvariant()), @('leading space', " $canonical"), @('trailing newline', "$canonical`n"), @('braced', $operation.ToString('B')), @('dashed', $operation.ToString('D')), @('parent folder', "..\$canonical"))) {
        Write-Json $protectedPreview ([pscustomobject]@{ operationId = $form[1] })
        $message = try { & (Join-Path $PSScriptRoot 'Invoke-ProtectedGameSession.ps1') -Action Start -PreviewPath $protectedPreview -ReviewHash 'unreviewed' -HostDirectory $protectedHost -ConfirmApply | Out-Null; '' } catch { $_.Exception.Message }
        $refused = $message -clike 'STATE_ID_NOT_SEGMENT: The protected session id*'
        if ($form[0] -eq 'canonical') { Add-Check (-not $refused) 'protected Start passes the id the app makes on to the native check' "protected Start refused the id the app makes: $message" }
        else { Add-Check $refused "protected Start refuses a $($form[0]) id before the native check" "protected Start sent a $($form[0]) id to the native check: $message" }
    }
} finally {
    if ($fixture -and -not $fixture.HasExited) { $fixture.Kill(); [void]$fixture.WaitForExit(5000) }
    if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force }
}
$stateAfter = if (Test-Path -LiteralPath $stateRoot) { @(Get-ChildItem -LiteralPath $stateRoot -Force -Recurse).Count } else { 0 }
Add-Check ($stateBefore -eq $stateAfter -and $stateAfter -eq 0) 'Session binding fixtures leave backend/state empty' "Session binding fixtures changed backend/state: before=$stateBefore after=$stateAfter"
Add-Check (-not (Test-Path -LiteralPath $tempRoot)) 'Session binding fixtures remove their temporary files' 'Session binding fixture files remain'

if ($failures.Count -gt 0) {
    Write-Host "FAIL Session restore binding validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
    exit 1
}
Write-Host "PASS Session restore binding validation completed. $($passes.Count) checks passed."
