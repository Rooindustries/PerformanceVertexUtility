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
} catch {
    Add-Failure "Governor backup validation failed: $($_.Exception.Message)"
} finally {
    Complete-GovernorValidation
}

Write-GovernorValidationSummary 'Governor backup'
