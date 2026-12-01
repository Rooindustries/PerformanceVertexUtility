$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.Governor.ps1')
Set-RooIndustriesValidationNormalPriority
$root = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-governor-backup-$([guid]::NewGuid().ToString('N'))"

try {
    Initialize-GovernorValidation

    $beforeProbe = Start-BusyProbe 'RooIndustriesGovernorBeforeProbe.exe' 20
    $beforeOriginal = [string]$beforeProbe.PriorityClass
    $case = Start-Case 'crashbefore' 40 -Candidates @('RooIndustriesGovernorBeforeProbe.exe')
    [void](Wait-Case { (Test-Priority $beforeProbe 'BelowNormal') -and (Test-Held $case $beforeProbe.Id) })
    [IO.File]::WriteAllText((Join-Path $case.faults "crash-before-restore-$($beforeProbe.Id)"), '')
    $session = Complete-Case $case
    $crashedBefore = $script:governor.ExitCode -eq 9 -and (Test-Priority $beforeProbe 'BelowNormal')
    Remove-Item -LiteralPath (Join-Path $case.faults "crash-before-restore-$($beforeProbe.Id)")
    $undo = Invoke-Undo $case $session
    Test-Case ($crashedBefore -and (Test-Priority $beforeProbe $beforeOriginal) -and @($undo.result.restoredItems).Count -eq 1) `
        'Governor undo after a crash just before a restore write put the original back' `
        "Governor lost the undo of a crash just before a restore write: crashed before the write $crashedBefore, priority $($beforeProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $beforeProbe

    $afterProbe = Start-BusyProbe 'RooIndustriesGovernorAfterProbe.exe' 20
    $afterOriginal = [string]$afterProbe.PriorityClass
    $case = Start-Case 'crashafter' 40 -Candidates @('RooIndustriesGovernorAfterProbe.exe')
    [void](Wait-Case { (Test-Priority $afterProbe 'BelowNormal') -and (Test-Held $case $afterProbe.Id) })
    [IO.File]::WriteAllText((Join-Path $case.faults "crash-after-restore-$($afterProbe.Id)"), '')
    $session = Complete-Case $case
    $crashedAfter = $script:governor.ExitCode -eq 9 -and (Test-Priority $afterProbe $afterOriginal)
    Remove-Item -LiteralPath (Join-Path $case.faults "crash-after-restore-$($afterProbe.Id)")
    $finish = Invoke-Undo $case $session
    $finishedQuietly = $finish.result.status -eq 'rolledBack' -and @($finish.result.restoredItems).Count -eq 0 -and $finish.restorable -eq $false
    $afterProbe.PriorityClass = 'BelowNormal'
    [void](Invoke-Undo $case $session)
    Test-Case ($crashedAfter -and $finishedQuietly -and (Test-Priority $afterProbe 'BelowNormal')) `
        'Governor undo after a crash just after a restore write finished without writing and then let go of the setting' `
        "Governor undo after a crash just after a restore write did not settle it: crashed after the write $crashedAfter, finished quietly $finishedQuietly, priority $($afterProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $afterProbe

    $applyProbe = Start-BusyProbe 'RooIndustriesGovernorApplyProbe.exe' 300
    $applyOriginal = [string]$applyProbe.PriorityClass
    $case = Start-Case 'crashapply' 30 -Candidates @('RooIndustriesGovernorApplyProbe.exe')
    [IO.File]::WriteAllText((Join-Path $case.faults "crash-after-apply-$($applyProbe.Id)"), '')
    $session = Complete-Case $case
    $crashedApply = $script:governor.ExitCode -eq 9 -and (Test-Priority $applyProbe 'BelowNormal')
    Remove-Item -LiteralPath (Join-Path $case.faults "crash-after-apply-$($applyProbe.Id)")
    [void](Invoke-Undo $case $session)
    Test-Case ($crashedApply -and (Test-Priority $applyProbe $applyOriginal)) `
        'Governor undo after a crash just after a restraint write put the original back' `
        "Governor lost the undo of a crash just after a restraint write: crashed after the write $crashedApply, priority $($applyProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $applyProbe

    $pendingProbe = Start-BusyProbe 'RooIndustriesGovernorPendingProbe.exe' 300
    $pendingOriginal = [string]$pendingProbe.PriorityClass
    $case = Start-Case 'pending' 30 -Candidates @('RooIndustriesGovernorPendingProbe.exe')
    [IO.File]::WriteAllText((Join-Path $case.faults "crash-before-intent-$($pendingProbe.Id)"), '')
    $session = Complete-Case $case
    $crashedPending = $script:governor.ExitCode -eq 9 -and (Test-Priority $pendingProbe $pendingOriginal)
    Remove-Item -LiteralPath (Join-Path $case.faults "crash-before-intent-$($pendingProbe.Id)")
    $pendingProbe.PriorityClass = 'BelowNormal'
    $undo = Invoke-Undo $case $session
    Test-Case ($crashedPending -and (Test-Priority $pendingProbe 'BelowNormal') -and (Test-Kept $undo.result $pendingProbe.Id 'BelowNormal')) `
        'Governor undo after a crash before a restraint was marked as started left the value another program set' `
        "Governor undo after a crash before a restraint was marked as started overwrote another program's value: crashed $crashedPending, priority $($pendingProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $pendingProbe

    $overlapProbe = Start-BusyProbe 'RooIndustriesGovernorOverlapProbe.exe' 300
    $overlapOriginal = [string]$overlapProbe.PriorityClass
    $case = Start-Case 'overlap' 12 -Candidates @('RooIndustriesGovernorOverlapProbe.exe')
    [void](Wait-Case { Test-Priority $overlapProbe 'BelowNormal' })
    $session = Complete-Case $case
    $pause = Join-Path $case.faults "pause-$($overlapProbe.Id)"
    [IO.File]::WriteAllText($pause, '')
    $outputA = Join-Path $root 'overlap-undo-a.json'
    $undoA = Invoke-WithFaults $case.faults (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') @('-SessionPath', $session.sessionPath, '-OutputPath', $outputA, '-ConfirmApply')
    while (-not (Test-Path -LiteralPath "$pause.paused") -and -not $undoA.HasExited) { Start-Sleep -Milliseconds 50 }
    $paused = Test-Path -LiteralPath "$pause.paused"
    [void](Invoke-Undo $case $session)
    $restoredByB = Test-Priority $overlapProbe $overlapOriginal
    $overlapProbe.PriorityClass = 'BelowNormal'
    [IO.File]::WriteAllText("$pause.resume", '')
    if (-not $undoA.WaitForExit(60000)) { throw 'The paused undo did not finish.' }
    $resultA = if (Test-Path -LiteralPath $outputA) { Get-Content -LiteralPath $outputA -Raw | ConvertFrom-Json } else { $null }
    Test-Case ($paused -and $restoredByB -and (Test-Priority $overlapProbe 'BelowNormal') -and $null -ne $resultA -and @($resultA.result.restoredItems).Count -eq 0) `
        'Governor undo that waited while another undo finished wrote nothing over the value another program set since' `
        "Governor undo that waited while another undo finished wrote again: paused $paused, other undo restored $restoredByB, priority now $($overlapProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $overlapProbe

    $twiceProbe = Start-BusyProbe 'RooIndustriesGovernorTwiceProbe.exe' 300
    $case = Start-Case 'twice' 12 -Candidates @('RooIndustriesGovernorTwiceProbe.exe')
    [void](Wait-Case { Test-Priority $twiceProbe 'BelowNormal' })
    $session = Complete-Case $case
    $twiceBackup = Get-Content -LiteralPath $session.backupManifestPath -Raw | ConvertFrom-Json
    foreach ($snapshot in @($twiceBackup.snapshots)) {
        $record = @($snapshot.controlChanges | Where-Object { $_.control -eq 'priorityClass' })[0]
        $other = $record | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        $other.proposedValue = 'AboveNormal'
        $snapshot.controlChanges = @($other) + @($snapshot.controlChanges)
    }
    [IO.File]::WriteAllText($session.backupManifestPath, ($twiceBackup | ConvertTo-Json -Depth 12))
    [void](Invoke-Undo $case $session)
    Test-Case (Test-Priority $twiceProbe 'BelowNormal') `
        'Governor undo left a setting alone when its backup held two records for it' `
        "Governor undo wrote a setting whose backup held two records for it: priority $($twiceProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $twiceProbe

    $tornProbe = Start-BusyProbe 'RooIndustriesGovernorTornProbe.exe' 300
    $case = Start-Case 'torn' 12 -Candidates @('RooIndustriesGovernorTornProbe.exe')
    [void](Wait-Case { Test-Priority $tornProbe 'BelowNormal' })
    $session = Complete-Case $case
    $tornTemporary = New-RooIndustriesTemporaryPath $session.backupManifestPath
    [IO.File]::WriteAllText($tornTemporary, ([IO.File]::ReadAllText($session.backupManifestPath)).Substring(0, 40))
    Remove-Item -LiteralPath $session.backupManifestPath
    [IO.File]::SetLastWriteTimeUtc($tornTemporary, [DateTime]::UtcNow.AddMinutes(-1))
    $tornUndo = Invoke-Undo $case $session
    Test-Case ((Test-Priority $tornProbe 'BelowNormal') -and $tornUndo.status -eq 'failed') `
        'Governor undo did not trust a backup that was cut off while it was being saved' `
        "Governor undo used a backup that was cut off while it was being saved: status $($tornUndo.status), priority $($tornProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $tornProbe

    $recoveryProbe = Start-BusyProbe 'RooIndustriesGovernorRecoveryProbe.exe' 300
    $recoveryOriginal = [string]$recoveryProbe.PriorityClass
    $case = Start-Case 'recovery' 12 -Candidates @('RooIndustriesGovernorRecoveryProbe.exe')
    [void](Wait-Case { Test-Priority $recoveryProbe 'BelowNormal' })
    $session = Complete-Case $case
    foreach ($saved in @($session.sessionPath, $session.backupManifestPath)) {
        $temporary = New-RooIndustriesTemporaryPath $saved
        [IO.File]::Move($saved, $temporary)
        [IO.File]::SetLastWriteTimeUtc($temporary, [DateTime]::UtcNow.AddMinutes(-1))
    }
    $recoveredStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -StateRoot $case.state | ConvertFrom-Json
    $recoveredOutput = Join-Path $root 'recovery-undo.json'
    [void](Invoke-WithFaults $case.faults (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') @('-StateRoot', $case.state, '-OutputPath', $recoveredOutput, '-ConfirmApply') -Wait (Join-Path $root 'recovery-undo.log'))
    Test-Case ($recoveredStatus.restorable -eq $true -and (Test-Priority $recoveryProbe $recoveryOriginal)) `
        'Governor status and undo found a session and backup saved under their temporary names' `
        "Governor status and undo missed a session and backup saved under their temporary names: status $($recoveredStatus.status), restorable $($recoveredStatus.restorable), priority $($recoveryProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $recoveryProbe

    $holder = Start-RooIndustriesValidationWindowProbe $root 'RooIndustriesGovernorHolderProbe.exe'
    $probes.Add($holder.process) | Out-Null
    $staleWindow = Start-RooIndustriesValidationWindowProbe $root 'RooIndustriesGovernorBusyProbe.exe' -Busy
    $probes.Add($staleWindow.process) | Out-Null
    $staleId = $staleWindow.process.Id
    $staleWindow.process.Refresh()
    $staleOriginal = [string]$staleWindow.process.PriorityClass
    [void](Set-RooIndustriesValidationForeground $holder)
    $case = Start-Case 'stalerelease' 30
    [void](Wait-Case { (Test-Priority $staleWindow.process 'BelowNormal') -and (Test-Held $case $staleId) })
    $pause = Join-Path $case.faults "pause-decision-$staleId"
    [IO.File]::WriteAllText($pause, '')
    [void](Set-RooIndustriesValidationForeground $staleWindow)
    $pausedRelease = Wait-Case { Test-Path -LiteralPath "$pause.paused" }
    [void](Invoke-Undo $case $null)
    $undoneRelease = Test-Priority $staleWindow.process $staleOriginal
    $staleWindow.process.PriorityClass = 'BelowNormal'
    [IO.File]::WriteAllText("$pause.resume", '')
    [void](Wait-Case { -not (Test-Held $case $staleId) })
    $session = Complete-Case $case
    Test-Case ($pausedRelease -and $undoneRelease -and (Test-Priority $staleWindow.process 'BelowNormal')) `
        'Governor release in front after a finished Undo left the value another program set since' `
        "Governor release in front after a finished Undo wrote again: paused $pausedRelease, undone $undoneRelease, priority now $($staleWindow.process.PriorityClass)"

    $staleWindow.process.PriorityClass = $staleOriginal
    [void](Set-RooIndustriesValidationForeground $holder)
    $finalFaults = Join-Path $root 'stalefinal-faults'
    New-Item -ItemType Directory -Path $finalFaults -Force | Out-Null
    $finalPause = Join-Path $finalFaults 'pause-sample-2'
    [IO.File]::WriteAllText($finalPause, '')
    $case = Start-Case 'stalefinal' 1
    $pausedFinal = Wait-Case { Test-Path -LiteralPath "$finalPause.paused" }
    $heldFinal = (Test-Priority $staleWindow.process 'BelowNormal') -and (Test-Held $case $staleId)
    [void](Invoke-Undo $case $null)
    $undoneFinal = Test-Priority $staleWindow.process $staleOriginal
    $staleWindow.process.PriorityClass = 'BelowNormal'
    [void](Set-RooIndustriesValidationForeground $staleWindow)
    [IO.File]::WriteAllText("$finalPause.resume", '')
    $session = Complete-Case $case
    Test-Case ($pausedFinal -and $heldFinal -and $undoneFinal -and (Test-Priority $staleWindow.process 'BelowNormal')) `
        'Governor final sample after a finished Undo left the value another program set since' `
        "Governor final sample after a finished Undo wrote again: paused $pausedFinal, held $heldFinal, undone $undoneFinal, priority now $($staleWindow.process.PriorityClass)"
    $staleWindow.process.PriorityClass = $staleOriginal
    [void](Set-RooIndustriesValidationForeground $holder)
    $case = Start-Case 'latecooldown' 30 0.3 4
    [void](Wait-Case { (Test-Priority $staleWindow.process 'BelowNormal') -and (Test-Held $case $staleId) })
    $lateBackup = (Get-RooIndustriesValidationSession $case.state).backupManifestPath
    $latePause = Join-Path $case.faults "pause-decision-$staleId"
    [IO.File]::WriteAllText($latePause, '')
    [void](Set-RooIndustriesValidationForeground $staleWindow)
    [void](Wait-Case { Test-Path -LiteralPath "$latePause.paused" })
    $lease = Lock-RooIndustriesOperation $lateBackup
    try {
        [IO.File]::WriteAllText("$latePause.resume", '')
        Start-Sleep -Milliseconds 2500
    } finally { $lease.Dispose() }
    [void](Wait-Case { Test-Priority $staleWindow.process $staleOriginal })
    [void](Set-RooIndustriesValidationForeground $holder)
    [void](Wait-Case { Test-Priority $staleWindow.process 'BelowNormal' })
    $session = Complete-Case $case
    $lateRelease = @($session.restoredItems | Where-Object { $_.processId -eq $staleId }) | Select-Object -First 1
    $lateAgain = @($session.changedItems | Where-Object { $_.processId -eq $staleId } | Sort-Object pollIndex) | Select-Object -Skip 1 -First 1
    Test-Case ($lateRelease -and $lateAgain -and (Get-At $lateAgain.changedAtUtc) -ge (Get-At $lateRelease.restoredAtUtc).AddSeconds(4)) `
        'Governor counted the cooldown from a release that waited for the backup' `
        "Governor counted the cooldown from before a release that waited for the backup: released $($lateRelease.restoredAtUtc), restrained again $($lateAgain.changedAtUtc)"
    [void](Invoke-Undo $case $session)
    $staleWindow.process.PriorityClass = $staleOriginal
    [void](Set-RooIndustriesValidationForeground $holder)

    $heldProbe = Start-BusyProbe 'RooIndustriesGovernorHeldProbe.exe' 300
    $heldOriginal = [string]$heldProbe.PriorityClass
    $case = Start-Case 'heldlock' 12 -Candidates @('RooIndustriesGovernorHeldProbe.exe')
    [void](Wait-Case { Test-Priority $heldProbe 'BelowNormal' })
    $session = Complete-Case $case
    $undoFaults = Join-Path $root 'heldlock-undo-faults'
    New-Item -ItemType Directory -Path $undoFaults -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $undoFaults 'mark-lock'), '')
    $heldOutput = Join-Path $root 'heldlock-undo.json'
    $lease = Lock-RooIndustriesOperation $session.backupManifestPath
    try {
        $heldUndo = Invoke-WithFaults $undoFaults (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') @('-SessionPath', $session.sessionPath, '-OutputPath', $heldOutput, '-ConfirmApply')
        while (-not (Test-Path -LiteralPath (Join-Path $undoFaults 'lock-attempt')) -and -not $heldUndo.HasExited) { Start-Sleep -Milliseconds 20 }
        Start-Sleep -Milliseconds 500
    } finally { $lease.Dispose() }
    if (-not $heldUndo.WaitForExit(60000)) { throw 'The undo that met a held backup did not finish.' }
    $heldResult = if (Test-Path -LiteralPath $heldOutput) { Get-Content -LiteralPath $heldOutput -Raw | ConvertFrom-Json } else { $null }
    Test-Case ($null -ne $heldResult -and $heldResult.status -ne 'failed' -and (Test-Priority $heldProbe $heldOriginal)) `
        'Governor undo waited for a briefly held backup and put the original back' `
        "Governor undo gave up on a briefly held backup: status $($heldResult.status), priority $($heldProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $heldProbe

    $racedApply = Start-BusyProbe 'RooIndustriesGovernorRacedApplyProbe.exe' 300
    $racedApplyOriginal = [string]$racedApply.PriorityClass
    $case = Start-Case 'applyundo' 12 -Candidates @('RooIndustriesGovernorRacedApplyProbe.exe') -CooldownSeconds 60
    $applyPause = Join-Path $case.faults "pause-before-apply-$($racedApply.Id)"
    [IO.File]::WriteAllText($applyPause, '')
    $pausedApply = Wait-Case { Test-Path -LiteralPath "$applyPause.paused" }
    $applyUndoFaults = Join-Path $root 'applyundo-undo-faults'
    New-Item -ItemType Directory -Path $applyUndoFaults -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $applyUndoFaults 'mark-lock'), '')
    $applySession = @(Get-ChildItem -LiteralPath $case.state -Filter 'session.json' -Recurse -File)[0].FullName
    $applyUndoOutput = Join-Path $root 'applyundo-undo.json'
    $applyUndo = Invoke-WithFaults $applyUndoFaults (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') @('-SessionPath', $applySession, '-OutputPath', $applyUndoOutput, '-ConfirmApply')
    while (-not (Test-Path -LiteralPath (Join-Path $applyUndoFaults 'lock-attempt')) -and -not $applyUndo.HasExited) { Start-Sleep -Milliseconds 20 }
    Start-Sleep -Milliseconds 300
    [IO.File]::WriteAllText("$applyPause.resume", '')
    if (-not $applyUndo.WaitForExit(60000)) { throw 'The undo that met a restraint being written did not finish.' }
    $undoneAfterApply = Test-Priority $racedApply $racedApplyOriginal
    $session = Complete-Case $case
    Test-Case ($pausedApply -and $undoneAfterApply -and (Test-Priority $racedApply $racedApplyOriginal)) `
        'Governor undo waited for a restraint being written and then put the original back' `
        "Governor undo ran beside a restraint being written and left it in place: paused $pausedApply, undone $undoneAfterApply, priority $($racedApply.PriorityClass)"
    Stop-RooIndustriesValidationProcess $racedApply

    $newerProbe = Start-BusyProbe 'RooIndustriesGovernorNewerProbe.exe' 300
    $newerOriginal = [string]$newerProbe.PriorityClass
    $case = Start-Case 'olderquiet' 2 -Candidates @('RooIndustriesGovernorNobodyProbe.exe')
    $older = Complete-Case $case
    $case = Start-Case 'newer' 12 -Candidates @('RooIndustriesGovernorNewerProbe.exe')
    [void](Wait-Case { Test-Priority $newerProbe 'BelowNormal' })
    $newer = Complete-Case $case
    $olderDirectory = Join-Path (Split-Path (Split-Path $newer.sessionPath -Parent) -Parent) (Split-Path (Split-Path $older.sessionPath -Parent) -Leaf)
    Copy-Item -LiteralPath (Split-Path $older.sessionPath -Parent) -Destination $olderDirectory -Recurse
    $olderSession = Join-Path $olderDirectory 'session.json'
    [IO.File]::SetLastWriteTimeUtc($olderSession, [DateTime]::UtcNow.AddDays(-1))
    [IO.File]::WriteAllText((New-RooIndustriesTemporaryPath $olderSession), '{"sessionId":"process-gov')
    $latestStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -StateRoot $case.state | ConvertFrom-Json
    $latestOutput = Join-Path $root 'latest-undo.json'
    [void](Invoke-WithFaults $case.faults (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') @('-StateRoot', $case.state, '-OutputPath', $latestOutput, '-ConfirmApply') -Wait (Join-Path $root 'latest-undo.log'))
    Test-Case ($latestStatus.sessionId -eq $newer.sessionId -and $latestStatus.restorable -eq $true -and (Test-Priority $newerProbe $newerOriginal)) `
        'Governor status and undo found the latest restorable session past a half-written older one' `
        "Governor status and undo took a half-written older session for the latest: status session $($latestStatus.sessionId), restorable $($latestStatus.restorable), priority $($newerProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $newerProbe

    $fieldProbe = Start-BusyProbe 'RooIndustriesGovernorFieldProbe.exe' 300
    $fieldOriginal = [string]$fieldProbe.PriorityClass
    $case = Start-Case 'fields' 12 -Candidates @('RooIndustriesGovernorFieldProbe.exe') -GpuPriority 'BelowNormal'
    [void](Wait-Case { (Test-Priority $fieldProbe 'BelowNormal') -and (Test-Held $case $fieldProbe.Id) })
    $session = Complete-Case $case
    [IO.File]::WriteAllText((Join-Path $case.faults "gpu-unreadable-until-$($fieldProbe.Id)"), '3')
    $undo = Invoke-Undo $case $session
    $fieldItem = @($undo.result.restoredItems | Where-Object { $_.processId -eq $fieldProbe.Id }) | Select-Object -First 1
    Test-Case ($fieldItem -and [string]$fieldItem.restoredPriorityClass -eq $fieldOriginal -and $null -eq $fieldItem.restoredGpuPriority) `
        'Governor undo reported only the settings it put back' `
        "Governor undo reported a setting it did not put back: priority $($fieldItem.restoredPriorityClass), GPU $($fieldItem.restoredGpuPriority)"
    [void](Invoke-Undo $case $session)
    Stop-RooIndustriesValidationProcess $fieldProbe

    $calmField = Start-BusyProbe 'RooIndustriesGovernorCalmFieldProbe.exe' 8
    $calmFieldOriginal = [string]$calmField.PriorityClass
    $case = Start-Case 'calmfields' 40 -Candidates @('RooIndustriesGovernorCalmFieldProbe.exe') -GpuPriority 'BelowNormal'
    [void](Wait-Case { (Test-Priority $calmField 'BelowNormal') -and (Test-Held $case $calmField.Id) })
    [IO.File]::WriteAllText((Join-Path $case.faults "gpu-unreadable-until-$($calmField.Id)"), '1')
    [void](Wait-Case { -not (Test-Held $case $calmField.Id) })
    $session = Complete-Case $case
    $calmItems = @($session.restoredItems | Where-Object { $_.processId -eq $calmField.Id } | Sort-Object pollIndex)
    Test-Case ($calmItems.Count -ge 2 -and [string]$calmItems[0].restoredPriorityClass -eq $calmFieldOriginal -and $null -eq $calmItems[0].restoredGpuPriority -and $null -eq $calmItems[-1].restoredPriorityClass) `
        'Governor calm restore reported only the settings each restore put back' `
        "Governor calm restore reported settings it did not put back: $(@($calmItems | ForEach-Object { "poll $($_.pollIndex) priority $($_.restoredPriorityClass) GPU $($_.restoredGpuPriority)" }) -join '; ')"
    Stop-RooIndustriesValidationProcess $calmField

    $duringProbe = Start-BusyProbe 'RooIndustriesGovernorDuringProbe.exe' 300
    $duringOriginal = [string]$duringProbe.PriorityClass
    $case = Start-Case 'during' 20 -Candidates @('RooIndustriesGovernorDuringProbe.exe') -CooldownSeconds 60
    [void](Wait-Case { (Test-Priority $duringProbe 'BelowNormal') -and (Test-Held $case $duringProbe.Id) })
    [void](Invoke-Undo $case $null)
    $undoneDuring = Test-Priority $duringProbe $duringOriginal
    $session = Complete-Case $case
    $duringStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -SessionPath $session.sessionPath | ConvertFrom-Json
    Test-Case ($undoneDuring -and $session.restorable -eq $false -and $duringStatus.restorable -eq $false -and (Test-Priority $duringProbe $duringOriginal)) `
        'Governor session that was undone while running ended with nothing left to restore' `
        "Governor session that was undone while running still offered Restore: undone $undoneDuring, session $($session.restorable), status $($duringStatus.restorable), priority $($duringProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $duringProbe

    $preProbe = Start-BusyProbe 'RooIndustriesGovernorPreLockProbe.exe' 300
    $preOriginal = [string]$preProbe.PriorityClass
    $case = Start-Case 'prelock' 12 -Candidates @('RooIndustriesGovernorPreLockProbe.exe')
    $marker = Join-Path $case.faults 'lock-attempt'
    [IO.File]::WriteAllText((Join-Path $case.faults 'mark-lock'), '')
    [void](Wait-Case { @(Get-ChildItem -LiteralPath $case.state -Filter 'session.json' -Recurse -File -ErrorAction SilentlyContinue).Count -gt 0 })
    $preBackup = Join-Path (@(Get-ChildItem -LiteralPath $case.state -Filter 'session.json' -Recurse -File)[0].DirectoryName) 'backup.json'
    $lease = Lock-RooIndustriesOperation $preBackup
    try {
        Remove-Item -LiteralPath $marker -ErrorAction SilentlyContinue
        $heldFirst = Test-Priority $preProbe $preOriginal
        while (-not (Test-Path -LiteralPath $marker) -and -not $script:governor.HasExited) { Start-Sleep -Milliseconds 20 }
        $preProbe.PriorityClass = 'AboveNormal'
    } finally { $lease.Dispose() }
    [void](Wait-Case { Test-Priority $preProbe 'BelowNormal' })
    $session = Complete-Case $case
    [void](Invoke-Undo $case $session)
    Test-Case ($heldFirst -and (Test-Priority $preProbe 'AboveNormal')) `
        'Governor saved the value another program set while the restraint waited for the backup, and Undo put that value back' `
        "Governor saved the value from before it waited for the backup: held first $heldFirst, priority after Undo $($preProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $preProbe

    $checkProbe = Start-BusyProbe 'RooIndustriesGovernorPrecheckProbe.exe' 300
    $case = Start-Case 'precheck' 12 -Candidates @('RooIndustriesGovernorPrecheckProbe.exe')
    $checkPause = Join-Path $case.faults "pause-before-apply-$($checkProbe.Id)"
    [IO.File]::WriteAllText($checkPause, '')
    $pausedCheck = Wait-Case { Test-Path -LiteralPath "$checkPause.paused" }
    $checkProbe.PriorityClass = 'AboveNormal'
    [IO.File]::WriteAllText("$checkPause.resume", '')
    $session = Complete-Case $case
    [void](Invoke-Undo $case $session)
    Test-Case ($pausedCheck -and (Test-Priority $checkProbe 'AboveNormal')) `
        'Governor left a value another program set between its plan and its restraint write' `
        "Governor wrote over a value another program set between its plan and its restraint write: paused $pausedCheck, priority after Undo $($checkProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $checkProbe

    $flightProbe = Start-BusyProbe 'RooIndustriesGovernorFlightProbe.exe' 300
    $flightOriginal = [string]$flightProbe.PriorityClass
    $case = Start-Case 'inflight' 12 -Candidates @('RooIndustriesGovernorFlightProbe.exe')
    [void](Wait-Case { Test-Priority $flightProbe 'BelowNormal' })
    $flight = Complete-Case $case
    $youngSession = Join-Path (Join-Path (Split-Path (Split-Path $flight.sessionPath -Parent) -Parent) 'process-governor-inflight') 'session.json'
    New-Item -ItemType Directory -Path (Split-Path $youngSession -Parent) -Force | Out-Null
    $youngTemporary = New-RooIndustriesTemporaryPath $youngSession
    [IO.File]::WriteAllText($youngTemporary, [IO.File]::ReadAllText($flight.sessionPath))
    [IO.File]::SetLastWriteTimeUtc($youngTemporary, [DateTime]::UtcNow)
    $youngStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -StateRoot $case.state | ConvertFrom-Json
    [IO.File]::SetLastWriteTimeUtc($youngTemporary, [DateTime]::UtcNow.AddSeconds(-20))
    [IO.File]::WriteAllText((New-RooIndustriesTemporaryPath $youngSession), '{"sessionId":')
    $tornStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -StateRoot $case.state | ConvertFrom-Json
    $flightOutput = Join-Path $root 'inflight-undo.json'
    [void](Invoke-WithFaults $case.faults (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') @('-StateRoot', $case.state, '-OutputPath', $flightOutput, '-ConfirmApply') -Wait (Join-Path $root 'inflight-undo.log'))
    Test-Case ($youngStatus.sessionId -eq $flight.sessionId -and $youngStatus.restorable -eq $true -and $tornStatus.sessionId -eq $flight.sessionId -and $tornStatus.restorable -eq $true -and (Test-Priority $flightProbe $flightOriginal)) `
        'Governor status and undo found the readable session while another session was still being saved' `
        "Governor status and undo lost the readable session while another was being saved: young $($youngStatus.sessionId) $($youngStatus.restorable), torn $($tornStatus.sessionId) $($tornStatus.restorable), priority $($flightProbe.PriorityClass)"
    Stop-RooIndustriesValidationProcess $flightProbe

    $bomProbe = Start-BusyProbe 'RooIndustriesGovernorBomProbe.exe' 300
    $case = Start-Case 'bom' 12 -Candidates @('RooIndustriesGovernorBomProbe.exe')
    [void](Wait-Case { Test-Priority $bomProbe 'BelowNormal' })
    $session = Complete-Case $case
    foreach ($saved in @($session.sessionPath, $session.backupManifestPath)) { [IO.File]::WriteAllBytes($saved, [byte[]](0xEF, 0xBB, 0xBF) + [IO.File]::ReadAllBytes($saved)) }
    $bomStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -SessionPath $session.sessionPath | ConvertFrom-Json
    $agedBackup = New-RooIndustriesTemporaryPath $session.backupManifestPath
    [IO.File]::Move($session.backupManifestPath, $agedBackup)
    [IO.File]::SetLastWriteTimeUtc($agedBackup, [DateTime]::UtcNow.AddSeconds(-20))
    $freshBackup = New-RooIndustriesTemporaryPath $session.backupManifestPath
    [IO.File]::WriteAllText($freshBackup, '{"actionId":')
    $writingStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -SessionPath $session.sessionPath | ConvertFrom-Json
    Remove-Item -LiteralPath $freshBackup
    [IO.File]::Move($agedBackup, $session.backupManifestPath)
    [void](Invoke-Undo $case $session)
    Test-Case ($bomStatus.restorable -eq $true -and $writingStatus.restorable -eq $false) `
        'Governor status read files saved with a byte order mark and waited while a newer backup save was still being written' `
        "Governor status misread saved files: with a byte order mark $($bomStatus.restorable), while a newer save was being written $($writingStatus.restorable)"
    Stop-RooIndustriesValidationProcess $bomProbe

    $quietProbe = Start-BusyProbe 'RooIndustriesGovernorQuietProbe.exe' 300
    $quietOriginal = [string]$quietProbe.PriorityClass
    $case = Start-Case 'readonly' 12 -Candidates @('RooIndustriesGovernorQuietProbe.exe')
    [void](Wait-Case { Test-Priority $quietProbe 'BelowNormal' })
    $session = Complete-Case $case
    $quietTemporary = New-RooIndustriesTemporaryPath $session.backupManifestPath
    [IO.File]::Move($session.backupManifestPath, $quietTemporary)
    [IO.File]::SetLastWriteTimeUtc($quietTemporary, [DateTime]::UtcNow.AddSeconds(-20))
    $lease = Lock-RooIndustriesOperation $session.backupManifestPath
    try {
        $quietStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -SessionPath $session.sessionPath | ConvertFrom-Json
        $published = Test-Path -LiteralPath $session.backupManifestPath
    } finally { $lease.Dispose() }
    $saved = Get-Content -LiteralPath $session.sessionPath -Raw | ConvertFrom-Json
    $saved.restorable = 'false'
    [IO.File]::WriteAllText($session.sessionPath, ($saved | ConvertTo-Json -Depth 32))
    $textStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -SessionPath $session.sessionPath | ConvertFrom-Json
    $saved.restorable = $true
    [IO.File]::WriteAllText($session.sessionPath, ($saved | ConvertTo-Json -Depth 32))
    [void](Invoke-Undo $case $session)
    Test-Case ($quietStatus.restorable -eq $true -and -not $published -and (Test-Path -LiteralPath $quietTemporary) -and (Test-Priority $quietProbe $quietOriginal)) `
        'Governor status read a backup saved under its temporary name without publishing it while another writer held the backup' `
        "Governor status published a backup while another writer held it: restorable $($quietStatus.restorable), published $published, priority after Undo $($quietProbe.PriorityClass)"
    Test-Case ($textStatus.restorable -eq $false) `
        'Governor status counts a session as restorable only when its saved flag is a real true' `
        "Governor status took a text flag for restorable: $($textStatus.restorable)"
    Stop-RooIndustriesValidationProcess $quietProbe
} catch {
    Add-Failure "Governor backup validation failed: $($_.Exception.Message)"
} finally {
    Complete-GovernorValidation
}

Write-GovernorValidationSummary 'Governor backup'
