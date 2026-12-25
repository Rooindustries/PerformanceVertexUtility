. (Join-Path $PSScriptRoot 'GovernorOwnership.Common.ps1')
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
$script:RooIndustriesProcessProductName = 'Roo Industries Optimization Suite'
$script:RooIndustriesAllowedPriorityClasses = @('Idle', 'BelowNormal', 'Normal', 'AboveNormal', 'High')
$script:RooIndustriesAllowedMemoryPriorities = @(1, 2, 3, 4, 5)

function ConvertTo-RooIndustriesWindowsArgument {
    param([string]$Value)
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Join-RooIndustriesWindowsArguments {
    param([string[]]$Arguments)
    return (@($Arguments | ForEach-Object { ConvertTo-RooIndustriesWindowsArgument $_ }) -join ' ')
}

function Get-RooIndustriesUtcStamp {
    return (Get-Date).ToUniversalTime().ToString('o')
}

function Get-RooIndustriesFileStamp {
    return (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
}

function Resolve-RooIndustriesPath {
    param(
        [string]$Path,
        [string]$DefaultPath
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return [System.IO.Path]::GetFullPath($DefaultPath)
    }
    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location) $Path))
}

function Set-RooIndustriesFailedSessionUndo {
    param([object]$Envelope, [object]$State, [object]$Changed, [object]$Skipped, [object]$Restored, [object]$Active, [int]$PollCount, [bool]$MayHaveChanged)
    if ($null -eq $State -or $State.dryRun) { return }
    foreach ($name in @('sessionId', 'profileId', 'startedAtUtc', 'stateRoot', 'sessionPath')) { $Envelope.$name = $State.$name }
    $Envelope.restorable = $MayHaveChanged
    if ($State.backupManifestPath -and (Test-Path -LiteralPath $State.backupManifestPath)) { $Envelope.backupManifestPath = $State.backupManifestPath }
    $Envelope.correlationId = $State.sessionId
    $Envelope.pollCount = $PollCount
    $Envelope.changedItems = @($Changed.ToArray())
    $Envelope.skippedItems = @($Skipped.ToArray())
    $Envelope.restoredItems = @($Restored.ToArray())
    foreach ($name in @('activeApplications', 'activeRestraints')) {
        if ($null -ne $Envelope.PSObject.Properties[$name]) { $Envelope.$name = @($Active.Values) }
    }
}

function Get-RooIndustriesSessionStopRecord {
    param(
        [string]$SessionPath,
        [string]$SessionId
    )
    $saved = Read-RooIndustriesSessionRecord $SessionPath $SessionId
    if ([string](Get-RooIndustriesPropertyValue $saved 'sessionStatus' '') -eq 'running') { return $null }
    return $saved
}

function Copy-RooIndustriesSessionStop([object]$Envelope, [object]$StopRecord, [string]$ActiveName) {
    foreach ($name in 'sessionStatus', 'status', 'completedAtUtc', 'restorable') { $Envelope.$name = Get-RooIndustriesPropertyValue $StopRecord $name $null }
    foreach ($name in $ActiveName, 'restoredItems', 'skippedItems') { $Envelope.$name = @(Get-RooIndustriesPropertyArray $StopRecord $name) }
    foreach ($name in 'completedAtUtc', 'restoredItems', 'skippedItems') { $Envelope.result.$name = $Envelope.$name }
}

function Read-RooIndustriesSessionRecord([string]$Path,$SessionId,[switch]$Found) {
    if ($Found -and $null -eq $SessionId) { $SessionId = Split-Path (Split-Path $Path -Parent) -Leaf }
    $record = Read-RooIndustriesJsonFile $Path
    if ($null -ne $SessionId -and [string]::CompareOrdinal([string](Get-RooIndustriesPropertyValue $record 'sessionId' ''), $SessionId) -ne 0) {
        throw 'STATE_ID_MISMATCH: The session saved under that id has a different id, so it was not used.'
    }
    foreach ($key in 'activeRestraints','activeApplications') {
        if (-not $record.PSObject.Properties[$key]) { continue }
        if ($record.$key -isnot [array]) { throw [IO.InvalidDataException]::new("Invalid $key in '$Path'.") }
        foreach ($active in $record.$key) {
            $snapshot = $active
            if ($null -ne $active -and $active.PSObject.Properties['snapshot']) { $snapshot = $active.snapshot }
            Assert-RooIndustriesClaimSnapshot $snapshot "$key in '$Path'" $record.sessionId -ProcessPolicy:($key -eq 'activeApplications')
        }
    }
    return $record
}

function Test-RooIndustriesSameId([string]$Saved,[string]$Expected) {
    return $Saved -match '\S' -and [string]::CompareOrdinal($Saved,$Expected) -eq 0
}

function Read-RooIndustriesJsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "JSON file not found: $Path"
    }
    $text = Read-RooIndustriesSharedText $Path
    if ([string]::IsNullOrWhiteSpace($text)) { throw "JSON file is empty: $Path" }
    return $text | ConvertFrom-Json
}

function Ensure-RooIndustriesDirectory {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Write-RooIndustriesJsonOutput {
    param(
        [object]$Value,
        [string]$OutputPath
    )
    $json = $Value | ConvertTo-Json -Depth 24
    if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
        $resolved = Resolve-RooIndustriesPath $OutputPath (Join-Path (Get-Location) $OutputPath)
        Ensure-RooIndustriesDirectory (Split-Path $resolved -Parent)
        $json | Set-Content -LiteralPath $resolved -Encoding UTF8
    }
    return $json
}

function Get-RooIndustriesArray {
    param([object]$Value)
    if ($null -eq $Value) { return @() }
    return @($Value)
}

function Get-RooIndustriesPropertyArray {
    param(
        [object]$Object,
        [string]$Name
    )
    if ($null -eq $Object) { return @() }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return @() }
    return @(Get-RooIndustriesArray $prop.Value)
}

function Get-RooIndustriesPropertyValue {
    param(
        [object]$Object,
        [string]$Name,
        [object]$DefaultValue = $null
    )
    if ($null -eq $Object) { return $DefaultValue }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $DefaultValue }
    if ($null -eq $prop.Value) { return $DefaultValue }
    return $prop.Value
}

function Get-RooIndustriesNormalizedProcessName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    $n = $Name.Trim().ToLowerInvariant()
    if ($n.EndsWith('.exe')) {
        return $n.Substring(0, $n.Length - 4)
    }
    return $n
}

function Test-RooIndustriesProcessNameEquals {
    param(
        [string]$Left,
        [string]$Right
    )
    return (Get-RooIndustriesNormalizedProcessName $Left) -eq (Get-RooIndustriesNormalizedProcessName $Right)
}

function Test-RooIndustriesAnyNameMatch {
    param(
        [string]$ProcessName,
        [object[]]$Names
    )
    foreach ($name in @(Get-RooIndustriesArray $Names)) {
        if (Test-RooIndustriesProcessNameEquals $ProcessName ([string]$name)) { return $true }
    }
    return $false
}

function Test-RooIndustriesAnyWildcardMatch {
    param(
        [string]$Value,
        [object[]]$Patterns
    )
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    foreach ($pattern in @(Get-RooIndustriesArray $Patterns)) {
        if ($Value -like [string]$pattern) { return $true }
    }
    return $false
}

function Test-RooIndustriesProcessMatch {
    param(
        [object]$Process,
        [object]$Match
    )
    if ($null -eq $Process -or $null -eq $Match) { return $false }

    $matched = $false
    $hasPositiveSelector = $false
    $processName = [string]$Process.name
    $processPath = [string]$Process.executablePath
    $commandLine = [string]$Process.commandLine
    $category = [string]$Process.category

    $names = @()
    $names += Get-RooIndustriesPropertyArray $Match 'names'
    $names += Get-RooIndustriesPropertyArray $Match 'processNames'
    if ($names.Count -gt 0) {
        $hasPositiveSelector = $true
        if (Test-RooIndustriesAnyNameMatch $processName $names) { $matched = $true }
    }

    $namePatterns = Get-RooIndustriesPropertyArray $Match 'namePatterns'
    if ($namePatterns.Count -gt 0) {
        $hasPositiveSelector = $true
        if (Test-RooIndustriesAnyWildcardMatch $processName $namePatterns) { $matched = $true }
    }

    $pathPatterns = Get-RooIndustriesPropertyArray $Match 'pathPatterns'
    if ($pathPatterns.Count -gt 0) {
        $hasPositiveSelector = $true
        if (Test-RooIndustriesAnyWildcardMatch $processPath $pathPatterns) { $matched = $true }
    }

    $commandLinePatterns = Get-RooIndustriesPropertyArray $Match 'commandLinePatterns'
    if ($commandLinePatterns.Count -gt 0) {
        $hasPositiveSelector = $true
        if (Test-RooIndustriesAnyWildcardMatch $commandLine $commandLinePatterns) { $matched = $true }
    }

    $categories = Get-RooIndustriesPropertyArray $Match 'processCategories'
    if ($categories.Count -gt 0) {
        $hasPositiveSelector = $true
        foreach ($candidate in $categories) {
            if ($category -eq [string]$candidate) { $matched = $true }
        }
    }

    if (-not $hasPositiveSelector -or -not $matched) { return $false }

    $excludeNames = Get-RooIndustriesPropertyArray $Match 'excludeProcessNames'
    if ($excludeNames.Count -gt 0 -and (Test-RooIndustriesAnyNameMatch $processName $excludeNames)) { return $false }

    $excludeNamePatterns = Get-RooIndustriesPropertyArray $Match 'excludeNamePatterns'
    if ($excludeNamePatterns.Count -gt 0 -and (Test-RooIndustriesAnyWildcardMatch $processName $excludeNamePatterns)) { return $false }

    $excludeCategories = Get-RooIndustriesPropertyArray $Match 'excludeProcessCategories'
    foreach ($candidate in $excludeCategories) {
        if ($category -eq [string]$candidate) { return $false }
    }

    return $true
}

function Get-RooIndustriesProtectedCatalogMatch {
    param(
        [object]$Process,
        [object]$ProtectedCatalog
    )
    foreach ($item in @(Get-RooIndustriesPropertyArray $ProtectedCatalog 'protectedProcesses')) {
        $match = [pscustomobject]@{
            names = @(Get-RooIndustriesPropertyArray $item 'names')
            namePatterns = @(Get-RooIndustriesPropertyArray $item 'namePatterns')
            pathPatterns = @(Get-RooIndustriesPropertyArray $item 'pathPatterns')
            processCategories = @(Get-RooIndustriesPropertyArray $item 'processCategories')
        }
        if (Test-RooIndustriesProcessMatch $Process $match) {
            return [pscustomobject]@{ matched = $true; item = $item }
        }
    }
    return [pscustomobject]@{ matched = $false; item = $null }
}

function Get-RooIndustriesProtectedCompanionMatch {
    param(
        [object]$Process,
        [object]$Profile
    )
    foreach ($item in @(Get-RooIndustriesPropertyArray $Profile 'protectedCompanions')) {
        $match = [pscustomobject]@{
            names = @(Get-RooIndustriesPropertyArray $item 'names')
            processNames = @([string](Get-RooIndustriesPropertyValue $item 'name' ''))
            namePatterns = @(Get-RooIndustriesPropertyArray $item 'namePatterns')
            pathPatterns = @(Get-RooIndustriesPropertyArray $item 'pathPatterns')
            processCategories = @(Get-RooIndustriesPropertyArray $item 'processCategories')
        }
        if (Test-RooIndustriesProcessMatch $Process $match) {
            return [pscustomobject]@{ matched = $true; item = $item }
        }
    }
    return [pscustomobject]@{ matched = $false; item = $null }
}

