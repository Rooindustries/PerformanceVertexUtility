if (-not (Get-Command Get-RooIndustriesProcessPolicyPreview -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'ProcessPolicy.Common.ps1')
}

$script:RooIndustriesProcessPolicyAuditFolderName = 'process-policy-audit'

function Resolve-RooIndustriesProcessPolicyRuntimeStateRoot {
    param([string]$StateRoot)
    if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
        return Resolve-RooIndustriesPath $StateRoot $StateRoot
    }
    $envRoot = [Environment]::GetEnvironmentVariable('ROO_INDUSTRIES_PROCESS_POLICY_STATE_ROOT')
    if (-not [string]::IsNullOrWhiteSpace($envRoot)) {
        return [System.IO.Path]::GetFullPath($envRoot)
    }
    return Get-RooIndustriesProcessPolicyTempStateRoot
}

function Get-RooIndustriesProcessPolicyTempStateRoot {
    return [System.IO.Path]::GetFullPath((Join-Path ([System.IO.Path]::GetTempPath()) 'roo-industries-optimization-suite\process-policy-runtime'))
}

function Read-RooIndustriesProcessPolicySessionAuditRows {
    param(
        [string]$Path,
        [string]$SessionId
    )
    if ([string]::IsNullOrWhiteSpace($SessionId) -or -not (Test-Path -LiteralPath $Path)) { return @() }
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($match in @(Select-String -LiteralPath $Path -SimpleMatch -Pattern $SessionId -ErrorAction Stop)) {
        $row = try { $match.Line | ConvertFrom-Json } catch { $null }
        if ([string](Get-RooIndustriesPropertyValue $row 'sessionId' '') -eq $SessionId) { $rows.Add($row) | Out-Null }
    }
    return @($rows.ToArray())
}

function Get-RooIndustriesProcessPolicyAuditPath {
    param(
        [string]$StateRoot,
        [string]$SessionFile = '',
        [string]$SessionId = ''
    )
    $explicit = if ([string]::IsNullOrWhiteSpace($StateRoot)) { $null } else { Resolve-RooIndustriesProcessPolicyRuntimeStateRoot $StateRoot }
    $runtime = Resolve-RooIndustriesProcessPolicyRuntimeStateRoot ''
    $own = $null
    if (-not [string]::IsNullOrWhiteSpace($SessionFile)) {
        $sessions = Split-Path (Split-Path $SessionFile -Parent) -Parent
        if ((Split-Path $sessions -Leaf) -eq $script:RooIndustriesProcessPolicyStateFolderName) { $own = Split-Path $sessions -Parent }
    }
    foreach ($root in @($explicit, $own, $runtime, (Get-RooIndustriesProcessPolicyTempStateRoot))) {
        if (-not $root) { continue }
        $path = Join-Path (Join-Path $root $script:RooIndustriesProcessPolicyAuditFolderName) 'audit.jsonl'
        if (@(Read-RooIndustriesProcessPolicySessionAuditRows $path $SessionId | Where-Object { $_.action -eq 'sessionApply' }).Count -gt 0) { return $path }
    }
    $installed = Split-Path (Resolve-RooIndustriesProcessPolicyStateRoot '') -Parent
    $chosen = if ($explicit) { $explicit } elseif ($own -and $own -ne $installed) { $own } else { $runtime }
    return Join-Path (Join-Path $chosen $script:RooIndustriesProcessPolicyAuditFolderName) 'audit.jsonl'
}

function New-RooIndustriesProcessPolicyTargetIdentity {
    param([object]$Target)
    $processId = Get-RooIndustriesPropertyValue $Target 'processId' (Get-RooIndustriesPropertyValue $Target 'pid' $null)
    $processName = [string](Get-RooIndustriesPropertyValue $Target 'processName' (Get-RooIndustriesPropertyValue $Target 'name' ''))
    $path = Get-RooIndustriesPropertyValue $Target 'executablePath' $null
    $publisher = Get-RooIndustriesPropertyValue $Target 'publisher' $null
    $identity = if ($null -ne $processId -and -not [string]::IsNullOrWhiteSpace($processName)) {
        "$processName`:$processId"
    } elseif (-not [string]::IsNullOrWhiteSpace($processName)) {
        $processName
    } else {
        $null
    }
    return [pscustomobject]@{
        identity = $identity
        processId = $processId
        processName = if ([string]::IsNullOrWhiteSpace($processName)) { $null } else { $processName }
        executablePath = $path
        publisher = $publisher
    }
}

function New-RooIndustriesProcessPolicyAuditRow {
    param(
        [string]$Action,
        [string]$RuleId = $null,
        [string]$SessionId = $null,
        [object]$Target = $null,
        [string]$Control,
        [object]$BeforeValue = $null,
        [object]$AfterValue = $null,
        [string]$Reason = '',
        [string]$ProtectionCategory = 'unknown',
        [string]$RestorePath = $null,
        [bool]$RestoreAvailable = $false,
        [string]$Outcome = 'recorded',
        [bool]$DryRun = $true,
        [string]$Source
    )
    $targetIdentity = New-RooIndustriesProcessPolicyTargetIdentity $Target
    return [pscustomobject]@{
        schemaVersion = 1
        auditId = if ($Action -eq 'sessionRestore') { "process-policy-audit-$SessionId-$($targetIdentity.identity)-$Control-$Outcome".ToLowerInvariant() -replace '[^a-z0-9\-]+', '-' } else { "process-policy-audit-$([guid]::NewGuid().ToString('N'))" }
        timestampUtc = Get-RooIndustriesUtcStamp
        action = $Action
        source = $Source
        ruleId = $RuleId
        sessionId = $SessionId
        targetProcessIdentity = $targetIdentity.identity
        targetProcess = $targetIdentity
        control = $Control
        beforeValue = $BeforeValue
        afterValue = $AfterValue
        reason = $Reason
        protectionCategory = $ProtectionCategory
        restore = [pscustomobject]@{
            available = $RestoreAvailable
            path = $RestorePath
        }
        outcome = $Outcome
        dryRun = $DryRun
    }
}

function Add-RooIndustriesProcessPolicyAuditRows {
    param(
        [string]$StateRoot,
        [object[]]$Rows,
        [string]$Path = ''
    )
    $items = @(Get-RooIndustriesArray $Rows)
    if ($items.Count -eq 0) { return $null }
    $path = if ($Path) { $Path } else { Get-RooIndustriesProcessPolicyAuditPath $StateRoot }
    Ensure-RooIndustriesDirectory (Split-Path $path -Parent)
    foreach ($row in $items) {
        ($row | ConvertTo-Json -Depth 24 -Compress) | Add-Content -LiteralPath $path -Encoding UTF8
    }
    return $path
}

function Read-RooIndustriesProcessPolicyAuditRows {
    param([string]$StateRoot)
    $path = Get-RooIndustriesProcessPolicyAuditPath $StateRoot
    $rows = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    foreach ($line in @(Get-Content -LiteralPath $path)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $rows.Add(($line | ConvertFrom-Json)) | Out-Null } catch { }
    }
    return @($rows.ToArray())
}
