$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.Governor.ps1')
Set-RooIndustriesValidationNormalPriority
$root = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-governor-foreground-$([guid]::NewGuid().ToString('N'))"

try {
    Initialize-GovernorValidation
    $holder = Start-RooIndustriesValidationWindowProbe $root 'RooIndustriesGovernorHolderProbe.exe'
    $probes.Add($holder.process) | Out-Null
    $busy = Start-RooIndustriesValidationWindowProbe $root 'RooIndustriesGovernorBusyProbe.exe' -Busy
    $probes.Add($busy.process) | Out-Null
    $busyId = $busy.process.Id
    $busy.process.Refresh()
    $original = [string]$busy.process.PriorityClass

    $cooldown = 8
    [void](Set-RooIndustriesValidationForeground $holder)
    $case = Start-Case 'front' 45 0.3 $cooldown
    $restrained = Wait-Case { Test-Priority $busy.process 'BelowNormal' }
    $front = Set-RooIndustriesValidationForeground $busy
    $released = Wait-Case { Test-Priority $busy.process $original }
    $back = Set-RooIndustriesValidationForeground $holder
    [void](Wait-Case { Test-Priority $busy.process 'BelowNormal' })
    $session = Complete-Case $case
    $polls = @($session.polls)
    $changed = @($session.changedItems | Where-Object { $_.processId -eq $busyId } | Sort-Object pollIndex)
    $release = @($session.restoredItems | Where-Object { $_.processId -eq $busyId -and (Get-At $_.restoredAtUtc) -ge $front }) | Select-Object -First 1
    $releaseLimit = Get-RooIndustriesValidationFirstPollAfter $polls $front
    Test-Case ($restrained -and $released -and $release -and $release.pollIndex -le $releaseLimit) `
        "Governor released the busy app in poll $($release.pollIndex), the first poll after it came to the front was $releaseLimit" `
        "Governor did not release the busy app within one poll of it coming to the front: restrained $restrained, released $released, first poll after $releaseLimit"
    $again = @($changed | Where-Object { $release -and $_.pollIndex -gt $release.pollIndex }) | Select-Object -First 1
    $from = if ($release -and (Get-At $release.restoredAtUtc).AddSeconds($cooldown) -gt $back) { (Get-At $release.restoredAtUtc).AddSeconds($cooldown) } else { $back }
    $againLimit = Get-RooIndustriesValidationFirstPollAfter $polls $from
    Test-Case ($again -and (Get-At $again.changedAtUtc) -ge $from -and $again.pollIndex -le $againLimit) `
        "Governor restrained the app again in poll $($again.pollIndex), after it left the front and the cooldown ended" `
        "Governor did not treat the app as background again once it left the front and the cooldown ended: restraints at polls $(@($changed | ForEach-Object { $_.pollIndex }) -join ','), first eligible $againLimit"
    [void](Invoke-Undo $case $session)

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $busy)
    $case = Start-Case 'empty' 25
    [void](Wait-Case { (Get-RooIndustriesValidationPollCount $case.state) -ge 1 })
    $emptyDesktop = Enter-RooIndustriesValidationEmptyDesktop
    $polled = Wait-Case { (Get-RooIndustriesValidationPollCount $case.state) -ge 3 }
    $unknownPriority = [string]$busy.process.PriorityClass
    Exit-RooIndustriesValidationEmptyDesktop $emptyDesktop
    $emptyDesktop = $null
    [void](Set-RooIndustriesValidationForeground $busy)
    $session = Complete-Case $case
    $busy.process.Refresh()
    Test-Case ($polled -and $unknownPriority -eq $original -and @($session.changedItems | Where-Object { $_.processId -eq $busyId }).Count -eq 0) `
        'Governor changed nothing while Windows reported no foreground window' `
        "Governor restrained the app in front while Windows reported no foreground window: polled $polled, priority $unknownPriority"
    [void](Invoke-Undo $case $session)

    $busy.process.PriorityClass = $original
    $busySeconds = 4
    [void](Set-RooIndustriesValidationForeground $busy)
    $case = Start-Case 'flip' 50 $busySeconds 2
    $lastLeft = $null
    foreach ($probe in @($holder, $busy, $holder, $busy, $holder)) {
        $count = Get-RooIndustriesValidationPollCount $case.state
        [void](Wait-Case { (Get-RooIndustriesValidationPollCount $case.state) -ge $count + 1 })
        $lastLeft = Set-RooIndustriesValidationForeground $probe
    }
    [void](Wait-Case { Test-Priority $busy.process 'BelowNormal' })
    $flipFront = Set-RooIndustriesValidationForeground $busy
    [void](Wait-Case { Test-Priority $busy.process $original })
    $flipLeft = Set-RooIndustriesValidationForeground $holder
    [void](Wait-Case { Test-Priority $busy.process 'BelowNormal' })
    $session = Complete-Case $case
    $flipChanged = @($session.changedItems | Where-Object { $_.processId -eq $busyId } | Sort-Object pollIndex)
    $first = $flipChanged | Select-Object -First 1
    Test-Case ($first -and (Get-At $first.changedAtUtc) -ge $lastLeft.AddSeconds($busySeconds) -and [double]$first.sustainedSeconds -ge $busySeconds) `
        "Governor kept the alt-tabbed app free until it was busy for $busySeconds seconds after leaving the front" `
        "Governor restrained the alt-tabbed app too early or never: left $($lastLeft.ToString('o')), restrained $($first.changedAtUtc) after $($first.sustainedSeconds) seconds"
    $flipRelease = @($session.restoredItems | Where-Object { $_.processId -eq $busyId -and (Get-At $_.restoredAtUtc) -ge $flipFront }) | Select-Object -First 1
    $flipAgain = @($flipChanged | Where-Object { $flipRelease -and $_.pollIndex -gt $flipRelease.pollIndex }) | Select-Object -First 1
    $earliest = $flipLeft.AddSeconds($busySeconds)
    if ($flipRelease -and (Get-At $flipRelease.restoredAtUtc).AddSeconds(2) -gt $earliest) { $earliest = (Get-At $flipRelease.restoredAtUtc).AddSeconds(2) }
    Test-Case ($flipRelease -and $flipAgain -and (Get-At $flipAgain.changedAtUtc) -ge $earliest -and [double]$flipAgain.sustainedSeconds -ge $busySeconds) `
        'Governor released the alt-tabbed app in front and waited for the full busy time and the cooldown before restraining it again' `
        "Governor restrained the alt-tabbed app again too early or never: released $($flipRelease.restoredAtUtc), left $($flipLeft.ToString('o')), restrained $($flipAgain.changedAtUtc)"
    [void](Invoke-Undo $case $session)

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $holder)
    $case = Start-Case 'final' 1
    [void](Wait-Case { Test-Priority $busy.process 'BelowNormal' })
    $finalFront = Set-RooIndustriesValidationForeground $busy
    $session = Complete-Case $case
    $lastPoll = @($session.polls) | Select-Object -Last 1
    $finalRelease = @($session.restoredItems | Where-Object { $_.processId -eq $busyId -and $_.pollIndex -eq $lastPoll.pollIndex })
    Test-Case ((Test-Priority $busy.process $original) -and $finalRelease.Count -eq 1 -and $session.restorable -eq $false -and (Get-At $lastPoll.capturedAtUtc) -ge $finalFront) `
        "Governor released the app brought to the front during its final sample in poll $($lastPoll.pollIndex)" `
        "Governor left the app brought to the front during its final sample restrained: priority $($busy.process.PriorityClass), restorable $($session.restorable)"
    [void](Invoke-Undo $case $session)

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $busy)
    $case = Start-Case 'firstpoll' 30 -SampleMilliseconds 1500
    [void](Wait-Case { Test-Path -LiteralPath (Join-Path $case.faults '1.sample-start') })
    $firstLeft = Set-RooIndustriesValidationForeground $holder
    $firstSampled = Test-Path -LiteralPath (Join-Path $case.faults '1.sample-end')
    [void](Wait-Case { Test-Priority $busy.process 'BelowNormal' })
    [void](Set-RooIndustriesValidationForeground $busy)
    [void](Wait-Case { Test-Priority $busy.process $original })
    $samples = @(Get-ChildItem -LiteralPath $case.faults -Filter '*.sample-start' -File).Count
    [void](Wait-Case { Test-Path -LiteralPath (Join-Path $case.faults "$($samples + 1).sample-start") })
    $laterSample = $samples + 1
    $laterLeft = Set-RooIndustriesValidationForeground $holder
    $laterSampled = Test-Path -LiteralPath (Join-Path $case.faults "$laterSample.sample-end")
    [void](Wait-Case { Test-Priority $busy.process 'BelowNormal' })
    $session = Complete-Case $case
    $firstChanged = @($session.changedItems | Where-Object { $_.processId -eq $busyId } | Sort-Object pollIndex)
    Test-Case (-not $firstSampled -and $firstChanged.Count -ge 1 -and $firstChanged[0].pollIndex -ge 2) `
        "Governor counted no busy time from the first sample, begun while the app was in front: restrained in poll $($firstChanged[0].pollIndex)" `
        "Governor counted busy time from the first sample, begun while the app was in front: left during sample 1 ($(-not $firstSampled)), restraints at polls $(@($firstChanged | ForEach-Object { $_.pollIndex }) -join ',')"
    $laterChanged = @($firstChanged | Where-Object { (Get-At $_.changedAtUtc) -ge $laterLeft }) | Select-Object -First 1
    Test-Case (-not $laterSampled -and $laterChanged -and $laterChanged.pollIndex -gt $laterSample) `
        "Governor counted no busy time from a later sample begun while the app was in front: left during sample $laterSample, restrained in poll $($laterChanged.pollIndex)" `
        "Governor counted busy time from a later sample begun while the app was in front: left during sample $laterSample ($(-not $laterSampled)), restrained in poll $($laterChanged.pollIndex)"
    [void](Invoke-Undo $case $session)

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $busy)
    $case = Start-Case 'open' 15 -ProtectForeground $false
    [void](Wait-Case { Test-Priority $busy.process 'BelowNormal' })
    $session = Complete-Case $case
    $openChanged = @($session.changedItems | Where-Object { $_.processId -eq $busyId } | Sort-Object pollIndex)
    Test-Case ($openChanged.Count -ge 1 -and $openChanged[0].pollIndex -eq 1) `
        'Governor counted the busy time of the app in front like any other when the profile does not protect it' `
        "Governor skipped busy time of the app in front although the profile does not protect it: restraints at polls $(@($openChanged | ForEach-Object { $_.pollIndex }) -join ',')"
    [void](Invoke-Undo $case $session)

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $holder)
    $case = Start-Case 'gate' 110 4
    [void](Wait-Case { (Get-RooIndustriesValidationPollCount $case.state) -ge 1 })
    $gate = [Threading.Mutex]::new($false, $gateName)
    [void]$gate.WaitOne()
    [void](Set-RooIndustriesValidationForeground $busy)
    $firstMiss = Wait-Case { Test-Path -LiteralPath (Join-Path $case.faults '3.sample-start') }
    $gateLeft = Set-RooIndustriesValidationForeground $holder
    $secondMiss = Wait-Case { Test-Path -LiteralPath (Join-Path $case.faults '4.sample-start') }
    $gate.ReleaseMutex()
    $gate.Dispose()
    $gate = $null
    [void](Wait-Case { Test-Priority $busy.process 'BelowNormal' })
    $session = Complete-Case $case
    $gateChanged = @($session.changedItems | Where-Object { $_.processId -eq $busyId } | Sort-Object pollIndex) | Select-Object -First 1
    $clockStart = if ($gateChanged) { (Get-At $gateChanged.changedAtUtc).AddSeconds(-1 * [double]$gateChanged.sustainedSeconds) } else { [DateTime]::MinValue }
    Test-Case ($firstMiss -and $secondMiss -and $gateChanged -and $clockStart -ge $gateLeft -and [double]$gateChanged.sustainedSeconds -ge 4) `
        'Governor counted no busy time across two polls that could not take the rule lock' `
        "Governor counted busy time from before two polls that could not take the rule lock: both missed $($firstMiss -and $secondMiss), restrained $($gateChanged.changedAtUtc) after $($gateChanged.sustainedSeconds) seconds, left $($gateLeft.ToString('o'))"
    [void](Invoke-Undo $case $session)

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $holder)
    $gate = [Threading.Mutex]::new($false, $gateName)
    [void]$gate.WaitOne()
    $case = Start-Case 'focus' 15
    $focusWaited = Wait-Case { Test-Path -LiteralPath (Join-Path $case.faults '1.sample-end') }
    [void](Set-RooIndustriesValidationForeground $busy)
    $gate.ReleaseMutex()
    $gate.Dispose()
    $gate = $null
    $session = Complete-Case $case
    $focusChanged = @($session.changedItems | Where-Object { $_.processId -eq $busyId })
    Test-Case ($focusWaited -and $focusChanged.Count -eq 0 -and (Test-Priority $busy.process $original)) `
        'Governor decided with the app in front when focus moved to it while the rule lock was held' `
        "Governor restrained an app that came to the front while the rule lock was held: restraints at polls $(@($focusChanged | ForEach-Object { $_.pollIndex }) -join ',')"
    [void](Invoke-Undo $case $session)

    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $holder)
    $gate = [Threading.Mutex]::new($false, $gateName)
    [void]$gate.WaitOne()
    $case = Start-Case 'focusback' 15
    [void](Wait-Case { Test-Path -LiteralPath (Join-Path $case.faults '1.sample-start') })
    [void](Set-RooIndustriesValidationForeground $busy)
    $backWaited = Wait-Case { Test-Path -LiteralPath (Join-Path $case.faults '1.sample-end') }
    [void](Set-RooIndustriesValidationForeground $holder)
    $gate.ReleaseMutex()
    $gate.Dispose()
    $gate = $null
    $session = Complete-Case $case
    $backFirst = @($session.changedItems | Where-Object { $_.processId -eq $busyId -and $_.pollIndex -eq 1 })
    Test-Case ($backWaited -and $backFirst.Count -eq 0) `
        'Governor counted no busy time from a sample that ended with the app in front, though it left while the rule lock was held' `
        "Governor counted busy time from a sample that ended with the app in front: restrained in poll 1 ($($backFirst.Count))"
    [void](Invoke-Undo $case $session)

    $busy.process.PriorityClass = $original
    $calmWindow = Start-RooIndustriesValidationWindowProbe $root 'RooIndustriesGovernorCalmWindowProbe.exe' -Busy
    $probes.Add($calmWindow.process) | Out-Null
    [void](Set-RooIndustriesValidationForeground $holder)
    $calmWindow.process.Refresh()
    $calmWindowOriginal = [string]$calmWindow.process.PriorityClass
    $case = Start-Case 'count' 60 -Candidates @('RooIndustriesGovernorCalmWindowProbe.exe')
    [void](Wait-Case { (Test-Priority $calmWindow.process 'BelowNormal') -and (Test-Held $case $calmWindow.process.Id) })
    $countFlag = Join-Path $case.faults "unreadable-$($calmWindow.process.Id)"
    [IO.File]::WriteAllText($countFlag, '')
    [void](Set-RooIndustriesValidationForeground $calmWindow)
    [void](Wait-Case { (Test-Path -LiteralPath "$countFlag.reads") -and (Get-Item -LiteralPath "$countFlag.reads").Length -ge 3 })
    $count = Get-RooIndustriesValidationPollCount $case.state
    [void](Wait-Case { (Get-RooIndustriesValidationPollCount $case.state) -ge $count + 1 })
    $calmSample = @(Get-ChildItem -LiteralPath $case.faults -Filter '*.sample-start' -File).Count + 1
    [void](Set-RooIndustriesValidationForeground $holder)
    [IO.File]::WriteAllText((Join-Path $root 'RooIndustriesGovernorCalmWindowProbe.exe.calm'), '')
    Remove-Item -LiteralPath $countFlag
    $beforeCalmSample = -not (Test-Path -LiteralPath (Join-Path $case.faults "$calmSample.sample-start"))
    [void](Wait-Case { Test-Priority $calmWindow.process $calmWindowOriginal })
    $session = Complete-Case $case
    $calmRestore = @($session.restoredItems | Where-Object { $_.processId -eq $calmWindow.process.Id } | Sort-Object pollIndex) | Select-Object -First 1
    Test-Case ($beforeCalmSample -and $calmRestore -and $calmRestore.pollIndex -ge $calmSample + 1) `
        "Governor waited for two calm samples after the app left the front, restoring in poll $($calmRestore.pollIndex)" `
        "Governor counted refused releases in front as calm samples: first calm sample $calmSample ($beforeCalmSample), restored in poll $($calmRestore.pollIndex)"
    [void](Invoke-Undo $case $session)
    Stop-RooIndustriesValidationProcess $calmWindow.process
    $busy.process.PriorityClass = $original
    [void](Set-RooIndustriesValidationForeground $busy)
    $case = Start-Case 'startread' 25 3 0 2000
    [void](Wait-Case { Test-Path -LiteralPath (Join-Path $case.faults '2.sample-start') })
    [void](Set-RooIndustriesValidationForeground $holder)
    [void](Wait-Case { (Get-RooIndustriesValidationPollCount $case.state) -ge 2 })
    [void](Set-RooIndustriesValidationForeground $busy)
    $startMark = Join-Path $case.faults '3.sample-start'
    $frontAtStart = -not (Test-Path -LiteralPath $startMark)
    [void](Wait-Case { Test-Path -LiteralPath $startMark })
    $leaveAt = (Get-Item -LiteralPath $startMark).LastWriteTimeUtc.AddMilliseconds(1950)
    while ([DateTime]::UtcNow -lt $leaveAt) { Start-Sleep -Milliseconds 5 }
    $startLeft = Set-RooIndustriesValidationForeground $holder
    $insideSample = -not (Test-Path -LiteralPath (Join-Path $case.faults '3.sample-end'))
    [void](Wait-Case { Test-Priority $busy.process 'BelowNormal' })
    $session = Complete-Case $case
    $startChanged = @($session.changedItems | Where-Object { $_.processId -eq $busyId } | Sort-Object pollIndex) | Select-Object -First 1
    $startClock = if ($startChanged) { (Get-At $startChanged.changedAtUtc).AddSeconds(-1 * [double]$startChanged.sustainedSeconds) } else { [DateTime]::MaxValue }
    Test-Case ($frontAtStart -and $insideSample -and $startChanged -and $startClock -ge $startLeft) `
        "Governor counted no busy time from a sample begun in front and left just before its end, restraining in poll $($startChanged.pollIndex)" `
        "Governor counted busy time from a sample begun in front: in front at its start $frontAtStart, left inside it $insideSample, left $($startLeft.ToString('o')), restrained $($startChanged.changedAtUtc) after $($startChanged.sustainedSeconds) seconds"
    [void](Invoke-Undo $case $session)
} catch {
    Add-Failure "Governor foreground validation failed: $($_.Exception.Message)"
} finally {
    Complete-GovernorValidation
}

Write-GovernorValidationSummary 'Governor foreground'
