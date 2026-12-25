param(
    [string]$ProfilePath = '',
    [int]$PollIntervalSeconds = 0,
    [int]$MaxDurationSeconds = 0,
    [string]$OutputPath = '',
    [string]$StateRoot = '',
    [switch]$ConfirmApply,
    [switch]$IncludeCommandLine
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'FullLanguage.Common.ps1')

. (Join-Path $PSScriptRoot 'ProcessPolicy.Common.ps1')
. (Join-Path $PSScriptRoot 'ProcessPolicyRules.Common.ps1')

function Write-PolicySessionState {
    param(
        [object]$State,
        [string]$SessionDirectory
    )
    if ([string]::IsNullOrWhiteSpace($SessionDirectory)) { return }
    Write-RooIndustriesProcessPolicyJsonFile $State (Join-RooIndustriesSessionFile $SessionDirectory 'session.json')
}

function Get-PolicySessionStopRecord {
    param(
        [string]$SessionPath,
        [string]$SessionId
    )
    $saved = Read-RooIndustriesSessionRecord $SessionPath $SessionId
    if ([string](Get-RooIndustriesPropertyValue $saved 'sessionStatus' '') -eq 'running') { return $null }
    return $saved
}

function Write-PolicySessionStateWhileRunning {
    param(
        [object]$State,
        [string]$SessionDirectory,
        [switch]$Required
    )
    $gate = Enter-RooIndustriesGovernorGate
    if ($null -eq $gate) {
        if ($Required) { throw 'PROCESS_POLICY_GOVERNOR_BUSY: A rule change kept the governor busy, so the session record was not saved.' }
        return $null
    }
    try {
        $stopRecord = Get-PolicySessionStopRecord (Join-RooIndustriesSessionFile $SessionDirectory 'session.json') $State.sessionId
        if ($null -eq $stopRecord) { Write-PolicySessionState $State $SessionDirectory }
        return $stopRecord
    } finally {
        Exit-RooIndustriesGovernorGate $gate
    }
}