function Get-RooIndustriesTargetGameMatch {
    param(
        [object]$Process,
        [object]$Profile,
        [string]$TargetGameProcessName
    )
    if (-not [string]::IsNullOrWhiteSpace($TargetGameProcessName)) {
        if (Test-RooIndustriesProcessNameEquals ([string]$Process.name) $TargetGameProcessName) {
            return [pscustomobject]@{
                matched = $true
                ruleId = (Get-RooIndustriesPropertyValue (Get-RooIndustriesPropertyValue $Profile 'foregroundGame' $null) 'ruleId' 'boost-foreground-game')
                reasonCodes = @('TARGET_GAME_PARAMETER')
            }
        }
    }

    $foregroundGame = Get-RooIndustriesPropertyValue $Profile 'foregroundGame' $null
    if ($foregroundGame) {
        $match = [pscustomobject]@{ processNames = @(Get-RooIndustriesPropertyArray $foregroundGame 'processNames') }
        if (Test-RooIndustriesProcessMatch $Process $match) {
            return [pscustomobject]@{
                matched = $true
                ruleId = (Get-RooIndustriesPropertyValue $foregroundGame 'ruleId' 'boost-foreground-game')
                reasonCodes = @(Get-RooIndustriesPropertyArray $foregroundGame 'reasonCodes')
            }
        }
    }

    foreach ($game in @(Get-RooIndustriesPropertyArray $Profile 'targetGames')) {
        $match = [pscustomobject]@{ processNames = @(Get-RooIndustriesPropertyArray $game 'processNames') }
        if (Test-RooIndustriesProcessMatch $Process $match) {
            return [pscustomobject]@{
                matched = $true
                ruleId = (Get-RooIndustriesPropertyValue (Get-RooIndustriesPropertyValue $Profile 'foregroundGame' $null) 'ruleId' 'boost-foreground-game')
                reasonCodes = @(Get-RooIndustriesPropertyArray $game 'reasonCodes')
            }
        }
    }

    return [pscustomobject]@{ matched = $false; ruleId = $null; reasonCodes = @() }
}

function Get-RooIndustriesRuleMatch {
    param(
        [object]$Process,
        [object]$Profile,
        [string[]]$ActionTypes
    )
    foreach ($rule in @(Get-RooIndustriesPropertyArray $Profile 'rules')) {
        $enabled = [bool](Get-RooIndustriesPropertyValue $rule 'enabled' $true)
        if (-not $enabled) { continue }
        $action = Get-RooIndustriesPropertyValue $rule 'action' $null
        $actionType = [string](Get-RooIndustriesPropertyValue $action 'actionType' '')
        if ($ActionTypes.Count -gt 0 -and $actionType -notin $ActionTypes) { continue }
        if (Test-RooIndustriesProcessMatch $Process (Get-RooIndustriesPropertyValue $rule 'match' $null)) {
            return [pscustomobject]@{ matched = $true; rule = $rule }
        }
    }
    return [pscustomobject]@{ matched = $false; rule = $null }
}

function Get-RooIndustriesSafeCandidateMatch {
    param(
        [object]$Process,
        [object]$Profile
    )
    foreach ($rule in @(Get-RooIndustriesPropertyArray $Profile 'safeCandidates')) {
        if (Test-RooIndustriesProcessMatch $Process (Get-RooIndustriesPropertyValue $rule 'match' $null)) {
            return [pscustomobject]@{ matched = $true; rule = $rule }
        }
    }
    return [pscustomobject]@{ matched = $false; rule = $null }
}

function Test-RooIndustriesProtectedPreviewName {
    param(
        [object]$Process,
        [object]$Profile
    )
    return Test-RooIndustriesAnyNameMatch ([string]$Process.name) @(Get-RooIndustriesPropertyArray $Profile 'protectedPreviewProcessNames')
}

function Add-RooIndustriesReasonCode {
    param(
        [System.Collections.Generic.List[string]]$ReasonCodes,
        [object]$Values
    )
    foreach ($value in @(Get-RooIndustriesArray $Values)) {
        if ($null -eq $value) { continue }
        $text = [string]$value
        if (-not [string]::IsNullOrWhiteSpace($text) -and -not $ReasonCodes.Contains($text)) {
            $ReasonCodes.Add($text) | Out-Null
        }
    }
}

function Get-RooIndustriesProcessClassificationInfo {
    param(
        [object]$Process,
        [object]$Profile,
        [object]$ProtectedCatalog,
        [string]$TargetGameProcessName
    )
    $reasonCodes = New-Object System.Collections.Generic.List[string]
    $classification = 'unknown'
    $matchedRuleId = $null
    $matchedProtectedItemId = $null
    $matchedProfileItemId = $null
    $profileMatched = $false
    $sessionProfileMatched = $false
    $blocked = $false
    $protected = $false
    $risk = [string](Get-RooIndustriesPropertyValue $Process 'risk' 'low')

    $companionMatch = Get-RooIndustriesProtectedCompanionMatch $Process $Profile
    if ($companionMatch.matched) {
        $classification = 'protectedCompanion'
        $matchedProfileItemId = [string](Get-RooIndustriesPropertyValue $companionMatch.item 'itemId' '')
        $profileMatched = $true
        $sessionProfileMatched = $true
        $blocked = $true
        $protected = $true
        $risk = 'protected'
        Add-RooIndustriesReasonCode $reasonCodes (Get-RooIndustriesPropertyArray $companionMatch.item 'reasonCodes')
    } else {
        $protectedMatch = Get-RooIndustriesProtectedCatalogMatch $Process $ProtectedCatalog
        if ($protectedMatch.matched) {
            $catalogClassification = [string](Get-RooIndustriesPropertyValue $protectedMatch.item 'classification' 'protected')
            if ($catalogClassification -eq 'protectedCompanion') {
                $classification = 'protectedCompanion'
            } else {
                $classification = 'protected'
            }
            $matchedProtectedItemId = [string](Get-RooIndustriesPropertyValue $protectedMatch.item 'itemId' '')
            $sessionProfileMatched = Test-RooIndustriesProtectedPreviewName $Process $Profile
            $blocked = $true
            $protected = $true
            $risk = 'protected'
            Add-RooIndustriesReasonCode $reasonCodes (Get-RooIndustriesPropertyArray $protectedMatch.item 'reasonCodes')
        } else {
            $targetMatch = Get-RooIndustriesTargetGameMatch $Process $Profile $TargetGameProcessName
            if ($targetMatch.matched) {
                $classification = 'gameTarget'
                $matchedRuleId = [string]$targetMatch.ruleId
                $profileMatched = $true
                $sessionProfileMatched = $true
                $risk = 'medium'
                Add-RooIndustriesReasonCode $reasonCodes $targetMatch.reasonCodes
                Add-RooIndustriesReasonCode $reasonCodes @('GAME_TARGET')
            } else {
                $demotionMatch = Get-RooIndustriesRuleMatch $Process $Profile @('setPriority')
                if ($demotionMatch.matched) {
                    $rulePriority = [string](Get-RooIndustriesPropertyValue (Get-RooIndustriesPropertyValue $demotionMatch.rule 'action' $null) 'priorityClass' '')
                    if ($rulePriority -eq 'BelowNormal' -or $rulePriority -eq 'Idle') {
                        $classification = 'demotionCandidate'
                        $matchedRuleId = [string](Get-RooIndustriesPropertyValue $demotionMatch.rule 'ruleId' '')
                        $profileMatched = $true
                        $sessionProfileMatched = $true
                        $risk = [string](Get-RooIndustriesPropertyValue $demotionMatch.rule 'risk' 'low')
                        Add-RooIndustriesReasonCode $reasonCodes @('BACKGROUND_DEMOTION_CANDIDATE')
                    }
                }

                if ($classification -eq 'unknown') {
                    $safeMatch = Get-RooIndustriesSafeCandidateMatch $Process $Profile
                    if ($safeMatch.matched) {
                        $classification = 'safeCandidate'
                        $matchedRuleId = [string](Get-RooIndustriesPropertyValue $safeMatch.rule 'ruleId' '')
                        $profileMatched = $true
                        $sessionProfileMatched = $true
                        $risk = [string](Get-RooIndustriesPropertyValue $safeMatch.rule 'risk' 'low')
                        Add-RooIndustriesReasonCode $reasonCodes (Get-RooIndustriesPropertyArray $safeMatch.rule 'reasonCodes')
                    }
                }

                if ($classification -eq 'unknown' -and [string](Get-RooIndustriesPropertyValue $Process 'protection' '') -eq 'protected') {
                    $classification = 'protected'
                    $blocked = $true
                    $protected = $true
                    $risk = 'protected'
                    Add-RooIndustriesReasonCode $reasonCodes @('INVENTORY_PROTECTED')
                }
            }
        }
    }

    if ($reasonCodes.Count -eq 0) {
        Add-RooIndustriesReasonCode $reasonCodes @('NO_PROFILE_MATCH')
    }

    $canChangePriority = [bool](Get-RooIndustriesPropertyValue $Process 'canChangePriority' $false)
    if ($protected -or $blocked) { $canChangePriority = $false }

    return [pscustomobject]@{
        classification = $classification
        reasonCodes = @($reasonCodes.ToArray())
        matchedRuleId = $matchedRuleId
        matchedProtectedItemId = $matchedProtectedItemId
        matchedProfileItemId = $matchedProfileItemId
        profileMatched = $profileMatched
        sessionProfileMatched = $sessionProfileMatched
        blocked = $blocked
        protected = $protected
        risk = $risk
        canChangePriority = $canChangePriority
    }
}

function Get-RooIndustriesRuleById {
    param(
        [object]$Profile,
        [string]$RuleId
    )
    foreach ($rule in @(Get-RooIndustriesPropertyArray $Profile 'rules')) {
        if ([string](Get-RooIndustriesPropertyValue $rule 'ruleId' '') -eq $RuleId) { return $rule }
    }
    return $null
}

function New-RooIndustriesIssue {
    param(
        [string]$Code,
        [string]$Message,
        [string]$Severity = 'warning',
        [string]$Source = 'performance.profile',
        [string]$Target = $null,
        [bool]$Blocking = $false,
        [string]$RecommendedAction = $null,
        [object]$Details = $null
    )
    return [pscustomobject]@{
        code = $Code
        message = $Message
        severity = $Severity
        source = $Source
        target = $Target
        blocking = $Blocking
        recommendedAction = $RecommendedAction
        details = $Details
    }
}

function New-RooIndustriesLog {
    param(
        [string]$Message,
        [string]$Level = 'info'
    )
    return [pscustomobject]@{
        timestampUtc = Get-RooIndustriesUtcStamp
        level = $Level
        message = $Message
    }
}

function New-RooIndustriesActionResult {
    param(
        [string]$ResultId,
        [string]$Status,
        [string]$Summary,
        [object[]]$ChangedItems = @(),
        [object[]]$SkippedItems = @(),
        [object[]]$Artifacts = @()
    )
    return [pscustomobject]@{
        resultId = $ResultId
        status = $Status
        startedAtUtc = $null
        completedAtUtc = Get-RooIndustriesUtcStamp
        summary = $Summary
        changedItems = @(Get-RooIndustriesArray $ChangedItems)
        skippedItems = @(Get-RooIndustriesArray $SkippedItems)
        metricsBefore = $null
        metricsAfter = $null
        artifacts = @(Get-RooIndustriesArray $Artifacts)
    }
}

function New-RooIndustriesActionEnvelope {
    param(
        [string]$ActionId,
        [bool]$DryRun,
        [string]$Risk = 'medium',
        [bool]$RequiresElevation = $false,
        [string]$Status = 'preview',
        [object[]]$Preview = @(),
        [object]$Backup = $null,
        [object]$Result = $null,
        [object[]]$Warnings = @(),
        [object[]]$Errors = @(),
        [object[]]$Logs = @(),
        [string]$CorrelationId = $null
    )
    return [pscustomobject]@{
        actionId = $ActionId
        schemaVersion = 1
        productName = $script:RooIndustriesProcessProductName
        correlationId = $CorrelationId
        dryRun = $DryRun
        risk = $Risk
        requiresElevation = $RequiresElevation
        status = $Status
        preview = @(Get-RooIndustriesArray $Preview)
        backup = $Backup
        result = $Result
        warnings = @(Get-RooIndustriesArray $Warnings)
        errors = @(Get-RooIndustriesArray $Errors)
        logs = @(Get-RooIndustriesArray $Logs)
    }
}

