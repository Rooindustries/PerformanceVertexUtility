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

function Resolve-RooIndustriesProcessPolicyRestoreAuditStateRoot {
    param(
        [string]$StateRoot,
        [string]$SessionId,
        [string[]]$SessionFiles
    )
    $runtime = try { Resolve-RooIndustriesProcessPolicyRuntimeStateRoot '' } catch { Get-RooIndustriesProcessPolicyTempStateRoot }
    $chosen = $runtime
    $roots = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
        $chosen = Resolve-RooIndustriesProcessPolicyRuntimeStateRoot $StateRoot
        $roots.Add($chosen) | Out-Null
    } else {
        foreach ($file in @($SessionFiles)) {
            $sessions = Split-Path (Split-Path $file -Parent) -Parent
            if ($sessions -and (Split-Path $sessions -Leaf) -eq $script:RooIndustriesProcessPolicyStateFolderName) {
                $roots.Add((Split-Path $sessions -Parent)) | Out-Null
            }
        }
    }
    $roots.Add($runtime) | Out-Null
    $roots.Add((Get-RooIndustriesProcessPolicyTempStateRoot)) | Out-Null
    if ([string]::IsNullOrWhiteSpace($SessionId)) { return $chosen }
    foreach ($root in @($roots.ToArray())) {
        try {
            $path = Get-RooIndustriesProcessPolicyAuditPath $root
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            foreach ($line in @(Get-Content -LiteralPath $path -ErrorAction Stop)) {
                if (-not $line.Contains($SessionId)) { continue }
                $row = try { $line | ConvertFrom-Json } catch { $null }
                if ([string](Get-RooIndustriesPropertyValue $row 'sessionId' '') -eq $SessionId -and [string](Get-RooIndustriesPropertyValue $row 'action' '') -eq 'sessionApply') { return $root }
            }
        } catch { }
    }
    return $chosen
}

function Get-RooIndustriesProcessPolicyAuditPath {
    param([string]$StateRoot)
    return Join-Path (Join-Path (Resolve-RooIndustriesProcessPolicyRuntimeStateRoot $StateRoot) $script:RooIndustriesProcessPolicyAuditFolderName) 'audit.jsonl'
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
        [object[]]$Rows
    )
    $items = @(Get-RooIndustriesArray $Rows)
    if ($items.Count -eq 0) { return $null }
    $path = Get-RooIndustriesProcessPolicyAuditPath $StateRoot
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
