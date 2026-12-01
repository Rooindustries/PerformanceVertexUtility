. (Join-Path $PSScriptRoot 'Validation.Common.ps1')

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

$probes = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$script:governor = $null
$emptyDesktop = $null
$gate = $null
$gateName = 'Global\RooIndustriesGovernorGate-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$faultShim = @'
function global:Invoke-RooIndustriesFaultSample {
    param([int]$SampleIntervalMilliseconds = 500, [switch]$IncludeCommandLine)
    $index = @(Get-ChildItem -LiteralPath $env:ROO_INDUSTRIES_GOVERNOR_FAULTS -Filter '*.sample-start' -File).Count + 1
    $pause = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "pause-sample-$index"
    if (Test-Path -LiteralPath $pause) {
        [IO.File]::WriteAllText("$pause.paused", '')
        while (-not (Test-Path -LiteralPath "$pause.resume")) { Start-Sleep -Milliseconds 50 }
    }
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
    $untilFlag = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "gpu-unreadable-until-$id"
    if ($state.exists -and $ReadGpu -and (Test-Path -LiteralPath $untilFlag)) {
        $seen = if (Test-Path -LiteralPath "$untilFlag.reads") { (Get-Item -LiteralPath "$untilFlag.reads").Length } else { 0 }
        if ($seen -lt [int][IO.File]::ReadAllText($untilFlag)) {
            $state.gpuPriority = $null
            $state.gpuPriorityAvailable = $false
        }
        [IO.File]::AppendAllText("$untilFlag.reads", 'x')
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
    $step = if ([string]$Change.action -like 'restore*') { 'restore' } else { 'apply' }
    if (Test-Path -LiteralPath (Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "crash-before-$step-$($Process.Id)")) { [Environment]::Exit(9) }
    $refuse = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "refuse-$step-$($Process.Id)-$($Change.control)"
    if (Test-Path -LiteralPath $refuse) {
        [IO.File]::AppendAllText("$refuse.hits", 'x')
        throw "Windows kept a different value for $($Change.control)."
    }
    $pause = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "pause-before-$step-$($Process.Id)"
    if (Test-Path -LiteralPath $pause) {
        Remove-Item -LiteralPath $pause
        [IO.File]::WriteAllText("$pause.paused", '')
        while (-not (Test-Path -LiteralPath "$pause.resume")) { Start-Sleep -Milliseconds 50 }
    }
    & (Get-Command -Name Invoke-RooIndustriesProcessControlChange -CommandType Function) @PSBoundParameters
    if (Test-Path -LiteralPath (Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "crash-after-$step-$($Process.Id)")) { [Environment]::Exit(9) }
    if (Test-Path -LiteralPath (Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "unverified-$step-$($Process.Id)")) {
        $Change.outcome = 'failed'
        throw "Windows could not read back $($Change.control)."
    }
}
function global:Invoke-RooIndustriesFaultWrite {
    param([object]$Value, [string]$Path, [IDisposable]$Lease)
    foreach ($snapshot in @($Value.snapshots)) {
        if ($null -eq $snapshot) { continue }
        $intent = @(@($snapshot.controlChanges) | Where-Object { $null -ne $_ -and $_.outcome -eq 'applyIntent' }).Count -gt 0
        if ($intent -and (Test-Path -LiteralPath (Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "crash-before-intent-$($snapshot.processId)"))) { [Environment]::Exit(9) }
    }
    & (Get-Command -Name Write-RooIndustriesProcessGovernorJsonFile -CommandType Function) @PSBoundParameters
}
function global:Invoke-RooIndustriesFaultIdentity {
    param([object]$Entry)
    $flag = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "pause-$($Entry.processId)"
    if (Test-Path -LiteralPath $flag) {
        Remove-Item -LiteralPath $flag
        [IO.File]::WriteAllText("$flag.paused", '')
        while (-not (Test-Path -LiteralPath "$flag.resume")) { Start-Sleep -Milliseconds 50 }
    }
    & (Get-Command -Name Get-RooIndustriesProcessGovernorLiveIdentity -CommandType Function) @PSBoundParameters
}
function global:Invoke-RooIndustriesFaultDecision {
    param([object]$Process, [object]$Profile, [object]$ProtectedCatalog, [Nullable[int]]$ForegroundProcessId, [object]$Config)
    $flag = Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS "pause-decision-$($Process.pid)"
    if (Test-Path -LiteralPath $flag) {
        Remove-Item -LiteralPath $flag
        [IO.File]::WriteAllText("$flag.paused", '')
        while (-not (Test-Path -LiteralPath "$flag.resume")) { Start-Sleep -Milliseconds 50 }
    }
    & (Get-Command -Name Get-RooIndustriesProcessGovernorDecision -CommandType Function) @PSBoundParameters
}
function global:Invoke-RooIndustriesFaultLock {
    param([string]$Path)
    if (Test-Path -LiteralPath (Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS 'mark-lock')) { [IO.File]::WriteAllText((Join-Path $env:ROO_INDUSTRIES_GOVERNOR_FAULTS 'lock-attempt'), '') }
    & (Get-Command -Name Lock-RooIndustriesOperation -CommandType Function) @PSBoundParameters
}
Set-Alias -Name Get-RooIndustriesProcessGovernorDecision -Value Invoke-RooIndustriesFaultDecision -Scope Global
Set-Alias -Name Lock-RooIndustriesOperation -Value Invoke-RooIndustriesFaultLock -Scope Global
Set-Alias -Name Get-RooIndustriesGovernorCpuSample -Value Invoke-RooIndustriesFaultSample -Scope Global
Set-Alias -Name Get-RooIndustriesProcessControlState -Value Invoke-RooIndustriesFaultState -Scope Global
Set-Alias -Name Get-RooIndustriesProcessControlReadback -Value Invoke-RooIndustriesFaultReadback -Scope Global
Set-Alias -Name Invoke-RooIndustriesProcessControlChange -Value Invoke-RooIndustriesFaultChange -Scope Global
Set-Alias -Name Write-RooIndustriesProcessGovernorJsonFile -Value Invoke-RooIndustriesFaultWrite -Scope Global
Set-Alias -Name Get-RooIndustriesProcessGovernorLiveIdentity -Value Invoke-RooIndustriesFaultIdentity -Scope Global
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

function Initialize-GovernorValidation {
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $root 'fault-shim.ps1'), $faultShim, [Text.UTF8Encoding]::new($false))
}

function Complete-GovernorValidation {
    if ($null -ne $gate) { try { $gate.ReleaseMutex() } catch { }; $gate.Dispose() }
    if ($emptyDesktop) { Exit-RooIndustriesValidationEmptyDesktop $emptyDesktop }
    if ($script:governor -and -not $script:governor.HasExited) { Stop-RooIndustriesValidationProcess $script:governor }
    foreach ($probe in $probes) { Stop-RooIndustriesValidationProcess $probe }
    Remove-Item Env:\ROO_INDUSTRIES_GOVERNOR_FAULTS -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}

function Write-GovernorValidationSummary {
    param([string]$Name)
    Write-Host ''
    if ($failures.Count -eq 0) {
        Write-Host "PASS $Name validation completed. $($passes.Count) checks passed."
        exit 0
    }
    Write-Host "FAIL $Name validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
    exit 1
}