function Test-RooIndustriesPriorityAllowed {
    param([string]$PriorityClass,[switch]$Restoring)
    return $script:RooIndustriesAllowedPriorityClasses -contains $PriorityClass -or ($Restoring -and $PriorityClass -eq 'RealTime')
}

function Ensure-RooIndustriesNativeProcessControl {
    if ('RooIndustriesNativeProcessControl' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class RooIndustriesNativeProcessControl {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int processId);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint GetPriorityClass(IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetProcessTimes(IntPtr process, out long created, out long exited, out long kernel, out long user);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool QueryFullProcessImageName(IntPtr process, uint flags, System.Text.StringBuilder path, ref uint size);
    [DllImport("gdi32.dll")]
    public static extern int D3DKMTGetProcessSchedulingPriorityClass(IntPtr process, out int priorityClass);
    [DllImport("gdi32.dll")]
    public static extern int D3DKMTSetProcessSchedulingPriorityClass(IntPtr process, int priorityClass);
    [DllImport("ntdll.dll")]
    public static extern int NtQueryInformationProcess(IntPtr process, int informationClass, ref int information, int informationLength, IntPtr returnLength);
    [DllImport("ntdll.dll")]
    public static extern int NtSetInformationProcess(IntPtr process, int informationClass, ref int information, int informationLength);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetProcessInformation(IntPtr process, int informationClass, out uint information, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetProcessInformation(IntPtr process, int informationClass, ref uint information, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetProcessAffinityMask(IntPtr process, out IntPtr processMask, out IntPtr systemMask);
    [DllImport("kernel32.dll")]
    public static extern ushort GetActiveProcessorGroupCount();
    [StructLayout(LayoutKind.Sequential)]
    private struct SystemProcessIdInformation { public IntPtr ProcessId; public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [DllImport("ntdll.dll")]
    private static extern int NtQuerySystemInformation(int informationClass, ref SystemProcessIdInformation information, int length, out int returned);
    [StructLayout(LayoutKind.Sequential)]
    private struct UnicodeString { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [StructLayout(LayoutKind.Sequential)]
    private struct ObjectAttributes { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
    [DllImport("ntdll.dll")]
    private static extern int NtOpenSymbolicLinkObject(out IntPtr link, uint access, ref ObjectAttributes attributes);
    [DllImport("ntdll.dll")]
    private static extern int NtQuerySymbolicLinkObject(IntPtr link, ref UnicodeString target, out int returned);
    [DllImport("ntdll.dll")]
    private static extern int NtClose(IntPtr handle);
    private static string DriveDevice(string letter) {
        string name = "\\GLOBAL??\\" + letter;
        IntPtr text = Marshal.StringToHGlobalUni(name), objectName = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(UnicodeString))), target = Marshal.AllocHGlobal(0xFFFE);
        try {
            Marshal.StructureToPtr(new UnicodeString { Length = (ushort)(name.Length * 2), MaximumLength = (ushort)(name.Length * 2 + 2), Buffer = text }, objectName, false);
            var attributes = new ObjectAttributes { Length = Marshal.SizeOf(typeof(ObjectAttributes)), ObjectName = objectName, Attributes = 0x40 };
            IntPtr link;
            if (NtOpenSymbolicLinkObject(out link, 1, ref attributes) != 0) return null;
            try {
                var value = new UnicodeString { MaximumLength = 0xFFFE, Buffer = target };
                int returned;
                return NtQuerySymbolicLinkObject(link, ref value, out returned) == 0 ? Marshal.PtrToStringUni(target, value.Length / 2) : null;
            } finally { NtClose(link); }
        } finally { Marshal.FreeHGlobal(text); Marshal.FreeHGlobal(objectName); Marshal.FreeHGlobal(target); }
    }
    public static string ImageFilePath(int processId) {
        IntPtr buffer = Marshal.AllocHGlobal(0xFFFE);
        try {
            var information = new SystemProcessIdInformation { ProcessId = new IntPtr(processId), MaximumLength = 0xFFFE, Buffer = buffer };
            int returned;
            if (NtQuerySystemInformation(88, ref information, Marshal.SizeOf(typeof(SystemProcessIdInformation)), out returned) != 0 || information.Length == 0) return null;
            string image = Marshal.PtrToStringUni(buffer, information.Length / 2);
            for (char letter = 'A'; letter <= 'Z'; letter++) {
                string device = DriveDevice(letter + ":");
                if (device != null && image.StartsWith(device + "\\", StringComparison.OrdinalIgnoreCase)) return letter + ":" + image.Substring(device.Length);
            }
            return null;
        } finally { Marshal.FreeHGlobal(buffer); }
    }
}
public sealed class RooIndustriesIoPriorityPrivilege : IDisposable {
    private Microsoft.Win32.SafeHandles.SafeFileHandle token;
    private TokenPrivileges previous;
    public RooIndustriesIoPriorityPrivilege() {
        try {
            if (!OpenProcessToken(new IntPtr(-1), 0x28, out token)) throw new System.ComponentModel.Win32Exception();
            Luid luid;
            if (!LookupPrivilegeValue(null, "SeIncreaseBasePriorityPrivilege", out luid)) throw new System.ComponentModel.Win32Exception();
            var request = new TokenPrivileges { Count = 1, Luid = luid, Attributes = 2 };
            int needed;
            if (!AdjustTokenPrivileges(token, false, ref request, Marshal.SizeOf(typeof(TokenPrivileges)), out previous, out needed)) throw new System.ComponentModel.Win32Exception();
            int error = Marshal.GetLastWin32Error();
            if (error != 0) throw new System.ComponentModel.Win32Exception(error);
        } catch { Dispose(); throw; }
    }
    public void Dispose() {
        if (token == null || token.IsClosed) return;
        try {
            if (previous.Count != 0) {
                bool restored = RestoreTokenPrivileges(token, false, ref previous, 0, IntPtr.Zero, IntPtr.Zero);
                if ((!restored || Marshal.GetLastWin32Error() != 0) &&
                    (!RestoreTokenPrivileges(token, false, ref previous, 0, IntPtr.Zero, IntPtr.Zero) || Marshal.GetLastWin32Error() != 0))
                    Environment.FailFast("The I/O priority privilege could not be returned to its original state.");
            }
        } finally { token.Dispose(); }
    }
    [StructLayout(LayoutKind.Sequential)] private struct Luid { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] private struct TokenPrivileges { public uint Count; public Luid Luid; public uint Attributes; }
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out Microsoft.Win32.SafeHandles.SafeFileHandle token);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool LookupPrivilegeValue(string system, string name, out Luid luid);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool AdjustTokenPrivileges(Microsoft.Win32.SafeHandles.SafeFileHandle token, bool disableAll, ref TokenPrivileges request, int size, out TokenPrivileges previous, out int needed);
    [DllImport("advapi32.dll", EntryPoint = "AdjustTokenPrivileges", SetLastError = true)] private static extern bool RestoreTokenPrivileges(Microsoft.Win32.SafeHandles.SafeFileHandle token, bool disableAll, ref TokenPrivileges request, int size, IntPtr previous, IntPtr needed);
}
"@
}

function Convert-RooIndustriesIoPriorityToValue {
    param([string]$Priority,[switch]$Restoring)
    switch ($Priority) {
        'VeryLow' { return 0 }
        'Idle' { return 0 }
        'Low' { return 1 }
        'Normal' { return 2 }
        'High' { if($Restoring){return 3};return $null }
        default { return $null }
    }
}

function Convert-RooIndustriesIoPriorityFromValue {
    param([int]$Value)
    switch ($Value) {
        0 { return 'VeryLow' }
        1 { return 'Low' }
        2 { return 'Normal' }
        3 { return 'High' }
        default { return "Unknown($Value)" }
    }
}

function Convert-RooIndustriesGpuPriorityToValue {
    param([string]$Priority)
    switch ($Priority) {
        'Idle' { return 0 }
        'BelowNormal' { return 1 }
        'Normal' { return 2 }
        'AboveNormal' { return 3 }
        'High' { return 4 }
        'Realtime' { return 5 }
        'RealTime' { return 5 }
        default { return $null }
    }
}

function Convert-RooIndustriesGpuPriorityFromValue {
    param([int]$Value)
    switch ($Value) {
        0 { return 'Idle' }
        1 { return 'BelowNormal' }
        2 { return 'Normal' }
        3 { return 'AboveNormal' }
        4 { return 'High' }
        5 { return 'Realtime' }
        default { return "Unknown($Value)" }
    }
}

function Test-RooIndustriesIoPriorityAllowed {
    param([string]$Priority,[switch]$Restoring)
    return $null -ne (Convert-RooIndustriesIoPriorityToValue $Priority -Restoring:$Restoring)
}

function Test-RooIndustriesGpuPriorityAllowed {
    param([string]$Priority)
    return $null -ne (Convert-RooIndustriesGpuPriorityToValue $Priority)
}

function Test-RooIndustriesAffinityMaskAllowed {
    param([object]$AffinityMask)
    if ($null -eq $AffinityMask) { return $false }
    try {
        $mask = [int64]$AffinityMask
        return $mask -ne 0
    } catch {
        return $false
    }
}

function Convert-RooIndustriesMemoryPriorityName {
    param([int]$Priority)
    switch($Priority) {
        1 { return 'VeryLow' }
        2 { return 'Low' }
        3 { return 'Medium' }
        4 { return 'BelowNormal' }
        5 { return 'Normal' }
        default { return "Unknown($Priority)" }
    }
}

function Test-RooIndustriesMemoryPriorityAllowed {
    param([object]$Priority)
    return $null -ne $Priority -and [string]$Priority -match '^[1-5]$' -and $script:RooIndustriesAllowedMemoryPriorities -contains [int]$Priority
}

function Open-RooIndustriesProcessControlHandle {
    param([System.Diagnostics.Process]$Process,[uint32]$Access)
    Ensure-RooIndustriesNativeProcessControl
    $handle=[RooIndustriesNativeProcessControl]::OpenProcess($Access,$false,$Process.Id)
    if($handle -eq [IntPtr]::Zero){throw [ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error())}
    return $handle
}

function Get-RooIndustriesProcessMemoryPriority {
    param([System.Diagnostics.Process]$Process)
    $handle=[IntPtr]::Zero
    try {
        $handle=Open-RooIndustriesProcessControlHandle $Process 0x1000
        [uint32]$value=0
        $available=[RooIndustriesNativeProcessControl]::GetProcessInformation($handle,0,[ref]$value,4)
        $status=if($available){0}else{[Runtime.InteropServices.Marshal]::GetLastWin32Error()}
        return [pscustomobject]@{available=$available;value=if($available){[int]$value}else{$null};name=if($available){Convert-RooIndustriesMemoryPriorityName $value}else{$null};status=$status}
    } catch {
        return [pscustomobject]@{available=$false;value=$null;name=$null;status=$_.Exception.Message}
    } finally {if($handle -ne [IntPtr]::Zero){[RooIndustriesNativeProcessControl]::CloseHandle($handle)|Out-Null}}
}

function Set-RooIndustriesProcessMemoryPriority {
    param([System.Diagnostics.Process]$Process,[object]$Priority)
    if(-not(Test-RooIndustriesMemoryPriorityAllowed $Priority)){throw "Memory priority '$Priority' is outside the allow-list."}
    $handle=Open-RooIndustriesProcessControlHandle $Process 0x200
    try {
        [uint32]$value=$Priority
        if(-not[RooIndustriesNativeProcessControl]::SetProcessInformation($handle,0,[ref]$value,4)) {
            throw "Failed to set memory priority '$Priority' (Win32 $([Runtime.InteropServices.Marshal]::GetLastWin32Error()))."
        }
    } finally {[RooIndustriesNativeProcessControl]::CloseHandle($handle)|Out-Null}
}

function Get-RooIndustriesProcessIoPriority {
    param([System.Diagnostics.Process]$Process)
    $handle=Open-RooIndustriesProcessControlHandle $Process 0x1000
    try {
        $value = 0
        $status = [RooIndustriesNativeProcessControl]::NtQueryInformationProcess($handle, 33, [ref]$value, 4, [IntPtr]::Zero)
        if ($status -ne 0) {return [pscustomobject]@{ available = $false; value = $null; name = $null; status = $status }}
        return [pscustomobject]@{ available = $true; value = $value; name = Convert-RooIndustriesIoPriorityFromValue $value; status = $status }
    } finally {[RooIndustriesNativeProcessControl]::CloseHandle($handle)|Out-Null}
}

function Set-RooIndustriesProcessIoPriority {
    param([System.Diagnostics.Process]$Process,[string]$Priority,[switch]$Restoring)
    Ensure-RooIndustriesNativeProcessControl
    $value = Convert-RooIndustriesIoPriorityToValue $Priority -Restoring:$Restoring
    if ($null -eq $value) { throw "I/O priority '$Priority' is outside the allow-list." }
    $handle=Open-RooIndustriesProcessControlHandle $Process 0x200
    $privilege=$null
    try {
        if($value -eq 3){$privilege=[RooIndustriesIoPriorityPrivilege]::new()}
        $status = [RooIndustriesNativeProcessControl]::NtSetInformationProcess($handle, 33, [ref]$value, 4)
    } finally {if($privilege){$privilege.Dispose()};[RooIndustriesNativeProcessControl]::CloseHandle($handle)|Out-Null}
    if ($status -ne 0) { throw "Failed to set I/O priority '$Priority' (NTSTATUS $status)." }
}

function Get-RooIndustriesProcessGpuPriority {
    param([System.Diagnostics.Process]$Process,[switch]$ForControl)
    $handle=Open-RooIndustriesProcessControlHandle $Process $(if($ForControl){0x600}else{0x1000})
    try {
        $value = 0
        $status = [RooIndustriesNativeProcessControl]::D3DKMTGetProcessSchedulingPriorityClass($handle, [ref]$value)
        if ($status -ne 0) {return [pscustomobject]@{ available = $false; value = $null; name = $null; status = $status }}
        return [pscustomobject]@{ available = $true; value = $value; name = Convert-RooIndustriesGpuPriorityFromValue $value; status = $status }
    } finally {[RooIndustriesNativeProcessControl]::CloseHandle($handle)|Out-Null}
}

function Set-RooIndustriesProcessGpuPriority {
    param([System.Diagnostics.Process]$Process,[string]$Priority)
    Ensure-RooIndustriesNativeProcessControl
    $value = Convert-RooIndustriesGpuPriorityToValue $Priority
    if ($null -eq $value) { throw "GPU priority '$Priority' is outside the allow-list." }
    $handle=Open-RooIndustriesProcessControlHandle $Process 0x200
    try {$status = [RooIndustriesNativeProcessControl]::D3DKMTSetProcessSchedulingPriorityClass($handle, $value)}
    finally {[RooIndustriesNativeProcessControl]::CloseHandle($handle)|Out-Null}
    if ($status -ne 0) { throw "Failed to set GPU priority '$Priority' (status $status)." }
}

function Get-RooIndustriesProcessQuerySnapshot {
    param([System.Diagnostics.Process]$Process)
    $handle=Open-RooIndustriesProcessControlHandle $Process 0x1000
    try {
        $priority=[RooIndustriesNativeProcessControl]::GetPriorityClass($handle)
        [long]$created=0;[long]$exited=0;[long]$kernel=0;[long]$user=0
        $times=[RooIndustriesNativeProcessControl]::GetProcessTimes($handle,[ref]$created,[ref]$exited,[ref]$kernel,[ref]$user)
        $path=[Text.StringBuilder]::new(32768);[uint32]$size=$path.Capacity
        $hasPath=[RooIndustriesNativeProcessControl]::QueryFullProcessImageName($handle,0,$path,[ref]$size)
        return [pscustomobject]@{
            priorityClass=if($priority -ne 0){[string][Diagnostics.ProcessPriorityClass]$priority}else{$null}
            startTimeUtc=if($times){[DateTime]::FromFileTimeUtc($created).ToString('o')}else{$null}
            cpuSeconds=if($times){[double]($kernel+$user)/10000000}else{$null}
            executablePath=if($hasPath){$path.ToString()}else{$null}
        }
    } finally {[RooIndustriesNativeProcessControl]::CloseHandle($handle)|Out-Null}
}

function Get-RooIndustriesProcessStartTimeUtc {
    param([System.Diagnostics.Process]$Process)
    try {return (Get-RooIndustriesProcessQuerySnapshot $Process).startTimeUtc} catch {return $null}
}

function Get-RooIndustriesProcessControlState {
    param(
        [int]$ProcessId,
        [string]$FallbackPriorityClass = $null,
        [System.Diagnostics.Process]$Process = $null,
        [switch]$ReadGpu
    )
    $live = if ($null -ne $Process) { $Process } else { Get-Process -Id $ProcessId -ErrorAction SilentlyContinue }
    if ($null -eq $live) {
        return [pscustomobject]@{
            exists = $false
            process = $null
            priorityClass = $FallbackPriorityClass
            affinityMask = $null
            ioPriority = $null
            memoryPriority = $null
            gpuPriority = $null
            startTimeUtc = $null
        }
    }

    $live.Refresh()
    $priority = $FallbackPriorityClass
    $affinity = $null
    $systemAffinity = $null
    $queryHandle = [IntPtr]::Zero
    try {
        $queryHandle = Open-RooIndustriesProcessControlHandle $live 0x1000
        $priorityValue = [RooIndustriesNativeProcessControl]::GetPriorityClass($queryHandle)
        if($priorityValue -ne 0){$priority = [string][Diagnostics.ProcessPriorityClass]$priorityValue}
        $processMask=[IntPtr]::Zero;$systemMask=[IntPtr]::Zero
        if([RooIndustriesNativeProcessControl]::GetProcessAffinityMask($queryHandle,[ref]$processMask,[ref]$systemMask)) {
            $affinity=$processMask.ToInt64();$systemAffinity=$systemMask.ToInt64()
        }
    } catch { }
    finally {if($queryHandle -ne [IntPtr]::Zero){[RooIndustriesNativeProcessControl]::CloseHandle($queryHandle)|Out-Null}}
    $io = [pscustomobject]@{ available = $false; value = $null; name = $null; status = $null }
    try { $io = Get-RooIndustriesProcessIoPriority $live } catch { }
    $gpu = [pscustomobject]@{ available = $false; value = $null; name = $null; status = $null }
    try { $gpu = Get-RooIndustriesProcessGpuPriority $live -ForControl:$ReadGpu } catch { }
    $memory = [pscustomobject]@{ available = $false; value = $null; name = $null; status = $null }
    try { $memory = Get-RooIndustriesProcessMemoryPriority $live } catch { $memory.status = $_.Exception.Message }

    return [pscustomobject]@{
        exists = $true
        process = $live
        priorityClass = $priority
        affinityMask = $affinity
        ioPriority = if ($io.available) { $io.name } else { $null }
        memoryPriority = if ($memory.available) { $memory.value } else { $null }
        memoryPriorityName = $memory.name
        memoryPriorityAvailable = [bool]$memory.available
        memoryPriorityStatus = $memory.status
        systemAffinityMask = $systemAffinity
        gpuPriority = if ($gpu.available) { $gpu.name } else { $null }
        startTimeUtc = Get-RooIndustriesProcessStartTimeUtc $live
        ioPriorityAvailable = [bool]$io.available
        gpuPriorityAvailable = [bool]$gpu.available
        ioPriorityStatus = $io.status
        gpuPriorityStatus = $gpu.status
    }
}

function New-RooIndustriesControlChange {
    param(
        [string]$Control,
        [object]$CurrentValue,
        [object]$ProposedValue,
        [string]$Action,
        [string]$Reason,
        [bool]$Blocked = $false,
        [string]$BlockedReason = $null
    )
    return [pscustomobject]@{
        control = $Control
        currentValue = $CurrentValue
        proposedValue = $ProposedValue
        action = $Action
        reason = $Reason
        blocked = $Blocked
        blockedReason = $BlockedReason
        outcome = 'pending'
    }
}

function Get-RooIndustriesPreviewControlChanges {
    param([object]$PreviewEntry)
    $changes = @(Get-RooIndustriesPropertyArray $PreviewEntry 'controlChanges')
    if ($changes.Count -gt 0) { return $changes }
    if ([string](Get-RooIndustriesPropertyValue $PreviewEntry 'proposedAction' '') -eq 'setPriority') {
        return @((New-RooIndustriesControlChange `
            -Control 'priorityClass' `
            -CurrentValue (Get-RooIndustriesPropertyValue $PreviewEntry 'currentPriorityClass' $null) `
            -ProposedValue (Get-RooIndustriesPropertyValue $PreviewEntry 'proposedPriorityClass' $null) `
            -Action 'setPriority' `
            -Reason (Get-RooIndustriesPropertyValue $PreviewEntry 'reason' 'Set process priority.')))
    }
    return @()
}

function Test-RooIndustriesProcessStartTime {
    param([object]$SavedStartTimeUtc, [object]$CurrentStartTimeUtc)
    if ([string]::IsNullOrWhiteSpace([string]$SavedStartTimeUtc) -or [string]::IsNullOrWhiteSpace([string]$CurrentStartTimeUtc)) { return $false }
    try {
        return [datetime]::Parse([string]$SavedStartTimeUtc).ToUniversalTime().Ticks -eq [datetime]::Parse([string]$CurrentStartTimeUtc).ToUniversalTime().Ticks
    } catch { return $false }
}

function Get-RooIndustriesLiveProcessIdentity {
    param([object]$Entry, [object]$StartTimeUtc, [switch]$ReadGpu)
    $processId = [int](Get-RooIndustriesPropertyValue $Entry 'processId' 0)
    $live = Get-Process -Id $processId -ErrorAction SilentlyContinue
    if ($null -eq $live) {
        return [pscustomobject]@{ exists = $false; verified = $false; matches = $false; instanceEnded = $true; process = $null; currentControlState = $null; currentPath = $null }
    }
    $nameMatches = Test-RooIndustriesProcessNameEquals $live.ProcessName ([string](Get-RooIndustriesPropertyValue $Entry 'processName' ''))
    $currentPath = $null
    try { $null = $live.get_Handle(); $currentPath = $live.Path } catch {
        $gone = $false
        try { $gone = $live.HasExited } catch { $gone = $null -eq (Get-Process -Id $processId -ErrorAction SilentlyContinue) }
        return [pscustomobject]@{ exists = $true; verified = $false; matches = $false; instanceEnded = $gone; process = $null; currentControlState = $null; currentPath = $null }
    }
    $expectedPath = [string](Get-RooIndustriesPropertyValue $Entry 'executablePath' $null)
    $pathKnown = -not [string]::IsNullOrWhiteSpace([string]$currentPath)
    $pathMatches = [string]::IsNullOrWhiteSpace($expectedPath) -or ($pathKnown -and $expectedPath -eq [string]$currentPath)
    $controlState = Get-RooIndustriesProcessControlState $processId $null $live -ReadGpu:$ReadGpu
    $startTimeMatches = Test-RooIndustriesProcessStartTime $StartTimeUtc $controlState.startTimeUtc
    $savedTime = [datetime]::MinValue
    $currentTime = [datetime]::MinValue
    $startTimeKnown = [datetime]::TryParse([string]$StartTimeUtc, [ref]$savedTime) -and [datetime]::TryParse([string]$controlState.startTimeUtc, [ref]$currentTime)
    $exitedNow = -not $controlState.exists
    if (-not $exitedNow) { try { $exitedNow = $live.HasExited } catch { $exitedNow = $false } }
    return [pscustomobject]@{
        exists = $true
        verified = $true
        matches = ($nameMatches -and $pathMatches -and $startTimeMatches)
        nameMatches = $nameMatches
        pathMatches = $pathMatches
        pathKnown = $pathKnown
        startTimeMatches = $startTimeMatches
        startTimeKnown = $startTimeKnown
        instanceEnded = ($exitedNow -or -not $nameMatches -or (-not $pathMatches -and $pathKnown) -or (-not $startTimeMatches -and $startTimeKnown))
        process = $live
        currentControlState = $controlState
        currentPath = $currentPath
    }
}

function Test-RooIndustriesEntryHasGpuControl {
    param([object]$Entry)
    return [bool](@(Get-RooIndustriesPreviewControlChanges $Entry | Where-Object { $_.control -eq 'gpuPriority' }).Count)
}

function Get-RooIndustriesControlStateValue {
    param(
        [object]$State,
        [string]$Control
    )
    switch ($Control) {
        'priorityClass' { return Get-RooIndustriesPropertyValue $State 'priorityClass' $null }
        'affinityMask' { return Get-RooIndustriesPropertyValue $State 'affinityMask' $null }
        'ioPriority' { return Get-RooIndustriesPropertyValue $State 'ioPriority' $null }
        'memoryPriority' { return Get-RooIndustriesPropertyValue $State 'memoryPriority' $null }
        'gpuPriority' { return Get-RooIndustriesPropertyValue $State 'gpuPriority' $null }
        default { return $null }
    }
}

function Test-RooIndustriesControlValueEqual {
    param(
        [string]$Control,
        [object]$Left,
        [object]$Right
    )
    if ($Control -eq 'affinityMask') {
        if ($null -eq $Left -or $null -eq $Right) { return $false }
        try { return [int64]$Left -eq [int64]$Right } catch { return $false }
    }
    return [string]$Left -eq [string]$Right
}

function Get-RooIndustriesPriorityRank {
    param([string]$Control, [object]$Value)
    switch ($Control) {
        'priorityClass' { $order = @{ Idle = 0; BelowNormal = 1; Normal = 2; AboveNormal = 3; High = 4; RealTime = 5 }; return $order[[string]$Value] }
        'ioPriority' { return Convert-RooIndustriesIoPriorityToValue ([string]$Value) -Restoring }
        'memoryPriority' { if (Test-RooIndustriesMemoryPriorityAllowed $Value) { return [int]$Value }; return $null }
        default { return $null }
    }
}

function Get-RooIndustriesPriorityDirectionReason {
    param([object]$Change, [object]$CurrentValue)
    $direction = [string](Get-RooIndustriesPropertyValue $Change 'priorityDirection' '')
    if ($direction -notin 'lower', 'raise') { return $null }
    $control = [string](Get-RooIndustriesPropertyValue $Change 'control' '')
    $current = Get-RooIndustriesPriorityRank $control $CurrentValue
    $target = Get-RooIndustriesPriorityRank $control (Get-RooIndustriesPropertyValue $Change 'proposedValue' $null)
    $label = switch ($control) { 'priorityClass' { 'CPU priority' }; 'ioPriority' { 'I/O priority' }; 'memoryPriority' { 'Memory priority' } }
    if ($null -eq $current -or $null -eq $target) { return "$label could not be compared safely, so it was left unchanged." }
    if ($direction -eq 'lower' -and $current -le $target) { return "$label is already lower or at the requested value; it was left unchanged." }
    if ($direction -eq 'raise' -and $current -ge $target) { return "$label is already higher or at the requested value; it was left unchanged." }
    return $null
}

function Select-RooIndustriesPriorityDirection {
    param([object[]]$Changes, [ValidateSet('set','lower','raise')][string]$Direction)
    $selected = New-Object System.Collections.Generic.List[object]
    $skipped = New-Object System.Collections.Generic.List[object]
    foreach ($change in $Changes) {
        $control = [string](Get-RooIndustriesPropertyValue $change 'control' '')
        if ($Direction -ne 'set' -and $control -in 'priorityClass','ioPriority','memoryPriority' -and -not [bool](Get-RooIndustriesPropertyValue $change 'blocked' $false)) {
            $change | Add-Member -NotePropertyName priorityDirection -NotePropertyValue $Direction -Force
            $reason = Get-RooIndustriesPriorityDirectionReason $change (Get-RooIndustriesPropertyValue $change 'currentValue' $null)
            if ($reason) {
                $skipped.Add([pscustomobject]@{control=$control;currentValue=$change.currentValue;proposedValue=$change.proposedValue;reason=$reason;category='no-change'}) | Out-Null
                continue
            }
        }
        $selected.Add($change) | Out-Null
    }
    return [pscustomobject]@{changes=@($selected.ToArray());skippedControls=@($skipped.ToArray())}
}

function Get-RooIndustriesControlChangeValidationReason {
    param(
        [object]$Change,
        [object]$CurrentState
    )
    $control = [string](Get-RooIndustriesPropertyValue $Change 'control' '')
    $value = Get-RooIndustriesPropertyValue $Change 'proposedValue' $null
    $action = [string](Get-RooIndustriesPropertyValue $Change 'action' '')
    switch ($control) {
        'priorityClass' {
            if (-not (Test-RooIndustriesPriorityAllowed ([string]$value) -Restoring:($action -eq 'restorePriority'))) { return "Priority class '$value' is outside the allow-list." }
            if ([string]::IsNullOrWhiteSpace([string](Get-RooIndustriesControlStateValue $CurrentState $control))) { return 'Current priority class could not be read, so no priority change is proposed.' }
        }
        'affinityMask' {
            if (-not (Test-RooIndustriesAffinityMaskAllowed $value)) { return "Affinity mask '$value' is invalid." }
            if ($null -eq (Get-RooIndustriesControlStateValue $CurrentState $control)) { return 'Current CPU affinity could not be read, so no affinity change is proposed.' }
        }
        'ioPriority' {
            if (-not (Test-RooIndustriesIoPriorityAllowed ([string]$value) -Restoring:($action -eq 'restoreIoPriority'))) { return "I/O priority '$value' is outside the allow-list." }
            if ([string]::IsNullOrWhiteSpace([string](Get-RooIndustriesControlStateValue $CurrentState $control))) { return 'Current I/O priority could not be read, so no I/O priority change is proposed.' }
        }
        'gpuPriority' {
            if (-not (Test-RooIndustriesGpuPriorityAllowed ([string]$value))) { return "GPU priority '$value' is outside the allow-list." }
            if (-not [bool](Get-RooIndustriesPropertyValue $CurrentState 'gpuPriorityAvailable' $false)) { return 'GPU scheduling priority is unavailable for this process.' }
        }
        'memoryPriority' {
            if(-not(Test-RooIndustriesMemoryPriorityAllowed $value)){return "Memory priority '$value' is outside the allow-list."}
            if(-not[bool](Get-RooIndustriesPropertyValue $CurrentState 'memoryPriorityAvailable' $false)){return 'Current memory priority could not be read, so no memory change is proposed.'}
        }
        default {
            return "Unsupported process control '$control'."
        }
    }
    return $null
}

function Get-RooIndustriesApplicableProcessControlChanges {
    param(
        [object[]]$ControlChanges,
        [object]$CurrentState
    )
    $applicable = New-Object System.Collections.Generic.List[object]
    $skipped = New-Object System.Collections.Generic.List[object]
    $process = Get-RooIndustriesPropertyValue $CurrentState 'process' $null
    foreach ($change in @(Get-RooIndustriesArray $ControlChanges)) {
        $control = [string](Get-RooIndustriesPropertyValue $change 'control' '')
        if ([bool](Get-RooIndustriesPropertyValue $change 'blocked' $false)) {
            $reason = [string](Get-RooIndustriesPropertyValue $change 'blockedReason' (Get-RooIndustriesPropertyValue $change 'reason' 'Requested process control is blocked.'))
            $skipped.Add([pscustomobject]@{ control = $control; reason = $reason; currentValue = Get-RooIndustriesPropertyValue $change 'currentValue' $null; proposedValue = Get-RooIndustriesPropertyValue $change 'proposedValue' $null; category = 'blocked' }) | Out-Null
            continue
        }
        if ($process -is [System.Diagnostics.Process] -and (Test-RooIndustriesGovernorOwnsControl $process $control)) {
            $skipped.Add([pscustomobject]@{ control = $control; reason = $script:RooIndustriesGovernorManaged; currentValue = Get-RooIndustriesControlStateValue $CurrentState $control; proposedValue = Get-RooIndustriesPropertyValue $change 'proposedValue' $null; category = 'managed' }) | Out-Null
            continue
        }

        $validationReason = Get-RooIndustriesControlChangeValidationReason $change $CurrentState
        if (-not [string]::IsNullOrWhiteSpace($validationReason)) {
            $skipped.Add([pscustomobject]@{ control = $control; reason = $validationReason; currentValue = Get-RooIndustriesControlStateValue $CurrentState $control; proposedValue = Get-RooIndustriesPropertyValue $change 'proposedValue' $null; category = 'unavailable' }) | Out-Null
            continue
        }

        $currentValue = Get-RooIndustriesControlStateValue $CurrentState $control
        $proposedValue = Get-RooIndustriesPropertyValue $change 'proposedValue' $null
        $directionReason = Get-RooIndustriesPriorityDirectionReason $change $currentValue
        if ($directionReason) {
            $skipped.Add([pscustomobject]@{ control = $control; reason = $directionReason; currentValue = $currentValue; proposedValue = $proposedValue; category = 'no-change' }) | Out-Null
            continue
        }
        if (Test-RooIndustriesControlValueEqual $control $currentValue $proposedValue) {
            $skipped.Add([pscustomobject]@{ control = $control; reason = "Process already has requested $control value."; currentValue = $currentValue; proposedValue = $proposedValue; category = 'no-change' }) | Out-Null
            continue
        }

        $applicable.Add($change) | Out-Null
    }
    return [pscustomobject]@{
        changes = @($applicable.ToArray())
        skippedControls = @($skipped.ToArray())
    }
}

function Get-RooIndustriesProcessControlReadback {
    param([System.Diagnostics.Process]$Process, [string]$Control)
    $Process.Refresh()
    switch ($Control) {
        'priorityClass' { return [string]$Process.PriorityClass }
        'affinityMask' { return [int64]$Process.ProcessorAffinity }
        'ioPriority' { $read = Get-RooIndustriesProcessIoPriority $Process; if (-not $read.available) { throw 'Windows could not read back I/O priority.' }; return $read.name }
        'memoryPriority' { $read = Get-RooIndustriesProcessMemoryPriority $Process; if (-not $read.available) { throw 'Windows could not read back memory priority.' }; return $read.value }
        'gpuPriority' { $read = Get-RooIndustriesProcessGpuPriority $Process -ForControl; if (-not $read.available) { throw 'Windows could not read back GPU priority.' }; return $read.name }
        default { throw "Unsupported process control '$Control'." }
    }
}

function Get-RooIndustriesRestorableProcessControls {
    param($Snapshot, $CurrentState)
    Assert-RooIndustriesClaimSnapshot $Snapshot 'Process restore'
    $recorded = @(Get-RooIndustriesPropertyArray $Snapshot 'controlChanges')
    foreach ($change in $recorded) { $change }
    foreach ($control in 'priorityClass', 'affinityMask', 'ioPriority', 'memoryPriority', 'gpuPriority') {
        if (@($recorded | Where-Object { [string](Get-RooIndustriesPropertyValue $_ 'control' '') -eq $control }).Count -gt 0) { continue }
        $applied = Get-RooIndustriesAppliedControlValue $Snapshot $control
        if ($applied.known) { [pscustomobject]@{ control = $control } }
    }
}

$script:RooIndustriesLeftAsSet = 'Left as another program set it.'
$script:RooIndustriesChangedExternally = 'The control changed externally; its current value was preserved.'
$script:RooIndustriesLeftAsSetChangedBack = 'Undo couldn''t confirm another program still holds it, so it was left alone. Run Undo again.'
$script:RooIndustriesProcessOperationManaged = 'Another saved change still uses this control. Undo that change first, then try again.'
$script:RooIndustriesUnprovenWrite = 'Undo couldn''t confirm it set this value, so it was left alone. It resets when that app restarts.'
$script:RooIndustriesGovernorBusy = 'Background limits were busy, so this setting was left alone. Try again in a moment.'

function Get-RooIndustriesRestoreControlOwnershipReason {
    param([System.Diagnostics.Process]$Process, [string]$Control, [switch]$ForPreview)
    try {
        if (Test-RooIndustriesGovernorOwnsControl $Process $Control) { return $script:RooIndustriesGovernorManaged }
        $native = Get-RooIndustriesClaimField $Control
        if (@(Get-RooIndustriesProcessOperationControls $Process -ForPreview:$ForPreview) -contains $native) { return $script:RooIndustriesProcessOperationManaged }
    } catch {
        if ($_.Exception -is [IO.InvalidDataException]) { return $_.Exception.Message }
        return $script:RooIndustriesLeftAsSetChangedBack
    }
    return $null
}

function Assert-RooIndustriesClaimSnapshot {
    param($Snapshot, [string]$Feature, [string]$SessionId, [switch]$Polling, [switch]$ProcessPolicy)
    $session = $Snapshot.sessionId
    $record = "$Feature snapshot '$session|$($Snapshot.capturedAtUtc)'"
    $processId = $Snapshot.processId
    $startField = if ($ProcessPolicy) { 'startTimeUtc' } else { 'processStartTimeUtc' }
    if ($null -eq (ConvertFrom-RooIndustriesClaimTime $Snapshot.$startField)) {
        throw [IO.InvalidDataException]::new("Live process start time could not be verified. Invalid $startField in $record.")
    }
    if ($Snapshot -isnot [pscustomobject] -or -not (Test-RooIndustriesClaimNumber $processId ([int]::MaxValue)) -or $processId -eq 0 -or
        ($null -ne $Snapshot.processName -and $Snapshot.processName -isnot [string]) -or
        ($null -ne $Snapshot.executablePath -and $Snapshot.executablePath -isnot [string]) -or
        ([string]::IsNullOrWhiteSpace($Snapshot.processName) -and [string]::IsNullOrWhiteSpace($Snapshot.executablePath)) -or
        $null -eq (ConvertFrom-RooIndustriesClaimTime $Snapshot.capturedAtUtc) -or
        ($Polling -and ($null -eq $session -or $Snapshot.controlChanges -isnot [array])) -or
        ($Snapshot.PSObject.Properties['sessionId'] -and ($session -isnot [string] -or [string]::IsNullOrWhiteSpace($session) -or $session.Contains('|') -or ($SessionId -and $SessionId -cne $session)))) {
        throw [IO.InvalidDataException]::new("Invalid process identity or time in $record.")
    }
    $controls = @{priorityClass='cpuPriority';affinityMask='affinity';ioPriority='ioPriority';memoryPriority='memoryPriority';gpuPriority='gpuPriority'}
    $hasOriginal = $false
    $zeroAffinity = $false
    foreach ($control in $controls.Keys) {
        foreach ($prefix in 'original','applied','proposed') {
            $value = $Snapshot.($prefix + $control)
            if ($null -eq $value) { continue }
            if ($Snapshot.PSObject.Properties['controlChanges'] -or $Snapshot.PSObject.Properties['appliedControls']) {
                if ($control -eq 'affinityMask' -and ($value -is [int] -or $value -is [long]) -and $value -eq 0) {
                    $zeroAffinity = $true
                    continue
                }
                if ($control -in 'ioPriority','gpuPriority' -and $value -is [string] -and $value -cmatch '^Unknown\(-?[0-9]+\)$') { continue }
            }
            if (-not (Test-RooIndustriesClaimValue $controls[$control] $value)) {
                throw [IO.InvalidDataException]::new("Invalid $prefix $control in $record.")
            }
            if ($prefix -eq 'original') { $hasOriginal = $true }
        }
    }
    foreach ($key in 'controlChanges','appliedControls','releasedControls') {
        $property = $Snapshot.PSObject.Properties[$key]
        if (-not $property) { continue }
        if ($property.Value -isnot [array]) { throw [IO.InvalidDataException]::new("Invalid $key list in $record.") }
        $seen = @{}
        foreach ($item in $property.Value) {
            $control = $item
            if ($key -ne 'releasedControls') {
                if ($item -isnot [pscustomobject] -or ($item.PSObject.Properties['blocked'] -and $item.blocked -isnot [bool]) -or
                    ($item.PSObject.Properties['outcome'] -and ($item.outcome -isnot [string] -or $item.outcome -cnotin 'pending','applyIntent','applied','failed')) -or
                    ($item.PSObject.Properties['state'] -and ($item.state -isnot [string] -or $item.state -cnotin 'pending','unchanged','applyIntent','applied','restored'))) {
                    throw [IO.InvalidDataException]::new("Invalid $key entry in $record.")
                }
                $control = $item.control
            }
            if ($control -isnot [string] -or $control -cnotin $controls.Keys -or $seen.ContainsKey($control)) {
                throw [IO.InvalidDataException]::new("Invalid or repeated control in $key in $record.")
            }
            $seen[$control] = $true
            $native = $controls[$control]
            if (-not (Test-RooIndustriesClaimValue $native $Snapshot.('original' + $control))) {
                throw [IO.InvalidDataException]::new("Invalid original $control in $record.")
            }
            if ($key -eq 'releasedControls') { continue }
            if ($zeroAffinity -and $control -eq 'affinityMask') { throw [IO.InvalidDataException]::new("Invalid recorded affinity mask in $record.") }
            $proposed = $item.proposedValue
            if (-not $item.PSObject.Properties['proposedValue']) {
                $proposed = $Snapshot.('applied' + $control)
                if ($null -eq $proposed) { $proposed = $Snapshot.('proposed' + $control) }
            }
            if (-not (Test-RooIndustriesClaimValue $native $proposed) -or
                ($null -ne $item.currentValue -and -not (Test-RooIndustriesClaimValue $native $item.currentValue)) -or
                ($null -ne $item.writtenValue -and -not (Test-RooIndustriesClaimValue $native $item.writtenValue))) {
                throw [IO.InvalidDataException]::new("Invalid saved $control value in $record.")
            }
        }
    }
    if (-not $hasOriginal -and -not $Snapshot.PSObject.Properties['controlChanges'] -and -not $Snapshot.PSObject.Properties['appliedControls']) {
        throw [IO.InvalidDataException]::new("No saved settings in $record.")
    }
}

function Assert-RooIndustriesClaimBackup {
    param($Backup, [string]$Feature, [string]$Path, [switch]$ProcessPolicy)
    if ($Backup -isnot [pscustomobject] -or $Backup.snapshots -isnot [array] -or
        ($Backup.PSObject.Properties['sessionId'] -and ($Backup.sessionId -isnot [string] -or [string]::IsNullOrWhiteSpace($Backup.sessionId) -or $Backup.sessionId.Contains('|')))) {
        throw [IO.InvalidDataException]::new("Invalid $Feature backup in '$Path'.")
    }
    foreach ($snapshot in $Backup.snapshots) {
        try { Assert-RooIndustriesClaimSnapshot $snapshot $Feature $Backup.sessionId -ProcessPolicy:$ProcessPolicy }
        catch { throw [IO.InvalidDataException]::new("Could not read '$Path'. " + $_.Exception.Message, $_.Exception) }
        if ($Backup.sessionId -and -not $snapshot.PSObject.Properties['sessionId']) {
            $snapshot | Add-Member -NotePropertyName sessionId -NotePropertyValue $Backup.sessionId
        }
    }
}

function Test-RooIndustriesSnapshotReleased {
    param($Snapshot, [string]$Control, [string]$Feature, $Lookup = $null)
    $polling = $null -ne $Lookup
    Assert-RooIndustriesClaimSnapshot $Snapshot $Feature -Polling:$polling
    if (-not $Feature) { return $false }
    $native = Get-RooIndustriesClaimField $Control
    $processId = $Snapshot.processId
    $stamp = $Snapshot.capturedAtUtc
    $started = ConvertFrom-RooIndustriesClaimTime $Snapshot.processStartTimeUtc
    if ($stamp -is [DateTime]) { $stamp = $stamp.ToUniversalTime().ToString('o') }
    $record = "$($Snapshot.sessionId)|$stamp"
    if ($Snapshot.releasedControls -ccontains $Control) { return $true }
    if ($polling -and $Snapshot.controlChanges.control -cnotcontains $Control) {
        if ($Lookup.failure) { throw [IO.InvalidDataException]::new($Lookup.failure) }
        return $false
    }
    $created = $started.ToFileTimeUtc()
    $original = $Snapshot.('original' + $Control)
    if (-not $polling) { $Lookup = Read-RooIndustriesProcessOperationReleases }
    foreach ($release in $Lookup.releases) {
        if ($release.pending) { continue }
        if ($release.processId -eq $processId -and $release.creationTimeFileTimeUtc -eq $created -and $release.control -ceq $native -and $release.feature -ceq $Feature -and $release.record -ceq $record -and
            (Test-RooIndustriesControlValueEqual $Control $release.original $original)) {
            return $true
        }
    }
    if ($Lookup.failure) { throw [IO.InvalidDataException]::new($Lookup.failure) }
    return $false
}

function Get-RooIndustriesOwnedControlValues {
    param($Record)
    $outcome = [string](Get-RooIndustriesPropertyValue $Record 'outcome' '')
    $values = @()
    if ($outcome -cin 'applied', 'applyIntent' -or ($outcome -ceq 'failed' -and -not (Get-RooIndustriesPropertyValue $Record 'refused' $false))) { $values += @(Get-RooIndustriesPropertyValue $Record 'proposedValue' $null) }
    if ($outcome -cne 'applied') { $values += @(Get-RooIndustriesPropertyValue $Record 'writtenValue' $null) }
    return @($values | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
}

function Get-RooIndustriesAppliedControlValue {
    param($Snapshot, [string]$Control, $Current = $null)
    $recorded = @(Get-RooIndustriesPropertyArray $Snapshot 'controlChanges' | Where-Object { [string](Get-RooIndustriesPropertyValue $_ 'control' '') -eq $Control })
    $outcome = if ($recorded.Count -gt 0) { [string](Get-RooIndustriesPropertyValue $recorded[-1] 'outcome' '') } else { '' }
    if ($recorded.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$Current)) {
        foreach ($value in @(Get-RooIndustriesOwnedControlValues $recorded[-1])) {
            if (Test-RooIndustriesControlValueEqual $Control $Current $value) {
                return [pscustomobject]@{ known = $true; value = $value; verified = $true }
            }
        }
    }
    $verified = $outcome -cin 'applied', 'applyIntent'
    $field = switch ($Control) { 'priorityClass' { 'PriorityClass' } 'affinityMask' { 'AffinityMask' } 'ioPriority' { 'IoPriority' } 'memoryPriority' { 'MemoryPriority' } 'gpuPriority' { 'GpuPriority' } default { $null } }
    if ($outcome -cin 'pending', 'failed') {
        $original = Get-RooIndustriesPropertyValue $Snapshot ('original' + $field) $null
        $known = -not [string]::IsNullOrWhiteSpace([string]$original)
        return [pscustomobject]@{ known = $known; value = $original; verified = $known }
    }
    if ($recorded.Count -gt 0) {
        $value = Get-RooIndustriesPropertyValue $recorded[-1] 'proposedValue' $null
        if (-not [string]::IsNullOrWhiteSpace([string]$value)) { return [pscustomobject]@{ known = $true; value = $value; verified = $verified } }
    }
    foreach ($prefix in 'applied', 'proposed') {
        if ($null -eq $field) { break }
        $value = Get-RooIndustriesPropertyValue $Snapshot ($prefix + $field) $null
        if ($null -ne $value -and -not [string]::IsNullOrWhiteSpace([string]$value)) { return [pscustomobject]@{ known = $true; value = $value; verified = $verified } }
    }
    return [pscustomobject]@{ known = $false; value = $null; verified = $false }
}

function Split-RooIndustriesLeftAsSetRestoreChanges {
    param($Snapshot, [object[]]$Changes, $CurrentState, [string]$Feature = '')
    $restore = New-Object System.Collections.Generic.List[object]
    $left = New-Object System.Collections.Generic.List[object]
    $original = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    Assert-RooIndustriesClaimSnapshot $Snapshot $Feature
    $savedChanges = @(Get-RooIndustriesPropertyArray $Snapshot 'controlChanges')
    foreach ($change in @(Get-RooIndustriesArray $Changes)) {
        $control = [string](Get-RooIndustriesPropertyValue $change 'control' '')
        if ($seen.ContainsKey($control)) { continue }
        $seen[$control] = $true
        $suffix = switch ($control) {
            'priorityClass' { 'PriorityClass' }
            'affinityMask' { 'AffinityMask' }
            'ioPriority' { 'IoPriority' }
            'memoryPriority' { 'MemoryPriority' }
            'gpuPriority' { 'GpuPriority' }
            default { $null }
        }
        $matchingSaved = @($savedChanges | Where-Object { [string](Get-RooIndustriesPropertyValue $_ 'control' '') -eq $control })
        if ($null -ne $suffix -and $matchingSaved.Count -eq 0) {
            $originalProperty = $Snapshot.PSObject.Properties['original' + $suffix]
            $proposedProperty = $Snapshot.PSObject.Properties['proposed' + $suffix]
            $legacyAppliedProperty = $Snapshot.PSObject.Properties['applied' + $suffix]
            if ($null -ne $originalProperty -and $null -ne $proposedProperty) {
                $properties = @($originalProperty, $proposedProperty)
                if ($null -ne $legacyAppliedProperty) { $properties += $legacyAppliedProperty }
                $validNoEffect = $true
                foreach ($property in $properties) {
                    $value = $property.Value
                    $validValue = switch ($control) {
                        'priorityClass' {
                            $value -is [string] -and (Test-RooIndustriesPriorityAllowed $value -Restoring)
                        }
                        'affinityMask' {
                            ($value -is [int] -or $value -is [long] -or
                                ($value -is [string] -and $value -match '^(?:[+-]?[0-9]+|0[xX][0-9a-fA-F]{1,16})$')) -and
                                (Test-RooIndustriesAffinityMaskAllowed $value)
                        }
                        'ioPriority' {
                            $value -is [string] -and (Test-RooIndustriesIoPriorityAllowed $value -Restoring)
                        }
                        'memoryPriority' {
                            ($value -is [int] -or $value -is [long] -or $value -is [string]) -and
                                (Test-RooIndustriesMemoryPriorityAllowed $value)
                        }
                        'gpuPriority' {
                            $value -is [string] -and (Test-RooIndustriesGpuPriorityAllowed $value)
                        }
                        default { $false }
                    }
                    if (-not $validValue) {
                        $validNoEffect = $false
                        break
                    }
                }
                if ($validNoEffect -and
                    (Test-RooIndustriesControlValueEqual $control $originalProperty.Value $proposedProperty.Value) -and
                    ($null -eq $legacyAppliedProperty -or
                        (Test-RooIndustriesControlValueEqual $control $originalProperty.Value $legacyAppliedProperty.Value))) {
                    continue
                }
            }
        }
        $process = Get-RooIndustriesPropertyValue $CurrentState 'process' $null
        $ownershipReason = if ($process -is [System.Diagnostics.Process]) { Get-RooIndustriesRestoreControlOwnershipReason $process $control -ForPreview } else { $null }
        if (-not [string]::IsNullOrWhiteSpace($ownershipReason)) {
            $change.blocked = $true
            $change.blockedReason = $ownershipReason
            $restore.Add($change) | Out-Null
            continue
        }
        $current = Get-RooIndustriesPropertyValue $change 'currentValue' $null
        $applied = Get-RooIndustriesAppliedControlValue $Snapshot $control $current
        $savedOriginal = Get-RooIndustriesPropertyValue $change 'proposedValue' $null
        $validationReason = Get-RooIndustriesControlChangeValidationReason $change $CurrentState
        $readable = -not [string]::IsNullOrWhiteSpace([string]$current) -and [string]::IsNullOrWhiteSpace($validationReason)
        if ($readable -and (Test-RooIndustriesControlValueEqual $control $current $savedOriginal)) {
            $original.Add([pscustomobject]@{ control = $control; originalValue = $savedOriginal; appliedValue = $applied.value; appliedKnown = $applied.known }) | Out-Null
            continue
        }
        if ($readable -and $applied.known -and $applied.verified -and (Test-RooIndustriesControlValueEqual $control $current $applied.value)) {
            try {
                if (Test-RooIndustriesSnapshotReleased $Snapshot $control $Feature) {
                    $original.Add([pscustomobject]@{ control = $control; originalValue = $current; appliedValue = $applied.value; appliedKnown = $applied.known }) | Out-Null
                    continue
                }
            } catch {
                $change.blocked = $true
                $change.blockedReason = $_.Exception.Message
            }
        }
        if ($readable -and $applied.known -and $applied.verified -and -not (Test-RooIndustriesControlValueEqual $control $current $applied.value)) {
            $left.Add([pscustomobject]@{ control = $control; currentValue = $current; appliedValue = $applied.value; originalValue = $savedOriginal; outcome = 'leftAsSet'; reason = $script:RooIndustriesLeftAsSet }) | Out-Null
            continue
        }
        if (-not $readable -or -not $applied.known -or -not $applied.verified) {
            $change.blocked = $true
            $change.blockedReason = if (-not [string]::IsNullOrWhiteSpace($validationReason)) { $validationReason } elseif ($readable) { $script:RooIndustriesUnprovenWrite } else { $script:RooIndustriesLeftAsSetChangedBack }
        }
        $restore.Add($change) | Out-Null
    }
    return [pscustomobject]@{ changes = @($restore.ToArray()); leftAsSet = @($left.ToArray()); alreadyOriginal = @($original.ToArray()) }
}

function Test-RooIndustriesRestoreInstanceEnded {
    param($Snapshot, $Entry)
    $errors = New-Object System.Collections.Generic.List[string]
    $ended = $false
    $observed = $null
    $handle = [IntPtr]::Zero
    try {
        $savedId = Get-RooIndustriesPropertyValue $Snapshot 'processId' 0
        $entryId = Get-RooIndustriesPropertyValue $Entry 'processId' 0
        $savedStart = [string](Get-RooIndustriesPropertyValue $Snapshot 'processStartTimeUtc' '')
        $savedTime = [DateTime]::MinValue
        $savedName = [string](Get-RooIndustriesPropertyValue $Snapshot 'processName' '')
        $savedPath = [string](Get-RooIndustriesPropertyValue $Snapshot 'executablePath' '')
        if (($savedId -isnot [int] -and $savedId -isnot [long]) -or $savedId -le 0 -or $savedId -gt [int]::MaxValue -or
            ($entryId -isnot [int] -and $entryId -isnot [long]) -or $entryId -ne $savedId -or
            -not [DateTime]::TryParse($savedStart, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$savedTime) -or
            [string](Get-RooIndustriesPropertyValue $Entry 'processStartTimeUtc' '') -cne $savedStart -or
            [string]::IsNullOrWhiteSpace($savedName) -or
            -not (Test-RooIndustriesProcessNameEquals $savedName ([string](Get-RooIndustriesPropertyValue $Entry 'processName' ''))) -or
            -not [string]::Equals($savedPath, [string](Get-RooIndustriesPropertyValue $Entry 'executablePath' ''), [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The saved process instance could not be verified for restore completion.'
        }
        $savedBirth = $savedTime.ToUniversalTime().ToFileTimeUtc()
        if ($savedBirth -le 0) { throw 'The saved process instance has no verified creation time.' }
        try { $observed = [Diagnostics.Process]::GetProcessById([int]$savedId) }
        catch {
            $failure = $_.Exception
            while ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
            if ($failure.GetType() -ne [ArgumentException]) { throw }
            $ended = $true
        }
        if (-not $ended) {
            if ($null -eq $observed -or $observed.Id -ne $savedId) { throw 'The original process lookup returned an unknown instance.' }
            $handle = Open-RooIndustriesProcessControlHandle $observed 0x1000
            [long]$created = 0; [long]$exited = 0; [long]$kernel = 0; [long]$user = 0
            if (-not [RooIndustriesNativeProcessControl]::GetProcessTimes($handle, [ref]$created, [ref]$exited, [ref]$kernel, [ref]$user) -or $created -le 0) {
                throw 'Windows could not verify the current process creation time.'
            }
            if ($created -ne $savedBirth) { $ended = $true }
            else { $ended = $observed.HasExited }
        }
    } catch { $errors.Add($_.Exception.Message) | Out-Null }
    finally {
        if ($handle -ne [IntPtr]::Zero) {
            try { if (-not [RooIndustriesNativeProcessControl]::CloseHandle($handle)) { throw 'Windows could not close the completion query handle.' } }
            catch { $errors.Add('Completion query handle close: ' + $_.Exception.Message) | Out-Null }
        }
        if ($null -ne $observed) {
            try { $observed.Dispose() } catch { $errors.Add('Completion process dispose: ' + $_.Exception.Message) | Out-Null }
        }
    }
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    return $ended
}

function Confirm-RooIndustriesRestoreControl {
    param(
        [System.Diagnostics.Process]$Process, $Check, $Snapshot, $Entry, $Change = $null, [string]$Feature = '',
        [System.Diagnostics.Stopwatch]$LockWait = [System.Diagnostics.Stopwatch]::new()
    )
    $control = [string](Get-RooIndustriesPropertyValue $Check 'control' '')
    $candidateConfirmed = $false
    $candidateRestored = $false
    $candidateLeft = $null
    $candidateEnded = $false
    $cleanupFailed = $false
    $errors = New-Object System.Collections.Generic.List[string]
    $gate = $null
    $instanceMutex = $null
    $instanceHeld = $false
    $queryHandle = [IntPtr]::Zero
    try {
        Assert-RooIndustriesClaimSnapshot $Snapshot $Feature
        $gate = Enter-RooIndustriesGovernorGate -Seconds 2
        if ($null -eq $gate) { throw $script:RooIndustriesGovernorBusy }
        $originalField = switch ($control) {
            'priorityClass' { 'originalPriorityClass' }
            'affinityMask' { 'originalAffinityMask' }
            'ioPriority' { 'originalIoPriority' }
            'memoryPriority' { 'originalMemoryPriority' }
            'gpuPriority' { 'originalGpuPriority' }
            default { throw $script:RooIndustriesLeftAsSetChangedBack }
        }
        $original = Get-RooIndustriesPropertyValue $Snapshot $originalField $null
        $savedId = Get-RooIndustriesPropertyValue $Snapshot 'processId' 0
        $savedStart = [string](Get-RooIndustriesPropertyValue $Snapshot 'processStartTimeUtc' '')
        $savedTime = [DateTime]::MinValue
        $savedPath = [string](Get-RooIndustriesPropertyValue $Snapshot 'executablePath' '')
        $savedName = [string](Get-RooIndustriesPropertyValue $Snapshot 'processName' '')
        if (($savedId -isnot [int] -and $savedId -isnot [long]) -or $savedId -le 0 -or $savedId -ne $Process.Id -or
            (Get-RooIndustriesPropertyValue $Entry 'processId' 0) -ne $savedId -or
            -not [DateTime]::TryParse($savedStart, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$savedTime) -or
            [string](Get-RooIndustriesPropertyValue $Entry 'processStartTimeUtc' '') -cne $savedStart -or
            -not [string]::Equals([string](Get-RooIndustriesPropertyValue $Entry 'executablePath' ''), $savedPath, [StringComparison]::OrdinalIgnoreCase) -or
            [string]::IsNullOrWhiteSpace($savedName) -or
            -not (Test-RooIndustriesProcessNameEquals $savedName ([string](Get-RooIndustriesPropertyValue $Entry 'processName' ''))) -or
            [string]::IsNullOrWhiteSpace([string]$original)) { throw $script:RooIndustriesLeftAsSetChangedBack }
        $savedBirth = $savedTime.ToUniversalTime().ToFileTimeUtc()
        if ($savedBirth -le 0) { throw $script:RooIndustriesLeftAsSetChangedBack }
        $candidateEnded = Test-RooIndustriesRestoreInstanceEnded $Snapshot $Entry
        if (-not $candidateEnded) {
            $queryHandle = Open-RooIndustriesProcessControlHandle $Process 0x1000
            foreach ($pass in 1, 2) {
                [long]$created = 0; [long]$exited = 0; [long]$kernel = 0; [long]$user = 0
                if (-not [RooIndustriesNativeProcessControl]::GetProcessTimes($queryHandle, [ref]$created, [ref]$exited, [ref]$kernel, [ref]$user) -or $created -le 0) {
                    throw $script:RooIndustriesLeftAsSetChangedBack
                }
                if ($created -ne $savedBirth) {
                    $candidateEnded = $true
                    break
                }
                if ($Process.HasExited) {
                    $candidateEnded = $true
                    break
                }
                if (-not (Test-RooIndustriesProcessNameEquals $Process.ProcessName $savedName)) {
                    throw $script:RooIndustriesLeftAsSetChangedBack
                }
                if ($pass -eq 1) {
                    $name = 'Local\RooProcessControls-' + $Process.Id.ToString([Globalization.CultureInfo]::InvariantCulture) + '-' + $created.ToString([Globalization.CultureInfo]::InvariantCulture)
                    $instanceMutex = [Threading.Mutex]::new($false, $name)
                    $left = [Math]::Max(0, 3000 - [int]$LockWait.ElapsedMilliseconds)
                    $LockWait.Start()
                    try { $instanceHeld = $instanceMutex.WaitOne($left) }
                    catch {
                        $failure = $_.Exception
                        while ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
                        if ($failure -isnot [Threading.AbandonedMutexException]) { throw }
                        $instanceHeld = $true
                    }
                    finally { $LockWait.Stop() }
                    if (-not $instanceHeld) { throw 'Another operation controls this process instance.' }
                }
            }
            if (-not $candidateEnded) {
                $ownershipReason = Get-RooIndustriesRestoreControlOwnershipReason $Process $control
                if (-not [string]::IsNullOrWhiteSpace($ownershipReason)) { throw $ownershipReason }
                $now = Get-RooIndustriesProcessControlReadback $Process $control
                $applied = Get-RooIndustriesAppliedControlValue $Snapshot $control $now
                if ([string]::IsNullOrWhiteSpace([string]$now)) { throw $script:RooIndustriesLeftAsSetChangedBack }
                if (Test-RooIndustriesControlValueEqual $control $now $original) {
                    $candidateConfirmed = $true
                } elseif ($Feature -and $applied.known -and $applied.verified -and (Test-RooIndustriesControlValueEqual $control $now $applied.value) -and
                    (Test-RooIndustriesSnapshotReleased $Snapshot $control $Feature)) {
                    $candidateConfirmed = $true
                } elseif (-not $applied.known -or -not $applied.verified) {
                    throw $script:RooIndustriesUnprovenWrite
                } elseif (-not (Test-RooIndustriesControlValueEqual $control $now $applied.value)) {
                    $candidateConfirmed = $true
                    $candidateLeft = [pscustomobject]@{ control = $control; currentValue = $now; appliedValue = $applied.value; originalValue = $original; outcome = 'leftAsSet'; reason = $script:RooIndustriesLeftAsSet }
                } else {
                    if ($null -ne $Change -and [bool](Get-RooIndustriesPropertyValue $Change 'blocked' $false)) { throw [string](Get-RooIndustriesPropertyValue $Change 'blockedReason' $script:RooIndustriesLeftAsSetChangedBack) }
                    $reviewed = $false
                    foreach ($candidate in @(Get-RooIndustriesPreviewControlChanges $Entry)) { if ([object]::ReferenceEquals($candidate, $Change)) { $reviewed = $true; break } }
                    if ($null -eq $Change -or -not $reviewed -or [string](Get-RooIndustriesPropertyValue $Change 'control' '') -cne $control -or
                        -not (Test-RooIndustriesControlValueEqual $control (Get-RooIndustriesPropertyValue $Change 'proposedValue' $null) $original) -or
                        [string](Get-RooIndustriesPropertyValue $Change 'action' '') -notlike 'restore*') { throw $script:RooIndustriesLeftAsSetChangedBack }
                    try {
                        Invoke-RooIndustriesProcessControlChange $Process $Change
                        $candidateConfirmed = $true
                        $candidateRestored = $true
                    } catch {
                        if ($_.Exception.Message -cne $script:RooIndustriesChangedExternally) { throw }
                        $now = Get-RooIndustriesProcessControlReadback $Process $control
                        if ([string]::IsNullOrWhiteSpace([string]$now)) { throw $script:RooIndustriesLeftAsSetChangedBack }
                        $applied = Get-RooIndustriesAppliedControlValue $Snapshot $control $now
                        if (Test-RooIndustriesControlValueEqual $control $now $original) {
                            $candidateConfirmed = $true
                        } elseif ($applied.known -and $applied.verified -and -not (Test-RooIndustriesControlValueEqual $control $now $applied.value)) {
                            $candidateConfirmed = $true
                            $candidateLeft = [pscustomobject]@{ control = $control; currentValue = $now; appliedValue = $applied.value; originalValue = $original; outcome = 'leftAsSet'; reason = $script:RooIndustriesLeftAsSet }
                        } else { throw $script:RooIndustriesLeftAsSetChangedBack }
                    }
                }
            }
        }
    } catch { $errors.Add($_.Exception.Message) | Out-Null }
    finally {
        if ($instanceHeld) {
            try { $instanceMutex.ReleaseMutex() } catch { $cleanupFailed = $true; $errors.Add('Instance release: ' + $_.Exception.Message) | Out-Null }
        }
        if ($null -ne $instanceMutex) {
            try { $instanceMutex.Dispose() } catch { $cleanupFailed = $true; $errors.Add('Instance dispose: ' + $_.Exception.Message) | Out-Null }
        }
        if ($null -ne $gate) {
            try { $gate.ReleaseMutex() } catch { $cleanupFailed = $true; $errors.Add('Governor release: ' + $_.Exception.Message) | Out-Null }
            try { $gate.Dispose() } catch { $cleanupFailed = $true; $errors.Add('Governor dispose: ' + $_.Exception.Message) | Out-Null }
        }
        if ($queryHandle -ne [IntPtr]::Zero) {
            try { if (-not [RooIndustriesNativeProcessControl]::CloseHandle($queryHandle)) { throw 'Windows could not close the original query handle.' } }
            catch { $cleanupFailed = $true; $errors.Add('Query handle close: ' + $_.Exception.Message) | Out-Null }
        }
    }
    if ($errors.Count -gt 0) {
        return [pscustomobject]@{ confirmed = $false; restored = $false; leftAsSet = $null; reason = ($errors -join '; '); instanceEnded = $false; cleanupFailed = $cleanupFailed }
    }
    if ($candidateEnded) {
        return [pscustomobject]@{ confirmed = $false; restored = $false; leftAsSet = $null; reason = 'This app was already closed or restarted. Nothing remains to restore for the saved instance.'; instanceEnded = $true; cleanupFailed = $false }
    }
    return [pscustomobject]@{ confirmed = $candidateConfirmed; restored = $candidateRestored; leftAsSet = $candidateLeft; reason = if ($candidateConfirmed) { $null } else { $script:RooIndustriesLeftAsSetChangedBack }; instanceEnded = $false; cleanupFailed = $false }
}

function New-RooIndustriesLeftAsSetItem {
    param($Entry, $Left)
    return [pscustomobject]@{
        processId = Get-RooIndustriesPropertyValue $Entry 'processId' 0
        processName = Get-RooIndustriesPropertyValue $Entry 'processName' ''
        control = Get-RooIndustriesPropertyValue $Left 'control' ''
        currentValue = Get-RooIndustriesPropertyValue $Left 'currentValue' $null
        appliedValue = Get-RooIndustriesPropertyValue $Left 'appliedValue' $null
        originalValue = Get-RooIndustriesPropertyValue $Left 'originalValue' $null
        outcome = 'leftAsSet'
        reason = $script:RooIndustriesLeftAsSet
    }
}

function Format-RooIndustriesLeftAsSetText {
    param([object[]]$Items)
    $items = @(Get-RooIndustriesArray $Items)
    if ($items.Count -eq 0) { return '' }
    $names = $items | ForEach-Object {
        $label = switch ([string]$_.control) { 'priorityClass' { 'CPU priority' } 'affinityMask' { 'CPU affinity' } 'ioPriority' { 'I/O priority' } 'memoryPriority' { 'memory priority' } 'gpuPriority' { 'GPU priority' } default { [string]$_.control } }
        [string]$_.processName + ' ' + $label + ' (' + [string]$_.currentValue + ')'
    }
    return ' Left as another program set it: ' + ($names -join ', ') + '.'
}

function Invoke-RooIndustriesProcessControlChange {
    param(
        [System.Diagnostics.Process]$Process,
        [object]$Change
    )
    $control = [string](Get-RooIndustriesPropertyValue $Change 'control' '')
    $value = Get-RooIndustriesPropertyValue $Change 'proposedValue' $null
    $action = [string](Get-RooIndustriesPropertyValue $Change 'action' '')
    $Change | Add-Member -NotePropertyName outcome -NotePropertyValue 'pending' -Force
    $refused = $true
    try {
        if (Test-RooIndustriesGovernorOwnsControl $Process $control) { throw $script:RooIndustriesGovernorManaged }
        if ([string](Get-RooIndustriesPropertyValue $Change 'priorityDirection' '') -in 'lower','raise') {
            $directionReason = Get-RooIndustriesPriorityDirectionReason $Change (Get-RooIndustriesProcessControlReadback $Process $control)
            if ($directionReason) { throw $directionReason }
        }
        if (-not (Test-RooIndustriesControlValueEqual $control (Get-RooIndustriesProcessControlReadback $Process $control) (Get-RooIndustriesPropertyValue $Change 'currentValue' $null))) { throw $script:RooIndustriesChangedExternally }
        $refused = $false
        switch ($control) {
            'priorityClass' {
                $priority = [string]$value
                if (-not (Test-RooIndustriesPriorityAllowed $priority -Restoring:($action -eq 'restorePriority'))) { throw "Priority class '$priority' is outside the allow-list." }
                $Process.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::$priority
            }
            'affinityMask' {
                if (-not (Test-RooIndustriesAffinityMaskAllowed $value)) { throw "Affinity mask '$value' is invalid." }
                $Process.ProcessorAffinity = [IntPtr]([int64]$value)
            }
            'ioPriority' {
                $priority = [string]$value
                if (-not (Test-RooIndustriesIoPriorityAllowed $priority -Restoring:($action -eq 'restoreIoPriority'))) { throw "I/O priority '$priority' is outside the allow-list." }
                Set-RooIndustriesProcessIoPriority $Process $priority -Restoring:($action -eq 'restoreIoPriority')
            }
            'gpuPriority' {
                $priority = [string]$value
                if (-not (Test-RooIndustriesGpuPriorityAllowed $priority)) { throw "GPU priority '$priority' is outside the allow-list." }
                Set-RooIndustriesProcessGpuPriority $Process $priority
            }
            'memoryPriority' {
                Set-RooIndustriesProcessMemoryPriority $Process $value
            }
            default {
                throw "Unsupported process control '$control'."
            }
        }
        $actual = Get-RooIndustriesProcessControlReadback $Process $control
        if (-not (Test-RooIndustriesControlValueEqual $control $actual $value)) { throw "Windows kept a different value for $control (requested $value, read back $actual)." }
        $Change.outcome = 'applied'
    } catch {
        $Change.outcome = 'failed'
        $Change | Add-Member -NotePropertyName refused -NotePropertyValue $refused -Force
        throw
    }
}
