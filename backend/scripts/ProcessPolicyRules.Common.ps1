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
    return [System.IO.Path]::GetFullPath((Join-Path ([System.IO.Path]::GetTempPath()) 'roo-industries-optimization-suite\process-policy-runtime'))
}

function Get-RooIndustriesProcessPolicyRuntimeAuditPath {
    param([string]$StateRoot)
    return Join-Path (Join-Path (Resolve-RooIndustriesProcessPolicyRuntimeStateRoot $StateRoot) $script:RooIndustriesProcessPolicyAuditFolderName) 'audit.jsonl'
}

function Test-RooIndustriesProcessPolicyAuditHasSession {
    param(
        [string]$Path,
        [string]$SessionId
    )
    return (Test-Path -LiteralPath $Path) -and [bool](Select-String -LiteralPath $Path -SimpleMatch -Quiet -Pattern "`"sessionId`":`"$SessionId`"")
}

function Get-RooIndustriesProcessPolicyAuditPath {
    param(
        [string]$StateRoot,
        [string]$SessionFile = '',
        [string]$SessionId = ''
    )
    $sessions = Resolve-RooIndustriesProcessPolicyStateRoot $StateRoot
    if (-not [string]::IsNullOrWhiteSpace($SessionFile)) {
        $folder = Split-Path (Split-Path $SessionFile -Parent) -Parent
        if ((Split-Path $folder -Leaf) -eq $script:RooIndustriesProcessPolicyStateFolderName) { $sessions = $folder }
    }
    $path = Join-Path (Join-Path (Split-Path $sessions -Parent) $script:RooIndustriesProcessPolicyAuditFolderName) 'audit.jsonl'
    if ([string]::IsNullOrWhiteSpace($SessionId)) { return $path }
    $legacy = Get-RooIndustriesProcessPolicyRuntimeAuditPath $StateRoot
    if ($legacy -ne $path -and -not (Test-RooIndustriesProcessPolicyAuditHasSession $path $SessionId) -and (Test-RooIndustriesProcessPolicyAuditHasSession $legacy $SessionId)) {
        return $legacy
    }
    return $path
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
        auditId = "process-policy-audit-$([guid]::NewGuid().ToString('N'))"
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
        [string]$SessionFile = '',
        [string]$SessionId = '',
        [object[]]$Rows
    )
    $items = @(Get-RooIndustriesArray $Rows)
    if ($items.Count -eq 0) { return $null }
    $path = Get-RooIndustriesProcessPolicyAuditPath $StateRoot $SessionFile $SessionId
    Ensure-RooIndustriesDirectory (Split-Path $path -Parent)
    foreach ($row in $items) {
        ($row | ConvertTo-Json -Depth 24 -Compress) | Add-Content -LiteralPath $path -Encoding UTF8
    }
    return $path
}

function Read-RooIndustriesProcessPolicyAuditRows {
    param([string]$StateRoot)
    $path = Get-RooIndustriesProcessPolicyAuditPath $StateRoot
    $legacy = Get-RooIndustriesProcessPolicyRuntimeAuditPath $StateRoot
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($file in @(if ($legacy -ne $path) { $legacy }; $path)) {
        if (-not (Test-Path -LiteralPath $file)) { continue }
        foreach ($line in @(Get-Content -LiteralPath $file)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $rows.Add(($line | ConvertFrom-Json)) | Out-Null } catch { }
        }
    }
    return @($rows.ToArray())
}
