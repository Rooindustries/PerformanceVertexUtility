$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
Set-RooIndustriesValidationNormalPriority

$failures = New-Object System.Collections.Generic.List[string]
$passes = New-Object System.Collections.Generic.List[string]

function Add-Pass {
    param([string]$Message)
    $passes.Add($Message) | Out-Null
    Write-Host "PASS $Message"
}

function Add-Failure {
    param([string]$Message)
    $failures.Add($Message) | Out-Null
    Write-Host "FAIL $Message"
}

function Test-Case {
    param([bool]$Condition, [string]$Pass, [string]$Fail)
    if ($Condition) { Add-Pass $Pass } else { Add-Failure $Fail }
}

$root = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-governor-foreground-$([guid]::NewGuid().ToString('N'))"
$probes = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$script:governor = $null
$emptyDesktop = $null
$gate = $null
$gateName = 'Global\RooIndustriesGovernorGate-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$faultShim = @'
function global:Invoke-RooIndustriesFaultSample {
    param([int]$SampleIntervalMilliseconds = 500, [switch]$IncludeCommandLine)
    $index = @(Get-ChildItem -LiteralPath $env:ROO_INDUSTRIES_GOVERNOR_FAULTS -Filter '*.sample-start' -File).Count + 1
    [IO.File]::WriteAllText((Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "$index.sample-start"), '')
    $sample = & (Get-Command -Name Get-RooIndustriesGovernorCpuSample -CommandType Function) @PSBoundParameters
    [IO.File]::WriteAllText((Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "$index.sample-end"), '')
    $sample
}
function global:Invoke-RooIndustriesFaultState {
    param([int]$ProcessId, [string]$FallbackPriorityClass = $null, [System.Diagnostics.Process]$Process = $null, [switch]$ReadGpu)
    $state = & (Get-Command -Name Get-RooIndustriesProcessControlState -CommandType Function) @PSBoundParameters
    $id = if ($null -ne $Process) { $Process.Id } else { $ProcessId }
    $flag = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "unreadable-$id"
    if ($state.exists -and (Test-Path -LiteralPath $flag)) {
        $state.priorityClass = $null
        [IO.File]::AppendAllText("$flag.reads", 'x')
    }
    $gpuFlag = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "gpu-unreadable-$id"
    if ($state.exists -and (Test-Path -LiteralPath $gpuFlag)) {
        $state.gpuPriority = $null
        $state.gpuPriorityAvailable = $false
        [IO.File]::AppendAllText("$gpuFlag.reads", 'x')
    }
    $state
}
function global:Invoke-RooIndustriesFaultReadback {
    param([System.Diagnostics.Process]$Process, [string]$Control)
    $late = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "late-$($Process.Id)"
    if (Test-Path -LiteralPath $late) {
        [IO.File]::AppendAllText($late, 'x')
        if ((Get-Item -LiteralPath $late).Length -ge 2) {
            Remove-Item -LiteralPath $late
            $Process.PriorityClass = 'AboveNormal'
        }
    }
    $flag = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "race-$($Process.Id)"
    if (Test-Path -LiteralPath $flag) {
        Remove-Item -LiteralPath $flag
        $Process.PriorityClass = 'AboveNormal'
    }
    & (Get-Command -Name Get-RooIndustriesProcessControlReadback -CommandType Function) @PSBoundParameters
}
function global:Invoke-RooIndustriesFaultChange {
    param([System.Diagnostics.Process]$Process, [object]$Change)
    & (Get-Command -Name Invoke-RooIndustriesProcessControlChange -CommandType Function) @PSBoundParameters
    if ([string]$Change.action -like 'restore*' -and (Test-Path -LiteralPath (Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "crash-$($Process.Id)"))) { [Environment]::Exit(9) }
}
Set-Alias -Name Get-RooIndustriesGovernorCpuSample -Value Invoke-RooIndustriesFaultSample -Scope Global
Set-Alias -Name Get-RooIndustriesProcessControlState -Value Invoke-RooIndustriesFaultState -Scope Global
Set-Alias -Name Get-RooIndustriesProcessControlReadback -Value Invoke-RooIndustriesFaultReadback -Scope Global
Set-Alias -Name Invoke-RooIndustriesProcessControlChange -Value Invoke-RooIndustriesFaultChange -Scope Global
'@

