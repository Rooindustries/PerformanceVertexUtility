$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.Governor.ps1')
Set-RooIndustriesValidationNormalPriority
$root = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-governor-restore-$([guid]::NewGuid().ToString('N'))"

try {
    Initialize-GovernorValidation
    $holder = Start-RooIndustriesValidationWindowProbe $root 'RooIndustriesGovernorHolderProbe.exe'
    $probes.Add($holder.process) | Out-Null
    $busy = Start-RooIndustriesValidationWindowProbe $root 'RooIndustriesGovernorBusyProbe.exe' -Busy
    $probes.Add($busy.process) | Out-Null
    $busyId = $busy.process.Id
    $busy.process.Refresh()
    $original = [string]$busy.process.PriorityClass

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $holder)
    $case = Start-Case 'other' 25
    [void](Wait-Case { (Test-Priority $busy.process 'BelowNormal') -and (Test-Held $case $busyId) })
    $busy.process.PriorityClass = 'AboveNormal'
    [void](Set-RooIndustriesValidationForeground $busy)
    $ended = Wait-Case { -not (Test-Held $case $busyId) }
    $kept = [string]$busy.process.PriorityClass
    $busy.process.PriorityClass = 'BelowNormal'
    $session = Complete-Case $case
    Test-Case ($ended -and $kept -eq 'AboveNormal' -and $session.status -eq 'completed' -and (Test-Kept $session.result $busyId 'AboveNormal')) `
        'Governor release in front kept the priority another program set, finished and named the kept value' `
        "Governor release in front did not keep another program's priority as a finished run: ended $ended, priority $kept, status $($session.status), $($session.result.summary)"
    [void](Invoke-Undo $case $session)
    Test-Case (Test-Priority $busy.process 'BelowNormal') `
        'Governor undo after a release in front left the value another program set later' `
        "Governor undo after a release in front overwrote the value another program set later: $($busy.process.PriorityClass)"

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $holder)
    $planned = Start-BusyProbe 'RooIndustriesGovernorPlannedProbe.exe' 300
    $raced = Start-BusyProbe 'RooIndustriesGovernorRacedProbe.exe' 300
    $unread = Start-BusyProbe 'RooIndustriesGovernorUnreadProbe.exe' 300
    $late = Start-BusyProbe 'RooIndustriesGovernorLateProbe.exe' 300
    $undoOriginal = [string]$unread.PriorityClass
    $case = Start-Case 'undo' 12 -Candidates @('RooIndustriesGovernorPlannedProbe.exe','RooIndustriesGovernorRacedProbe.exe','RooIndustriesGovernorUnreadProbe.exe','RooIndustriesGovernorLateProbe.exe')
    [void](Wait-Case { @($planned, $raced, $unread, $late | Where-Object { -not (Test-Priority $_ 'BelowNormal') }).Count -eq 0 })
    $session = Complete-Case $case
    $planned.PriorityClass = 'AboveNormal'
    [IO.File]::WriteAllText((Join-Path $case.faults "race-$($raced.Id)"), '')
    [IO.File]::WriteAllText((Join-Path $case.faults "unreadable-$($unread.Id)"), '')
    [IO.File]::WriteAllText((Join-Path $case.faults "late-$($late.Id)"), '')
    $undo = Invoke-Undo $case $session
    $raced.Refresh()
    $racedValue = [string]$raced.PriorityClass
    $unreadSkip = @($undo.result.skippedItems | Where-Object { $_.processId -eq $unread.Id -and [string]$_.reason -like 'Current priority class could not be read*' })
    Test-Case ((Test-Priority $planned 'AboveNormal') -and (Test-Kept $undo.result $planned.Id 'AboveNormal')) `
        'Governor undo that keeps a value another program set beforehand names it' `
        "Governor undo did not keep and name a value another program set beforehand: $($undo.result.summary)"
    Test-Case ($racedValue -eq 'AboveNormal' -and (Test-Kept $undo.result $raced.Id 'AboveNormal')) `
        'Governor undo that meets a value another program set during the write keeps it and names it' `
        "Governor undo did not keep and name a value another program set during the write: priority ${racedValue}, $($undo.result.summary)"
    Test-Case ((Test-Priority $late 'AboveNormal') -and (Test-Kept $undo.result $late.Id 'AboveNormal') -and @($undo.result.skippedItems | Where-Object { $_.processId -eq $late.Id }).Count -eq 0) `
        'Governor undo that meets a value another program set while it checked its write keeps it and names it' `
        "Governor undo did not keep and name a value another program set while it checked its write: priority $($late.PriorityClass), $($undo.result.summary)"
    Test-Case ((Test-Priority $unread 'BelowNormal') -and $unreadSkip.Count -eq 1 -and $undo.restorable -eq $true -and @($undo.result.leftAsSetItems | Where-Object { $_.processId -eq $unread.Id }).Count -eq 0) `
        'Governor undo left a value it could not read alone, said why and kept the restore available' `
        "Governor undo treated a value it could not read as settled: priority $($unread.PriorityClass), skipped $($unreadSkip.Count), restorable $($undo.restorable)"
    Remove-Item -LiteralPath (Join-Path $case.faults "unreadable-$($unread.Id)")
    $retry = Invoke-Undo $case $session
    Test-Case ((Test-Priority $unread $undoOriginal) -and $retry.result.status -eq 'rolledBack' -and $retry.restorable -eq $false -and (Test-Priority $planned 'AboveNormal') -and (Test-Priority $raced 'AboveNormal')) `
        'Governor undo run again once the value could be read finished and kept the other programs'' values' `
        "Governor undo run again ended $($retry.result.status), restorable $($retry.restorable): $($retry.result.summary)"
    $unread.PriorityClass = 'BelowNormal'
    [void](Invoke-Undo $case $session)
    Test-Case (Test-Priority $unread 'BelowNormal') `
        'Governor undo run once more after a finished undo left the value another program set since' `
        "Governor undo run once more overwrote the value another program set since: $($unread.PriorityClass)"
    foreach ($probe in @($planned, $raced, $unread, $late)) { Stop-RooIndustriesValidationProcess $probe }

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $holder)
    $keptProbe = Start-BusyProbe 'RooIndustriesGovernorKeptProbe.exe' 20
    $racedProbe = Start-BusyProbe 'RooIndustriesGovernorRacedProbe.exe' 20
    $unreadProbe = Start-BusyProbe 'RooIndustriesGovernorUnreadProbe.exe' 20
    $lateProbe = Start-BusyProbe 'RooIndustriesGovernorLateProbe.exe' 20
    $calmOriginal = [string]$keptProbe.PriorityClass
    $case = Start-Case 'calm' 45 -Candidates @('RooIndustriesGovernorKeptProbe.exe','RooIndustriesGovernorRacedProbe.exe','RooIndustriesGovernorUnreadProbe.exe','RooIndustriesGovernorLateProbe.exe')
    [void](Wait-Case { @($keptProbe, $racedProbe, $unreadProbe, $lateProbe | Where-Object { -not ((Test-Priority $_ 'BelowNormal') -and (Test-Held $case $_.Id)) }).Count -eq 0 })
    $keptProbe.PriorityClass = 'AboveNormal'
    [IO.File]::WriteAllText((Join-Path $case.faults "race-$($racedProbe.Id)"), '')
    [IO.File]::WriteAllText((Join-Path $case.faults "late-$($lateProbe.Id)"), '')
    $unreadFlag = Join-Path $case.faults "unreadable-$($unreadProbe.Id)"
    [IO.File]::WriteAllText($unreadFlag, '')
    [void](Wait-Case { (Test-Path -LiteralPath "$unreadFlag.reads") -and (Get-Item -LiteralPath "$unreadFlag.reads").Length -ge 3 })
    $unreadHeld = (Test-Priority $unreadProbe 'BelowNormal') -and (Test-Held $case $unreadProbe.Id) -and (Test-Saved (Get-RooIndustriesValidationSession $case.state).backupManifestPath $unreadProbe.Id)
    Remove-Item -LiteralPath $unreadFlag
    $unreadReleased = Wait-Case { Test-Priority $unreadProbe $calmOriginal }
    [void](Wait-Case { -not (Test-Held $case $keptProbe.Id) -and -not (Test-Held $case $racedProbe.Id) -and -not (Test-Held $case $lateProbe.Id) })
    $session = Complete-Case $case
    Test-Case ((Test-Priority $keptProbe 'AboveNormal') -and (Test-Kept $session.result $keptProbe.Id 'AboveNormal') -and -not (Test-Saved $session.backupManifestPath $keptProbe.Id)) `
        'Governor calm restore kept the priority another program set beforehand and named it' `
        "Governor calm restore did not keep and name the priority another program set beforehand: $($session.result.summary)"
    Test-Case ((Test-Priority $racedProbe 'AboveNormal') -and (Test-Kept $session.result $racedProbe.Id 'AboveNormal') -and -not (Test-Saved $session.backupManifestPath $racedProbe.Id)) `
        'Governor calm restore kept the priority another program set during the write and named it' `
        "Governor calm restore did not keep and name the priority another program set during the write: priority $($racedProbe.PriorityClass), $($session.result.summary)"
    Test-Case ((Test-Priority $lateProbe 'AboveNormal') -and (Test-Kept $session.result $lateProbe.Id 'AboveNormal') -and @($session.errors).Count -eq 0) `
        'Governor calm restore kept the priority another program set while it checked its write, with no error' `
        "Governor calm restore did not settle a value another program set while it checked its write: priority $($lateProbe.PriorityClass), errors $(@($session.errors).Count), $($session.result.summary)"
    Test-Case ($unreadHeld -and $unreadReleased -and @($session.result.leftAsSetItems | Where-Object { $_.processId -eq $unreadProbe.Id }).Count -eq 0) `
        'Governor kept the restraint it could not read, retried it and released it once it could' `
        "Governor gave up a restraint it could not read: held while unreadable $unreadHeld, released after $unreadReleased"
    Test-Case ($session.status -eq 'completed' -and $session.result.status -eq 'success') `
        'Governor run whose restores kept other programs'' values finished' `
        "Governor run whose restores kept other programs' values ended $($session.status)/$($session.result.status): $(@($session.errors | ForEach-Object { $_.message }) -join '; ')"
    $keptProbe.PriorityClass = 'BelowNormal'
    [void](Invoke-Undo $case $session)
    Test-Case (Test-Priority $keptProbe 'BelowNormal') `
        'Governor undo after a finished restore left the value another program set later' `
        "Governor undo after a finished restore overwrote the value another program set later: $($keptProbe.PriorityClass)"
    foreach ($probe in @($keptProbe, $racedProbe, $unreadProbe, $lateProbe)) { Stop-RooIndustriesValidationProcess $probe }

    $gpuProbe = Start-BusyProbe 'RooIndustriesGovernorGpuProbe.exe' 20
    $gpuOriginal = [string]$gpuProbe.PriorityClass
    $case = Start-Case 'gpu' 45 -Candidates @('RooIndustriesGovernorGpuProbe.exe') -GpuPriority 'BelowNormal'
    [void](Wait-Case { (Test-Priority $gpuProbe 'BelowNormal') -and (Test-Held $case $gpuProbe.Id) })
    $gpuOwned = @(@((Get-RooIndustriesValidationSession $case.state).changedItems) | Where-Object { $_.processId -eq $gpuProbe.Id } | ForEach-Object { @($_.appliedControls) } | Where-Object { $_.control -eq 'gpuPriority' }).Count -gt 0
    $gpuFlag = Join-Path $case.faults "gpu-unreadable-$($gpuProbe.Id)"
    [IO.File]::WriteAllText($gpuFlag, '')
    [void](Wait-Case { (Test-Path -LiteralPath "$gpuFlag.reads") -and (Get-Item -LiteralPath "$gpuFlag.reads").Length -ge 3 })
    $gpuHeld = (Test-Priority $gpuProbe 'BelowNormal') -and (Test-Held $case $gpuProbe.Id) -and (Test-Saved (Get-RooIndustriesValidationSession $case.state).backupManifestPath $gpuProbe.Id)
    Remove-Item -LiteralPath $gpuFlag
    $gpuReleased = Wait-Case { (Test-Priority $gpuProbe $gpuOriginal) -and -not (Test-Held $case $gpuProbe.Id) }
    $session = Complete-Case $case
    Test-Case ($gpuOwned -and $gpuHeld -and $gpuReleased) `
        'Governor kept a restraint whose GPU priority it could not read and released it once it could' `
        "Governor gave up a restraint whose GPU priority it could not read: GPU restrained $gpuOwned, held while unreadable $gpuHeld, released after $gpuReleased"
    [void](Invoke-Undo $case $session)
    Stop-RooIndustriesValidationProcess $gpuProbe

    $partialProbe = Start-BusyProbe 'RooIndustriesGovernorPartialProbe.exe' 20
    $partialOriginal = [string]$partialProbe.PriorityClass
    $case = Start-Case 'partial' 45 -Candidates @('RooIndustriesGovernorPartialProbe.exe') -GpuPriority 'BelowNormal'
    [void](Wait-Case { (Test-Priority $partialProbe 'BelowNormal') -and (Test-Held $case $partialProbe.Id) })
    $refuse = Join-Path $case.faults "refuse-restore-$($partialProbe.Id)-gpuPriority"
    [IO.File]::WriteAllText($refuse, '')
    $refused = Wait-Case { Test-Path -LiteralPath "$refuse.hits" }
    $partialRestored = Wait-Case { Test-Priority $partialProbe $partialOriginal }
    $partialProbe.PriorityClass = 'BelowNormal'
    Remove-Item -LiteralPath $refuse
    $partialReleased = Wait-Case { -not (Test-Held $case $partialProbe.Id) }
    $session = Complete-Case $case
    $gpuRestore = @($session.restoredItems | Where-Object { $_.processId -eq $partialProbe.Id } | ForEach-Object { @($_.restoredControls) } | Where-Object { $_.control -eq 'gpuPriority' })
    Test-Case ($refused -and $partialRestored -and $partialReleased -and $gpuRestore.Count -ge 1 -and (Test-Priority $partialProbe 'BelowNormal')) `
        'Governor retried only the setting it could not put back and left the priority another program set since' `
        "Governor retry of a partial restore took back a finished setting: refused $refused, priority restored $partialRestored, released $partialReleased, GPU restored $($gpuRestore.Count), priority now $($partialProbe.PriorityClass), errors $(@($session.errors | ForEach-Object { $_.message }) -join '; ')"
    [void](Invoke-Undo $case $session)
    Stop-RooIndustriesValidationProcess $partialProbe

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
} catch {
    Add-Failure "Governor restore validation failed: $($_.Exception.Message)"
} finally {
    Complete-GovernorValidation
}

Write-GovernorValidationSummary 'Governor restore'