$state = $null
try {
    $defaultProfilePath = Join-Path $PSScriptRoot '..\profiles\persistent-policy.profile.json'
    $resolvedProfilePath = Resolve-RooIndustriesPath $ProfilePath $defaultProfilePath
    $profile = Read-RooIndustriesJsonFile $resolvedProfilePath
    $profileId = [string](Get-RooIndustriesPropertyValue $profile 'profileId' 'persistent-policy')
    $protectedCatalogPath = Resolve-RooIndustriesProcessPolicyProtectedCatalog $profile $resolvedProfilePath
    $protectedCatalog = Read-RooIndustriesJsonFile $protectedCatalogPath
    $config = Get-RooIndustriesProcessPolicyConfig $profile $MaxDurationSeconds $PollIntervalSeconds
    $startedAtUtc = Get-RooIndustriesUtcStamp

    if (-not $ConfirmApply) {
        $previewState = Get-RooIndustriesProcessPolicyPreview `
            -Profile $profile `
            -ProfilePath $resolvedProfilePath `
            -ProtectedCatalog $protectedCatalog `
            -IncludeCommandLine:$IncludeCommandLine
        $wouldApply = @(@(Get-RooIndustriesPropertyArray $previewState 'preview') | Where-Object { $_.requiresConfirmation -eq $true })
        $blocked = @(@(Get-RooIndustriesPropertyArray $previewState 'preview') | Where-Object { $_.blocked -eq $true })
        $poll = [pscustomobject]@{
            pollIndex = 1
            capturedAtUtc = Get-RooIndustriesUtcStamp
            previewCount = @(Get-RooIndustriesPropertyArray $previewState 'preview').Count
            wouldApplyItems = @($wouldApply)
            changedItems = @()
            skippedItems = @($blocked)
            noOpItems = @(@(Get-RooIndustriesPropertyArray $previewState 'preview') | Where-Object { $_.proposedAction -eq 'noChange' -and $_.blocked -ne $true })
            activeApplicationCount = 0
        }
        $warning = New-RooIndustriesIssue 'PROCESS_POLICY_DRY_RUN' 'Persistent policy session ran in dry-run mode. No process changes were applied.' 'info' 'performance.policy' $profileId $false 'Rerun with -ConfirmApply only after reviewing policy preview and safety gates.' $null
        $result = [pscustomobject]@{
            resultId = "process-policy-session-$(Get-RooIndustriesFileStamp)"
            status = 'preview'
            startedAtUtc = $startedAtUtc
            completedAtUtc = Get-RooIndustriesUtcStamp
            summary = "Persistent policy dry-run completed with $($wouldApply.Count) apply candidate(s)."
            changedItems = @()
            skippedItems = @()
            restoredItems = @()
            artifacts = @()
        }
        $envelope = [pscustomobject]@{
            actionId = 'performance.policy.startSession'
            schemaVersion = 1
            productName = $script:RooIndustriesProcessProductName
            correlationId = $null
            sessionId = $null
            dryRun = $true
            profileId = $profileId
            profilePath = $resolvedProfilePath
            protectedCatalogPath = $protectedCatalogPath
            status = 'completed'
            sessionStatus = 'completed'
            startedAtUtc = $startedAtUtc
            completedAtUtc = Get-RooIndustriesUtcStamp
            pollIntervalSeconds = [int]$config.pollIntervalSeconds
            maxDurationSeconds = [int]$config.maxSessionDurationSeconds
            pollCount = 1
            stateRoot = $null
            sessionPath = $null
            backupManifestPath = $null
            restorable = $false
            activeApplications = @()
            changedItems = @()
            skippedItems = @()
            restoredItems = @()
            polls = @($poll)
            backup = $null
            result = $result
            policy = $config
            warnings = @($warning)
            errors = @()
            logs = @((New-RooIndustriesLog 'Persistent policy dry-run completed without live changes.'))
        }
        Write-RooIndustriesJsonOutput $envelope $OutputPath
        exit 0
    }

    $sessionId = New-RooIndustriesProcessPolicySessionId $profileId
    $resolvedPolicyStateRoot = Resolve-RooIndustriesProcessPolicyStateRoot $StateRoot
    $sessionDirectory = Get-RooIndustriesProcessPolicySessionDirectory $resolvedPolicyStateRoot $sessionId
    $sessionFiles = Get-RooIndustriesSessionFilePaths $sessionDirectory
    Ensure-RooIndustriesDirectory $sessionDirectory
    $sessionStatePath = $sessionFiles.Session
    $backupPath = $sessionFiles.Backup

    $changed = New-Object System.Collections.Generic.List[object]
    $skipped = New-Object System.Collections.Generic.List[object]
    $restored = New-Object System.Collections.Generic.List[object]
    $warnings = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[object]
    $logs = New-Object System.Collections.Generic.List[object]
    $polls = New-Object System.Collections.Generic.List[object]
    $auditRows = New-Object System.Collections.Generic.List[object]
    $snapshots = New-Object System.Collections.Generic.List[object]
    $snapshotsByKey = @{}
    $skipKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    $exitSkipKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    $activeApplications = @{}
    $pollIndex = 0

    $backupManifest = [pscustomobject]@{
        schemaVersion = 1
        productName = $script:RooIndustriesProcessProductName
        backupId = "process-policy-$profileId-$(Get-RooIndustriesFileStamp)"
        sessionId = $sessionId
        createdAtUtc = $startedAtUtc
        actionId = 'performance.policy.startSession'
        profileId = $profileId
        profilePath = $resolvedProfilePath
        dryRun = $false
        snapshots = @()
    }

    $state = [pscustomobject]@{
        schemaVersion = 1
        productName = $script:RooIndustriesProcessProductName
        sessionId = $sessionId
        profileId = $profileId
        profilePath = $resolvedProfilePath
        protectedCatalogPath = $protectedCatalogPath
        dryRun = $false
        sessionStatus = 'running'
        status = 'running'
        startedAtUtc = $startedAtUtc
        completedAtUtc = $null
        pollIntervalSeconds = [int]$config.pollIntervalSeconds
        maxDurationSeconds = [int]$config.maxSessionDurationSeconds
        pollCount = 0
        stateRoot = $resolvedPolicyStateRoot
        sessionPath = $sessionStatePath
        backupManifestPath = $backupPath
        restorable = $false
        activeApplications = @()
        changedItems = @()
        skippedItems = @()
        restoredItems = @()
        policy = $config
        warnings = @()
        errors = @()
        logs = @()
    }
    Write-RooIndustriesProcessPolicyJsonFile $backupManifest $backupPath
    Write-PolicySessionState $state $sessionDirectory
    Add-RooIndustriesProcessPolicyLogFileEntry $sessionFiles.Events (New-RooIndustriesLog 'Confirmed persistent policy session state initialized.')
    $stopRecord = $null

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $pollIndex++
        $pollStartedAtUtc = Get-RooIndustriesUtcStamp
        $previewState = Get-RooIndustriesProcessPolicyPreview `
            -Profile $profile `
            -ProfilePath $resolvedProfilePath `
            -ProtectedCatalog $protectedCatalog `
            -IncludeCommandLine:$IncludeCommandLine
        $pollWouldApply = New-Object System.Collections.Generic.List[object]
        $pollChanged = New-Object System.Collections.Generic.List[object]
        $pollSkipped = New-Object System.Collections.Generic.List[object]
        $pollNoOp = New-Object System.Collections.Generic.List[object]
        $seenKeys = New-Object 'System.Collections.Generic.HashSet[string]'

        $gate = Enter-RooIndustriesGovernorGate
        if ($null -eq $gate) {
            $warnings.Add((New-RooIndustriesIssue 'PROCESS_POLICY_GOVERNOR_BUSY' 'A rule change kept the governor busy, so this poll changed nothing.' 'warning' 'performance.policy' $sessionId $false 'The next poll tries again.')) | Out-Null
            if ($stopwatch.Elapsed.TotalSeconds -ge [double]$config.maxSessionDurationSeconds) { break }
            Start-Sleep -Seconds ([int]$config.pollIntervalSeconds)
            continue
        }
        try {
            $stopRecord = Get-PolicySessionStopRecord $sessionStatePath $sessionId
            if ($null -ne $stopRecord) { break }
            $releasePoll = @{}
            foreach ($entry in @(Get-RooIndustriesPropertyArray $previewState 'preview')) {
                $entryKey = Get-RooIndustriesProcessPolicyEntryKey $entry
                $seenKeys.Add($entryKey) | Out-Null
                if ([bool](Get-RooIndustriesPropertyValue $entry 'blocked' $false)) {
                    $skipKey = "$entryKey|blocked"
                    if (-not $skipKeys.Contains($skipKey)) {
                        $skip = New-RooIndustriesProcessPolicySkippedItem $entry (Get-RooIndustriesPropertyValue $entry 'blockedReason' 'Process is protected from persistent policy control.') $pollIndex
                        $skipped.Add($skip) | Out-Null
                        $pollSkipped.Add($skip) | Out-Null
                        $skipKeys.Add($skipKey) | Out-Null
                        $auditRows.Add((New-RooIndustriesProcessPolicyAuditRow -Action 'sessionApply' -RuleId ([string](Get-RooIndustriesPropertyValue $entry 'ruleId' '')) -SessionId $sessionId -Target $entry -Control 'processControls' -BeforeValue $null -AfterValue $null -Reason ([string](Get-RooIndustriesPropertyValue $entry 'blockedReason' 'Process is protected from persistent policy control.')) -ProtectionCategory ([string](Get-RooIndustriesPropertyValue (Get-RooIndustriesPropertyValue $entry 'currentState' $null) 'category' 'unknown')) -Outcome 'skipped' -DryRun $false -Source 'processPolicySession')) | Out-Null
                    }
                    continue
                }

                $entryChanges = @(Get-RooIndustriesPreviewControlChanges $entry)
                if ($entryChanges.Count -eq 0) {
                    $pollNoOp.Add($entry) | Out-Null
                    continue
                }
                $pollWouldApply.Add($entry) | Out-Null

                $rule = Get-RooIndustriesProcessPolicyRuleById $profile ([string](Get-RooIndustriesPropertyValue $entry 'ruleId' ''))
                $safety = Test-RooIndustriesProcessPolicyConfirmedAllowed $entry $rule $profile
                if (-not $safety.allowed) {
                    $skipKey = "$entryKey|safety|$($safety.reason)"
                    if (-not $skipKeys.Contains($skipKey)) {
                        $skip = New-RooIndustriesProcessPolicySkippedItem $entry ([string]$safety.reason) $pollIndex
                        $skipped.Add($skip) | Out-Null
                        $pollSkipped.Add($skip) | Out-Null
                        $skipKeys.Add($skipKey) | Out-Null
                        $auditRows.Add((New-RooIndustriesProcessPolicyAuditRow -Action 'sessionApply' -RuleId ([string](Get-RooIndustriesPropertyValue $entry 'ruleId' '')) -SessionId $sessionId -Target $entry -Control 'processControls' -BeforeValue $null -AfterValue $null -Reason ([string]$safety.reason) -ProtectionCategory ([string](Get-RooIndustriesPropertyValue (Get-RooIndustriesPropertyValue $entry 'currentState' $null) 'category' 'unknown')) -Outcome 'skipped' -DryRun $false -Source 'processPolicySession')) | Out-Null
                    }
                    continue
                }

                $identity = Get-RooIndustriesProcessPolicyLiveIdentity $entry
                if (-not $identity.exists -or -not $identity.matches) {
                    $skipKey = "$entryKey|identity|$($identity.reason)"
                    if (-not $skipKeys.Contains($skipKey)) {
                        $skip = New-RooIndustriesProcessPolicySkippedItem $entry $identity.reason $pollIndex
                        $skipped.Add($skip) | Out-Null
                        $pollSkipped.Add($skip) | Out-Null
                        $skipKeys.Add($skipKey) | Out-Null
                        $auditRows.Add((New-RooIndustriesProcessPolicyAuditRow -Action 'sessionApply' -RuleId ([string](Get-RooIndustriesPropertyValue $entry 'ruleId' '')) -SessionId $sessionId -Target $entry -Control 'processControls' -BeforeValue $null -AfterValue $null -Reason ([string]$identity.reason) -ProtectionCategory ([string](Get-RooIndustriesPropertyValue (Get-RooIndustriesPropertyValue $entry 'currentState' $null) 'category' 'unknown')) -Outcome 'skipped' -DryRun $false -Source 'processPolicySession')) | Out-Null
                    }
                    continue
                }

                $plan = Get-RooIndustriesPollControlPlan $releasePoll $identity.process $entryChanges
                $entryChanges = $plan.changes
                if ($releasePoll.lookup.failure -or $entryChanges.Count -eq 0) { continue }
                $processId = [int](Get-RooIndustriesPropertyValue $entry 'processId' 0)
                $processName = [string](Get-RooIndustriesPropertyValue $entry 'processName' '')
                $originalState = $identity.currentControlState
                $snapshot = if ($snapshotsByKey.ContainsKey($entryKey)) { $snapshotsByKey[$entryKey] } else { [pscustomobject]@{
                    processId = $processId
                    processName = $processName
                    executablePath = Get-RooIndustriesPropertyValue $entry 'executablePath' $identity.currentPath
                    startTimeUtc = $identity.currentControlState.startTimeUtc
                    originalPriorityClass = $originalState.priorityClass
                    proposedPriorityClass = Get-RooIndustriesPropertyValue $entry 'proposedPriorityClass' $null
                    originalAffinityMask = $originalState.affinityMask
                    proposedAffinityMask = Get-RooIndustriesPropertyValue $entry 'proposedAffinityMask' $null
                    originalIoPriority = $originalState.ioPriority
                    proposedIoPriority = Get-RooIndustriesPropertyValue $entry 'proposedIoPriority' $null
                    originalGpuPriority = $originalState.gpuPriority
                    proposedGpuPriority = Get-RooIndustriesPropertyValue $entry 'proposedGpuPriority' $null
                    controlChanges = @()
                    appliedControls = @()
                    capturedAtUtc = Get-RooIndustriesUtcStamp
                    profileId = $profileId
                    ruleId = [string](Get-RooIndustriesPropertyValue $entry 'ruleId' '')
                    reason = [string](Get-RooIndustriesPropertyValue $entry 'reason' '')
                    sessionId = $sessionId
                } }
                Assert-RooIndustriesClaimSnapshot $snapshot 'Persistent policy' $sessionId -ProcessPolicy
                $claimedNames = @(Get-RooIndustriesPropertyArray $snapshot 'appliedControls' | ForEach-Object { [string]$_.control })
                foreach ($change in $entryChanges) {
                    $field = 'original' + ([string]$change.control).Substring(0, 1).ToUpperInvariant() + ([string]$change.control).Substring(1)
                    if ($null -ne $snapshot.PSObject.Properties[$field] -and $claimedNames -notcontains [string]$change.control) { $snapshot.$field = Get-RooIndustriesControlStateValue $originalState ([string]$change.control) }
                }
                $backupState = [pscustomobject]@{
                    priorityClass = $snapshot.originalPriorityClass
                    affinityMask = $snapshot.originalAffinityMask
                    ioPriority = $snapshot.originalIoPriority
                    gpuPriority = $snapshot.originalGpuPriority
                }
                $failedControls = New-Object System.Collections.Generic.List[string]
                foreach ($change in @($entryChanges | Where-Object { $null -eq (Get-RooIndustriesControlStateValue $backupState ([string]$_.control)) })) {
                    $failedControls.Add("$([string]$change.control): its original value could not be read, so it was not changed.") | Out-Null
                }
                $entryChanges = @($entryChanges | Where-Object { $null -ne (Get-RooIndustriesControlStateValue $backupState ([string]$_.control)) })
                if ($entryChanges.Count -eq 0) {
                    $skipKey = "$entryKey|unreadable"
                    if (-not $skipKeys.Contains($skipKey)) {
                        $skip = New-RooIndustriesProcessPolicySkippedItem $entry ($failedControls -join '; ') $pollIndex
                        $skipped.Add($skip) | Out-Null
                        $pollSkipped.Add($skip) | Out-Null
                        $skipKeys.Add($skipKey) | Out-Null
                        $auditRows.Add((New-RooIndustriesProcessPolicyAuditRow -Action 'sessionApply' -RuleId ([string](Get-RooIndustriesPropertyValue $entry 'ruleId' '')) -SessionId $sessionId -Target $entry -Control 'processControls' -BeforeValue $null -AfterValue $null -Reason ($failedControls -join '; ') -ProtectionCategory ([string](Get-RooIndustriesPropertyValue (Get-RooIndustriesPropertyValue $entry 'currentState' $null) 'category' 'unknown')) -Outcome 'skipped' -DryRun $false -Source 'processPolicySession')) | Out-Null
                    }
                    continue
                }
                if (-not $snapshotsByKey.ContainsKey($entryKey)) {
                    $snapshot.controlChanges = @($entryChanges)
                    $snapshots.Add($snapshot) | Out-Null
                    $snapshotsByKey[$entryKey] = $snapshot
                }
                $changeNames = @($entryChanges | ForEach-Object { [string]$_.control })
                $ownedBefore = @(Get-RooIndustriesPropertyArray $snapshot 'appliedControls')
                $snapshot | Add-Member -NotePropertyName appliedControls -NotePropertyValue (@($ownedBefore | Where-Object { $changeNames -notcontains [string]$_.control }) + @($entryChanges | ForEach-Object { [pscustomobject]@{ control = [string]$_.control; proposedValue = $_.proposedValue } })) -Force
                $backupManifest.snapshots = @($snapshots.ToArray())
                Write-RooIndustriesProcessPolicyJsonFile $backupManifest $backupPath
                $state.backupManifestPath = $backupPath
                $state.restorable = ($activeApplications.Count -gt 0 -or $snapshots.Count -gt 0)
                Write-PolicySessionState $state $sessionDirectory

                $appliedControls = New-Object System.Collections.Generic.List[object]
                foreach ($change in $entryChanges) {
                    try {
                        Invoke-RooIndustriesProcessControlChange $identity.process $change
                        $appliedControls.Add($change) | Out-Null
                    } catch {
                        $failedControls.Add("$([string](Get-RooIndustriesPropertyValue $change 'control' 'unknown')): $($_.Exception.Message)") | Out-Null
                    }
                }
                if ($appliedControls.Count -lt $entryChanges.Count) {
                    $appliedNames = @($appliedControls | ForEach-Object { [string]$_.control })
                    $snapshot | Add-Member -NotePropertyName appliedControls -NotePropertyValue (@($ownedBefore | Where-Object { $appliedNames -notcontains [string]$_.control }) + @($appliedControls | ForEach-Object { [pscustomobject]@{ control = [string]$_.control; proposedValue = $_.proposedValue } })) -Force
                    $backupManifest.snapshots = @($snapshots.ToArray())
                    Write-RooIndustriesProcessPolicyJsonFile $backupManifest $backupPath
                }

                if ($appliedControls.Count -gt 0) {
                    $appliedState = Get-RooIndustriesProcessControlState $processId $null $identity.process -ReadGpu:(Test-RooIndustriesEntryHasGpuControl $entry)
                    $changedItem = New-RooIndustriesProcessPolicyChangedItem $entry $originalState $appliedState @($appliedControls.ToArray()) $pollIndex
                    $changed.Add($changedItem) | Out-Null
                    $pollChanged.Add($changedItem) | Out-Null
                    foreach ($appliedControl in @($appliedControls.ToArray())) {
                        $controlName = [string](Get-RooIndustriesPropertyValue $appliedControl 'control' 'processControls')
                        $auditRows.Add((New-RooIndustriesProcessPolicyAuditRow -Action 'sessionApply' -RuleId ([string](Get-RooIndustriesPropertyValue $entry 'ruleId' '')) -SessionId $sessionId -Target $entry -Control $controlName -BeforeValue (Get-RooIndustriesPropertyValue $appliedControl 'currentValue' $null) -AfterValue (Get-RooIndustriesPropertyValue $appliedControl 'proposedValue' $null) -Reason ([string](Get-RooIndustriesPropertyValue $appliedControl 'reason' (Get-RooIndustriesPropertyValue $entry 'reason' 'Apply process controls.'))) -ProtectionCategory ([string](Get-RooIndustriesPropertyValue (Get-RooIndustriesPropertyValue $entry 'currentState' $null) 'category' 'unknown')) -RestorePath $backupPath -RestoreAvailable $true -Outcome 'applied' -DryRun $false -Source 'processPolicySession')) | Out-Null
                    }
                    $activeApplications[$entryKey] = [pscustomobject]@{
                        processId = $processId
                        processName = $processName
                        executablePath = Get-RooIndustriesPropertyValue $entry 'executablePath' $null
                        startTimeUtc = $identity.currentControlState.startTimeUtc
                        ruleId = Get-RooIndustriesPropertyValue $entry 'ruleId' ''
                        appliedAtUtc = Get-RooIndustriesUtcStamp
                        snapshot = $snapshot
                    }
                }
                if ($failedControls.Count -gt 0) {
                    $skip = New-RooIndustriesProcessPolicySkippedItem $entry ($failedControls -join '; ') $pollIndex
                    $skipped.Add($skip) | Out-Null
                    $pollSkipped.Add($skip) | Out-Null
                    $auditRows.Add((New-RooIndustriesProcessPolicyAuditRow -Action 'sessionApply' -RuleId ([string](Get-RooIndustriesPropertyValue $entry 'ruleId' '')) -SessionId $sessionId -Target $entry -Control 'processControls' -BeforeValue $null -AfterValue $null -Reason ($failedControls -join '; ') -ProtectionCategory ([string](Get-RooIndustriesPropertyValue (Get-RooIndustriesPropertyValue $entry 'currentState' $null) 'category' 'unknown')) -RestorePath $backupPath -RestoreAvailable $true -Outcome 'failed' -DryRun $false -Source 'processPolicySession')) | Out-Null
                }
            }
            if ($releasePoll.lookup.failure) {
                $warnings.Add((New-RooIndustriesIssue 'PROCESS_POLICY_RELEASE_UNREADABLE' $releasePoll.lookup.failure 'warning' 'performance.policy' $sessionId $false 'The next poll tries again.')) | Out-Null
            }
        } finally {
            Exit-RooIndustriesGovernorGate $gate
        }

        foreach ($activeKey in @($activeApplications.Keys)) {
            if (-not $seenKeys.Contains([string]$activeKey)) {
                $active = $activeApplications[$activeKey]
                if (-not $exitSkipKeys.Contains([string]$activeKey)) {
                    $skip = [pscustomobject]@{
                        processId = Get-RooIndustriesPropertyValue $active 'processId' 0
                        processName = Get-RooIndustriesPropertyValue $active 'processName' ''
                        executablePath = Get-RooIndustriesPropertyValue $active 'executablePath' $null
                        ruleId = Get-RooIndustriesPropertyValue $active 'ruleId' ''
                        reason = 'Policy-controlled process exited before restore.'
                        pollIndex = $pollIndex
                        skippedAtUtc = Get-RooIndustriesUtcStamp
                    }
                    $skipped.Add($skip) | Out-Null
                    $pollSkipped.Add($skip) | Out-Null
                    $exitSkipKeys.Add([string]$activeKey) | Out-Null
                }
                $activeApplications.Remove($activeKey)
            }
        }

        $poll = [pscustomobject]@{
            pollIndex = $pollIndex
            capturedAtUtc = $pollStartedAtUtc
            previewCount = @(Get-RooIndustriesPropertyArray $previewState 'preview').Count
            wouldApplyItems = @($pollWouldApply.ToArray())
            changedItems = @($pollChanged.ToArray())
            skippedItems = @($pollSkipped.ToArray())
            noOpItems = @($pollNoOp.ToArray())
            activeApplicationCount = $activeApplications.Count
        }
        $polls.Add($poll) | Out-Null
        $logEntry = New-RooIndustriesLog "Persistent policy poll $pollIndex completed with $($pollChanged.Count) application(s), $($pollSkipped.Count) skip(s), and $($pollNoOp.Count) no-op match(es)."
        $logs.Add($logEntry) | Out-Null
        Add-RooIndustriesProcessPolicyLogFileEntry $sessionFiles.Events $logEntry

        $state.pollCount = $pollIndex
        $state.changedItems = @($changed.ToArray())
        $state.skippedItems = @($skipped.ToArray())
        $state.restoredItems = @($restored.ToArray())
        $state.activeApplications = @($activeApplications.Values | ForEach-Object { $_ })
        $state.restorable = ($activeApplications.Count -gt 0)
        $state.warnings = @($warnings.ToArray())
        $state.errors = @($errors.ToArray())
        $state.logs = @($logs.ToArray())
        $stopRecord = Write-PolicySessionStateWhileRunning $state $sessionDirectory
        if ($null -ne $stopRecord) { break }

        if ($stopwatch.Elapsed.TotalSeconds -ge [double]$config.maxSessionDurationSeconds) { break }
        if (($stopwatch.Elapsed.TotalSeconds + [int]$config.pollIntervalSeconds) -gt [double]$config.maxSessionDurationSeconds) { break }
        Start-Sleep -Seconds ([int]$config.pollIntervalSeconds)
    }

    $completedAtUtc = Get-RooIndustriesUtcStamp
    $auditPath = Add-RooIndustriesProcessPolicyAuditRows -StateRoot $StateRoot -Rows @($auditRows.ToArray())
    $sessionStatus = if ($errors.Count -gt 0) { 'failed' } else { 'completed' }
    $resultStatus = if ($errors.Count -gt 0) { 'partial' } else { 'success' }
    $backupMetadata = if (Test-Path -LiteralPath $backupPath) { New-RooIndustriesProcessPolicyBackupMetadata $backupManifest $backupPath } else { $null }
    $artifacts = New-Object System.Collections.Generic.List[object]
    $artifacts.Add([pscustomobject]@{ type = 'processPolicySessionState'; path = $sessionStatePath }) | Out-Null
    if ($backupMetadata) { $artifacts.Add([pscustomobject]@{ type = 'processPolicySessionBackup'; path = $backupPath }) | Out-Null }
    $result = [pscustomobject]@{
        resultId = "process-policy-session-$(Get-RooIndustriesFileStamp)"
        status = $resultStatus
        startedAtUtc = $startedAtUtc
        completedAtUtc = $completedAtUtc
        summary = "Persistent policy session completed after $pollIndex poll(s) with $($changed.Count) application(s), $($skipped.Count) skip(s), and $($activeApplications.Count) active application(s)."
        changedItems = @($changed.ToArray())
        skippedItems = @($skipped.ToArray())
        restoredItems = @($restored.ToArray())
        artifacts = @($artifacts.ToArray())
    }
    $envelope = [pscustomobject]@{
        actionId = 'performance.policy.startSession'
        schemaVersion = 1
        productName = $script:RooIndustriesProcessProductName
        correlationId = $sessionId
        sessionId = $sessionId
        dryRun = $false
        profileId = $profileId
        profilePath = $resolvedProfilePath
        protectedCatalogPath = $protectedCatalogPath
        status = $sessionStatus
        sessionStatus = $sessionStatus
        startedAtUtc = $startedAtUtc
        completedAtUtc = $completedAtUtc
        pollIntervalSeconds = [int]$config.pollIntervalSeconds
        maxDurationSeconds = [int]$config.maxSessionDurationSeconds
        pollCount = $pollIndex
        stateRoot = $resolvedPolicyStateRoot
        sessionPath = $sessionStatePath
        backupManifestPath = if ($backupMetadata) { $backupPath } else { $null }
        auditPath = $auditPath
        restorable = ($activeApplications.Count -gt 0)
        activeApplications = @($activeApplications.Values | ForEach-Object { $_ })
        changedItems = @($changed.ToArray())
        skippedItems = @($skipped.ToArray())
        restoredItems = @($restored.ToArray())
        polls = @($polls.ToArray())
        backup = $backupMetadata
        result = $result
        policy = $config
        warnings = @($warnings.ToArray())
        errors = @($errors.ToArray())
        logs = @($logs.ToArray())
    }
    $state.sessionStatus = $sessionStatus
    $state.status = $sessionStatus
    $state.completedAtUtc = $completedAtUtc
    $state.pollCount = $pollIndex
    $state.changedItems = @($changed.ToArray())
    $state.skippedItems = @($skipped.ToArray())
    $state.restoredItems = @($restored.ToArray())
    $state.activeApplications = @($activeApplications.Values | ForEach-Object { $_ })
    $state.restorable = ($activeApplications.Count -gt 0)
    $state.backupManifestPath = if ($backupMetadata) { $backupPath } else { $null }
    $state.warnings = @($warnings.ToArray())
    $state.errors = @($errors.ToArray())
    $state.logs = @($logs.ToArray())
    if ($null -eq $stopRecord) { $stopRecord = Write-PolicySessionStateWhileRunning $state $sessionDirectory -Required }
    if ($null -ne $stopRecord) {
        foreach ($name in @('sessionStatus', 'status', 'completedAtUtc', 'restorable', 'activeApplications', 'restoredItems', 'skippedItems')) { $envelope.$name = Get-RooIndustriesPropertyValue $stopRecord $name $null }
    }

    Write-RooIndustriesJsonOutput $envelope $OutputPath
} catch {
    $errorEnvelope = [pscustomobject]@{
        actionId = 'performance.policy.startSession'
        schemaVersion = 1
        productName = $script:RooIndustriesProcessProductName
        correlationId = $null
        sessionId = $null
        dryRun = (-not $ConfirmApply)
        profileId = $null
        profilePath = $ProfilePath
        status = 'failed'
        sessionStatus = 'failed'
        startedAtUtc = $null
        completedAtUtc = Get-RooIndustriesUtcStamp
        pollIntervalSeconds = $PollIntervalSeconds
        maxDurationSeconds = $MaxDurationSeconds
        pollCount = 0
        stateRoot = $null
        sessionPath = $null
        backupManifestPath = $null
        restorable = $false
        activeApplications = @()
        changedItems = @()
        skippedItems = @()
        restoredItems = @()
        polls = @()
        backup = $null
        result = $null
        policy = $null
        warnings = @()
        errors = @((New-RooIndustriesIssue 'PROCESS_POLICY_SESSION_FAILED' $_.Exception.Message 'error' 'performance.policy' $ProfilePath $true 'Review policy profile path, process permissions, and safety gates.' $null))
        logs = @((New-RooIndustriesLog 'Persistent policy session failed.' 'error'))
    }
    if ($null -ne $state) {
        $state.changedItems = @($changed.ToArray())
        $state.skippedItems = @($skipped.ToArray())
        $state.activeApplications = @($activeApplications.Values)
        $errorEnvelope.correlationId = $sessionId
        $errorEnvelope.pollCount = $pollIndex
        foreach ($name in @('sessionId', 'profileId', 'startedAtUtc', 'stateRoot', 'sessionPath', 'backupManifestPath', 'restorable', 'activeApplications', 'changedItems', 'skippedItems')) { $errorEnvelope.$name = $state.$name }
    }
    Write-RooIndustriesJsonOutput $errorEnvelope $OutputPath
    exit 1
}