function Invoke-WithFaults {
    param([string]$Faults, [string]$Script, [string[]]$Arguments, [switch]$Wait, [string]$StandardOutput)
    $quoted = @($Arguments | ForEach-Object { if ($_ -like '-*') { $_ } else { "'" + ($_ -replace "'", "''") + "'" } }) -join ' '
    $command = "`$ErrorActionPreference='Stop'; . '$(Join-Path $root 'fault-shim.ps1')'; & '$Script' $quoted; exit `$LASTEXITCODE"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $env:ROO_INDUSTRIES_GOVERNOR_FAULTS = $Faults
    $powershell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand',$encoded)
    if ($Wait) {
        return Start-Process -FilePath $powershell -ArgumentList $arguments -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $StandardOutput
    }
    return Start-Process -FilePath $powershell -ArgumentList $arguments -WindowStyle Hidden -PassThru
}

function Start-Case {
    param([string]$Name, [int]$MaxDurationSeconds, [double]$BusySeconds = 0.3, [double]$CooldownSeconds = 0, [int]$SampleMilliseconds = 400, [string[]]$Candidates = @('RooIndustriesGovernorBusyProbe.exe'), [string]$GpuPriority = $null, [bool]$ProtectForeground = $true)
    $case = [pscustomobject]@{
        name = $Name
        profile = Join-Path $root "$Name-profile.json"
        state = Join-Path $root "$Name-state"
        output = Join-Path $root "$Name-output.json"
        faults = Join-Path $root "$Name-faults"
    }
    New-Item -ItemType Directory -Path $case.faults -Force | Out-Null
    Write-GovernorValidationProfile -Path $case.profile -CandidateNames $Candidates -ProtectedName 'RooIndustriesGovernorUnusedProbe.exe' `
        -MaxDurationSeconds $MaxDurationSeconds -TimeOverThresholdSeconds $BusySeconds -CooldownAfterRestoreSeconds $CooldownSeconds -GpuPriority $GpuPriority -ProtectForeground $ProtectForeground
    $arguments = @('-ProfilePath', $case.profile, '-SampleIntervalMilliseconds', [string]$SampleMilliseconds, '-MaxDurationSeconds', [string]$MaxDurationSeconds,
        '-StateRoot', $case.state, '-OutputPath', $case.output, '-ConfirmApply')
    $script:governor = Invoke-WithFaults $case.faults (Join-Path $PSScriptRoot 'Start-ProcessGovernorSession.ps1') $arguments
    return $case
}

function Complete-Case {
    param([object]$Case)
    if (-not $script:governor.WaitForExit(180000)) { throw "The $($Case.name) governor session did not finish." }
    if (-not (Test-Path -LiteralPath $Case.output)) { return $null }
    return Get-Content -LiteralPath $Case.output -Raw | ConvertFrom-Json
}

function Wait-Case {
    param([scriptblock]$Condition)
    while (-not (& $Condition)) {
        if ($script:governor.HasExited) { return [bool](& $Condition) }
        Start-Sleep -Milliseconds 50
    }
    return $true
}

function Test-Priority {
    param([System.Diagnostics.Process]$Process, [string]$Priority)
    $Process.Refresh()
    return [string]$Process.PriorityClass -eq $Priority
}

function Test-Held {
    param([object]$Case, [int]$ProcessId)
    $session = Get-RooIndustriesValidationSession $Case.state
    return $null -ne $session -and @(@($session.activeRestraints) | Where-Object { $null -ne $_ -and [int]$_.processId -eq $ProcessId }).Count -gt 0
}

function Test-Saved {
    param([string]$BackupPath, [int]$ProcessId)
    if (-not (Test-Path -LiteralPath $BackupPath)) { return $false }
    return @(@((Get-Content -LiteralPath $BackupPath -Raw | ConvertFrom-Json).snapshots) | Where-Object { $null -ne $_ -and [int]$_.processId -eq $ProcessId }).Count -gt 0
}

function Invoke-Undo {
    param([object]$Case, [object]$Session)
    $sessionPath = if ($null -ne $Session) { $Session.sessionPath } else { @(Get-ChildItem -LiteralPath $Case.state -Filter 'session.json' -Recurse -File)[0].FullName }
    $outputPath = Join-Path $root "$($Case.name)-undo.json"
    $standardOutput = Join-Path $root "$($Case.name)-undo.log"
    [void](Invoke-WithFaults $Case.faults (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') @('-SessionPath', $sessionPath, '-OutputPath', $outputPath, '-ConfirmApply') -Wait $standardOutput)
    if (-not (Test-Path -LiteralPath $outputPath)) { return $null }
    return Get-Content -LiteralPath $outputPath -Raw | ConvertFrom-Json
}

function Test-Kept {
    param([object]$Result, [int]$ProcessId, [string]$Value)
    if ($null -eq $Result) { return $false }
    $item = @($Result.leftAsSetItems | Where-Object { $_.processId -eq $ProcessId -and $_.control -eq 'priorityClass' -and [string]$_.currentValue -eq $Value })
    return $item.Count -eq 1 -and ([string]$Result.summary).Contains(' Left as another program set it: ')
}

function Start-BusyProbe {
    param([string]$Name, [int]$Seconds)
    $exe = Join-Path $root $Name
    Copy-Item -LiteralPath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Destination $exe -Force
    $arguments = @('-NoProfile','-WindowStyle','Hidden','-Command',"`$end=(Get-Date).AddSeconds($Seconds); while ((Get-Date) -lt `$end) { [Math]::Sqrt(144) | Out-Null }; Start-Sleep -Seconds 300")
    $process = Start-Process -FilePath $exe -ArgumentList (Join-RooIndustriesWindowsArguments $arguments) -WindowStyle Hidden -PassThru
    $probes.Add($process) | Out-Null
    return $process
}

function Get-At {
    param([string]$Stamp)
    return [DateTimeOffset]::Parse($Stamp).UtcDateTime
}

try {
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $root 'fault-shim.ps1'), $faultShim, [Text.UTF8Encoding]::new($false))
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
    foreach ($probe in @($planned, $raced, $unread, $late)) { Stop-RooIndustriesValidationProcess $probe }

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
        "Governor run whose restores kept other programs' values ended $($session.status)/$($session.result.status)"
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
    [void](Set-RooIndustriesValidationForeground $holder)
    $crashProbe = Start-BusyProbe 'RooIndustriesGovernorCrashProbe.exe' 20
    $crashOriginal = [string]$crashProbe.PriorityClass
    $case = Start-Case 'crash' 40 -Candidates @('RooIndustriesGovernorCrashProbe.exe')
    [void](Wait-Case { (Test-Priority $crashProbe 'BelowNormal') -and (Test-Held $case $crashProbe.Id) })
    [IO.File]::WriteAllText((Join-Path $case.faults "crash-$($crashProbe.Id)"), '')
    $session = Complete-Case $case
    $crashed = $script:governor.ExitCode -eq 9 -and (Test-Priority $crashProbe $crashOriginal)
    $crashProbe.PriorityClass = 'BelowNormal'
    Remove-Item -LiteralPath (Join-Path $case.faults "crash-$($crashProbe.Id)")
    [void](Invoke-Undo $case $session)
    Test-Case ($crashed -and (Test-Priority $crashProbe 'BelowNormal')) `
        'Governor undo after a crash right after a restore left the value another program set later' `
        "Governor undo after a crash right after a restore overwrote the value another program set later: crashed after the write $crashed, priority $($crashProbe.PriorityClass)"
} catch {
    Add-Failure "Governor foreground validation failed: $($_.Exception.Message)"
} finally {
    if ($null -ne $gate) { try { $gate.ReleaseMutex() } catch { }; $gate.Dispose() }
    if ($emptyDesktop) { Exit-RooIndustriesValidationEmptyDesktop $emptyDesktop }
    if ($script:governor -and -not $script:governor.HasExited) { Stop-RooIndustriesValidationProcess $script:governor }
    foreach ($probe in $probes) { Stop-RooIndustriesValidationProcess $probe }
    Remove-Item Env:\ROO_INDUSTRIES_GOVERNOR_FAULTS -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host "PASS Governor foreground validation completed. $($passes.Count) checks passed."
    exit 0
}
Write-Host "FAIL Governor foreground validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
