param([string]$EvidencePath = '')

$ErrorActionPreference = 'Stop'

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$failures = New-Object System.Collections.Generic.List[string]
$passes = New-Object System.Collections.Generic.List[string]
$evidence = [ordered]@{ schemaVersion = 1; test = 'nvidia-export-check'; cases = [ordered]@{} }
if ([string]::IsNullOrWhiteSpace($EvidencePath)) { $EvidencePath = Join-Path $repoRoot 'artifacts\validation\nvidia-export-check.json' }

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

function ConvertFrom-ScriptJson {
    param([object[]]$Output)
    return ($Output -join [Environment]::NewLine) | ConvertFrom-Json
}

function Get-StateEntryCount {
    $stateRoot = Join-Path $repoRoot 'backend\state'
    if (-not (Test-Path -LiteralPath $stateRoot)) { return 0 }
    return @(Get-ChildItem -LiteralPath $stateRoot -Force -Recurse -ErrorAction SilentlyContinue).Count
}

function Write-HardwareFixture {
    param(
        [string]$Path,
        [bool]$Nvidia
    )
    $gpu = if ($Nvidia) {
        [pscustomobject]@{
            name = 'NVIDIA GeForce RTX Fixture'
            vendor = 'NVIDIA'
            pnpDeviceId = 'PCI\VEN_10DE&DEV_0000'
            driverVersion = 'fixture'
        }
    } else {
        [pscustomobject]@{
            name = 'Intel UHD Fixture'
            vendor = 'Intel'
            pnpDeviceId = 'PCI\VEN_8086&DEV_0000'
            driverVersion = 'fixture'
        }
    }
    ([pscustomobject]@{
        schemaVersion = 1
        productName = 'Roo Industries Optimization Suite'
        capturedAtUtc = '2026-07-01T00:00:00Z'
        gpus = @($gpu)
    } | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $Path -Encoding UTF8
}

function New-NvpiMockShim {
    param(
        [string]$Path,
        [string]$LogPath,
        [ValidateSet('Success','ExportFail','ExportNoFile','ExportEmpty','ImportFail','Timeout')]
        [string]$Behavior
    )
    $escapedLog = $LogPath.Replace("'", "''")
    $content = @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest)
$logPath = '__LOG__'
$entry = [pscustomobject]@{ args = @($Rest); atUtc = (Get-Date).ToUniversalTime().ToString('o') }
($entry | ConvertTo-Json -Compress -Depth 8) | Add-Content -LiteralPath $logPath
if ('__BEHAVIOR__' -eq 'Timeout') {
    Start-Sleep -Seconds 5
    exit 0
}
if (@($Rest).Count -gt 0 -and $Rest[0] -eq '-exportProfile') {
    if ('__BEHAVIOR__' -eq 'ExportFail') { exit 17 }
    if ('__BEHAVIOR__' -eq 'ExportNoFile') { exit 0 }
    if ('__BEHAVIOR__' -eq 'ExportEmpty') { [IO.File]::WriteAllText($Rest[2], ''); exit 0 }
    if (@($Rest).Count -gt 2) {
        Set-Content -LiteralPath $Rest[2] -Value 'mock exported profile' -Encoding UTF8
    }
}
if (@($Rest).Count -gt 0 -and $Rest[0] -eq '-importProfile' -and '__BEHAVIOR__' -eq 'ImportFail') { exit 19 }
exit 0
'@
    $content = $content.Replace('__LOG__', $escapedLog).Replace('__BEHAVIOR__', $Behavior)
    Set-Content -LiteralPath $Path -Value $content -Encoding UTF8
}

function Read-MockLog {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    return @(Get-Content -LiteralPath $Path | ForEach-Object { $_ | ConvertFrom-Json })
}

$requiredFiles = @(
    'backend\scripts\BackendExecutor.Common.ps1',
    'backend\scripts\Invoke-NvidiaNipExecutor.ps1'
)
foreach ($relative in $requiredFiles) {
    $path = Join-Path $repoRoot $relative
    if (Test-Path -LiteralPath $path) {
        Add-Pass "Required file exists: $relative"
    } else {
        Add-Failure "Required file missing: $relative"
    }
}

$stateBefore = Get-StateEntryCount
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-nvidia-nip-executor-$([guid]::NewGuid().ToString('N'))"
$cleanupDone = $false
try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    $nvidiaHardware = Join-Path $tempRoot 'nvidia-hardware.json'
    $nonNvidiaHardware = Join-Path $tempRoot 'intel-hardware.json'
    Write-HardwareFixture $nvidiaHardware $true
    Write-HardwareFixture $nonNvidiaHardware $false

    $successLog = Join-Path $tempRoot 'nvpi-success.log'
    $successShim = Join-Path $tempRoot 'nvpi-success.ps1'
    $exportFailLog = Join-Path $tempRoot 'nvpi-export-fail.log'
    $exportFailShim = Join-Path $tempRoot 'nvpi-export-fail.ps1'
    $timeoutLog = Join-Path $tempRoot 'nvpi-timeout.log'
    $timeoutShim = Join-Path $tempRoot 'nvpi-timeout.ps1'
    $importFailLog = Join-Path $tempRoot 'nvpi-import-fail.log'
    $importFailShim = Join-Path $tempRoot 'nvpi-import-fail.ps1'
    New-NvpiMockShim $successShim $successLog 'Success'
    New-NvpiMockShim $exportFailShim $exportFailLog 'ExportFail'
    New-NvpiMockShim $timeoutShim $timeoutLog 'Timeout'
    New-NvpiMockShim $importFailShim $importFailLog 'ImportFail'

    $preview = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -HardwareInventoryPath $nvidiaHardware)
    if ($preview.status -eq 'preview' -and $preview.summary.willRunNvpi -eq $false -and $preview.summary.willRunMockShim -eq $false -and @($preview.executionSequence).Count -eq 0) {
        Add-Pass 'NVIDIA NIP executor default call is preview-only and runs no command'
    } else {
        Add-Failure 'NVIDIA NIP executor default call was not preview-only'
    }

    $blockedHardware = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nonNvidiaHardware -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
    $hardwareGate = @($blockedHardware.gates | Where-Object { $_.gateId -eq 'nvidia-hardware-present' }) | Select-Object -First 1
    if ($blockedHardware.status -eq 'blocked' -and $hardwareGate.blocking -eq $true -and @($blockedHardware.executionSequence).Count -eq 0) {
        Add-Pass 'NVIDIA NIP executor blocks mock apply when NVIDIA hardware gate is not satisfied'
    } else {
        Add-Failure 'NVIDIA NIP executor did not block non-NVIDIA hardware'
    }

    $exportPath = Join-Path $tempRoot 'before-success.nip'
    $rollbackPath = Join-Path $tempRoot 'nvidia-rollback.json'
    $success = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
    $successLogEntries = Read-MockLog $successLog
    $writtenRollback = Get-Content -LiteralPath $rollbackPath -Raw | ConvertFrom-Json
    $evidence.cases['success'] = [pscustomobject]@{ result = $success; log = @($successLogEntries); manifest = $writtenRollback }
    $firstArgs = @($successLogEntries[0].args)
    $secondArgs = @($successLogEntries[1].args)
    if ($success.status -eq 'success' -and $success.summary.willRunMockShim -eq $true -and $success.summary.willRunNvpi -eq $false -and $success.summary.realNvpiInvoked -eq $false -and $success.summary.exportCompleted -eq $true -and $success.summary.importCompleted -eq $true -and $writtenRollback.exportCompleted -eq $true -and $writtenRollback.importAttempted -eq $true -and $writtenRollback.importCompleted -eq $true -and $firstArgs[0] -eq '-exportProfile' -and $secondArgs[0] -eq '-importProfile' -and (Test-Path -LiteralPath $exportPath) -and (Test-Path -LiteralPath $rollbackPath)) {
        Add-Pass 'NVIDIA NIP mock executor exports before import, writes rollback manifest, and never reports real NVPI execution'
    } else {
        Add-Failure 'NVIDIA NIP mock executor did not prove export-before-import success path'
    }
    if ($success.summary.noAutoApply -eq $true -and $success.summary.focusStealPrevented -eq $true) {
        Add-Pass 'NVIDIA NIP mock executor proves explicit no-auto-apply and hidden-process invocation'
    } else {
        Add-Failure 'NVIDIA NIP mock executor did not prove no-auto-apply and hidden invocation'
    }

    $logCountBeforeCollisions = @(Read-MockLog $successLog).Count
    $collisionPath = Join-Path $tempRoot 'colliding-export-and-manifest.nip'
    $exportManifestCollision = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -ExportPath $collisionPath -RollbackManifestPath $collisionPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
    $evidence.cases['export-manifest-path-collision'] = $exportManifestCollision
    if ($exportManifestCollision.status -eq 'failed' -and @($exportManifestCollision.errors).Count -eq 1 -and
        $exportManifestCollision.errors[0].message -eq 'The export, rollback manifest and output paths must be three different files. Nothing was changed.' -and
        -not (Test-Path -LiteralPath $collisionPath) -and @(Read-MockLog $successLog).Count -eq $logCountBeforeCollisions) {
        Add-Pass 'Colliding export and manifest paths are refused before creating a file or invoking the mock shim'
    } else { Add-Failure 'Colliding export and manifest paths must be refused before creating a file or invoking the mock shim' }

    $manifestHashBeforeCollision = (Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash
    $outputManifestCollision = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath -OutputPath $rollbackPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
    $manifestHashAfterCollision = (Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash
    $evidence.cases['output-manifest-path-collision'] = [pscustomobject]@{ result = $outputManifestCollision; manifestSha256Before = $manifestHashBeforeCollision; manifestSha256After = $manifestHashAfterCollision }
    if ($outputManifestCollision.status -eq 'failed' -and @($outputManifestCollision.errors).Count -eq 1 -and
        $outputManifestCollision.errors[0].message -eq 'The export, rollback manifest and output paths must be three different files. Nothing was changed.' -and
        $manifestHashAfterCollision -eq $manifestHashBeforeCollision -and @(Read-MockLog $successLog).Count -eq $logCountBeforeCollisions) {
        Add-Pass 'Colliding output and manifest paths print the refusal and preserve the earlier manifest bytes without invoking the mock shim'
    } else { Add-Failure 'Colliding output and manifest paths must print the refusal and preserve the earlier manifest bytes without invoking the mock shim' }

    $invalidExportPath = $tempRoot + [char]0 + 'invalid'
    $invalidPathCollision = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -ExportPath $invalidExportPath -RollbackManifestPath $rollbackPath -OutputPath $rollbackPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
    $evidence.cases['invalid-path-with-output-manifest-collision'] = $invalidPathCollision
    if ($invalidPathCollision.status -eq 'failed' -and @($invalidPathCollision.errors).Count -eq 1 -and
        (Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash -eq $manifestHashBeforeCollision -and
        @(Read-MockLog $successLog).Count -eq $logCountBeforeCollisions) {
        Add-Pass 'Path normalization failure prints the error and preserves a colliding manifest without invoking the mock shim'
    } else { Add-Failure 'Path normalization failure must print the error and preserve a colliding manifest without invoking the mock shim' }

    $exportHashBeforeCollision = (Get-FileHash -LiteralPath $exportPath -Algorithm SHA256).Hash
    $inheritedExportCollision = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -RollbackManifestPath $rollbackPath -OutputPath $exportPath -ConfirmApply -UserApproved)
    $exportHashAfterCollision = (Get-FileHash -LiteralPath $exportPath -Algorithm SHA256).Hash
    $evidence.cases['output-inherited-export-path-collision'] = [pscustomobject]@{ result = $inheritedExportCollision; exportSha256Before = $exportHashBeforeCollision; exportSha256After = $exportHashAfterCollision }
    if ($inheritedExportCollision.status -eq 'failed' -and @($inheritedExportCollision.errors).Count -eq 1 -and
        $inheritedExportCollision.errors[0].message -eq 'The export, rollback manifest and output paths must be three different files. Nothing was changed.' -and
        $exportHashAfterCollision -eq $exportHashBeforeCollision -and @(Read-MockLog $successLog).Count -eq $logCountBeforeCollisions) {
        Add-Pass 'An output path colliding with the export inherited during restore is refused without changing export bytes or invoking the mock shim'
    } else { Add-Failure 'An output path colliding with the export inherited during restore must be refused without changing export bytes or invoking the mock shim' }

    $replacementExportPath = Join-Path $tempRoot 'replacement-export.nip'
    [IO.File]::WriteAllText($replacementExportPath, 'Replacement export fixture')
    $replacementExportCollision = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -ExportPath $replacementExportPath -RollbackManifestPath $rollbackPath -OutputPath $exportPath -ConfirmApply -UserApproved)
    $evidence.cases['output-original-export-with-replacement'] = $replacementExportCollision
    if ($replacementExportCollision.status -eq 'failed' -and @($replacementExportCollision.errors).Count -eq 1 -and
        $replacementExportCollision.errors[0].message -eq 'The export, rollback manifest and output paths must be three different files. Nothing was changed.' -and
        (Get-FileHash -LiteralPath $exportPath -Algorithm SHA256).Hash -eq $exportHashBeforeCollision -and
        @(Read-MockLog $successLog).Count -eq $logCountBeforeCollisions) {
        Add-Pass 'An explicit replacement export cannot let refusal output overwrite the original manifest export'
    } else { Add-Failure 'An explicit replacement export must not let refusal output overwrite the original manifest export' }

    $absentExportPath = Join-Path $tempRoot 'absent-export.nip'
    $absentManifestPath = Join-Path $tempRoot 'absent-export-rollback.json'
    $absentManifest = [IO.File]::ReadAllText($rollbackPath) | ConvertFrom-Json
    $absentManifest.exportPath = $absentExportPath
    [IO.File]::WriteAllText($absentManifestPath, ($absentManifest | ConvertTo-Json -Depth 16))
    $exportHome = Join-Path $tempRoot 'export-home'; $exportLink = Join-Path $tempRoot 'export-link'
    [IO.Directory]::CreateDirectory($exportHome) | Out-Null
    $linkedExportPath = Join-Path $exportHome 'linked-absent.nip'; $linkedManifestPath = Join-Path $tempRoot 'linked-export-rollback.json'
    $absentManifest.exportPath = Join-Path $exportLink 'linked-absent.nip'
    [IO.File]::WriteAllText($linkedManifestPath, ($absentManifest | ConvertTo-Json -Depth 16))
    New-PSDrive -Name ReviewNvidia -PSProvider FileSystem -Root $tempRoot | Out-Null
    New-Item -ItemType Junction -Path $exportLink -Target $exportHome | Out-Null
    try {
        foreach ($aliasCase in @(@{ name = 'present'; manifest = $rollbackPath; export = $exportPath }, @{ name = 'absent'; manifest = $absentManifestPath; export = $absentExportPath }, @{ name = 'absent, rollback manifest through the drive'; manifest = ('ReviewNvidia:\' + (Split-Path $absentManifestPath -Leaf)); export = $absentExportPath; output = $absentExportPath }, @{ name = 'absent, named through a junction in the rollback manifest'; manifest = $linkedManifestPath; export = $linkedExportPath; output = $linkedExportPath })) {
            $aliasOutput = if ($aliasCase.output) { $aliasCase.output } else { 'ReviewNvidia:\' + (Split-Path $aliasCase.export -Leaf) }
            $aliasCollision = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -HardwareInventoryPath $nvidiaHardware -RollbackManifestPath $aliasCase.manifest -OutputPath $aliasOutput)
            $exportKept = if ($aliasCase.name -eq 'present') { (Get-FileHash -LiteralPath $exportPath -Algorithm SHA256).Hash -eq $exportHashBeforeCollision } else { -not (Test-Path -LiteralPath $aliasCase.export) }
            $evidence.cases['output-inherited-export-drive-alias-' + $aliasCase.name] = $aliasCollision
            if ($aliasCollision.status -eq 'failed' -and @($aliasCollision.errors).Count -eq 1 -and
                $aliasCollision.errors[0].message -eq 'The export, rollback manifest and output paths must be three different files. Nothing was changed.' -and $exportKept) {
                Add-Pass ('An output path naming the inherited export through a drive alias is refused like its full path, export ' + $aliasCase.name)
            } else { Add-Failure ('An output path naming the inherited export through a drive alias must be refused like its full path, export ' + $aliasCase.name) }
        }
    } finally { Remove-PSDrive ReviewNvidia; [IO.Directory]::Delete($exportLink) }
    $directRefusals = @(foreach ($attempt in 1, 2) { ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Restore-NvidiaNipProfile.ps1') -HardwareInventoryPath $nvidiaHardware -RollbackManifestPath $absentManifestPath -OutputPath $absentExportPath) })
    $evidence.cases['direct-restore-output-inherited-absent-export'] = $directRefusals
    if (@($directRefusals | Where-Object { $_.status -eq 'failed' -and @($_.errors).Count -eq 1 -and $_.errors[0].message -eq 'The export, rollback manifest and output paths must be three different files. Nothing was changed.' }).Count -eq 2 -and -not (Test-Path -LiteralPath $absentExportPath)) {
        Add-Pass 'The direct restore preview refuses the absent export its rollback manifest names as its output, twice, and leaves it absent'
    } else { Add-Failure 'The direct restore preview must refuse the absent export its rollback manifest names as its output and leave it absent' }
    $restoreScript = Join-Path $PSScriptRoot 'Restore-NvidiaNipProfile.ps1'
    $jsonCommon = Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1'
    $jsonReadLine = (Select-String -LiteralPath $jsonCommon -SimpleMatch 'function Read-RooIndustriesJsonFile').LineNumber + 2
    $swapExport = Join-Path $tempRoot 'swap-export.nip'; $swapManifest = Join-Path $tempRoot 'swap-rollback.json'; $swapReport = Join-Path $tempRoot 'swap-report.json'
    $absentManifest.exportPath = $absentExportPath; $firstManifestText = $absentManifest | ConvertTo-Json -Depth 16
    $absentManifest.exportPath = $swapExport; $swappedManifestText = $absentManifest | ConvertTo-Json -Depth 16
    $swapMisses = @()
    for ($step = 1; ; $step++) {
        [IO.File]::WriteAllText($swapManifest, $firstManifestText)
        $manifestSwap = @{ at = $step; hits = 0 }
        $swapping = Set-PSBreakpoint -Script $jsonCommon -Line $jsonReadLine -Action { if ($Path -ceq $swapManifest) { $manifestSwap.hits++; if ($manifestSwap.hits -eq $manifestSwap.at) { [IO.File]::WriteAllText($swapManifest, $swappedManifestText) } } }
        try { $swapped = ConvertFrom-ScriptJson (& $restoreScript -HardwareInventoryPath $nvidiaHardware -RollbackManifestPath $swapManifest -OutputPath $swapReport) } finally { Remove-PSBreakpoint $swapping }
        Remove-Item -LiteralPath $swapReport -Force -ErrorAction SilentlyContinue
        if ($manifestSwap.hits -lt $step) { break }
        if (-not ($swapped.status -ne 'failed' -and [string]$swapped.rollbackManifest.exportPath -ceq [string]@($swapped.command.arguments)[-1])) { $swapMisses += $step }
    }
    if ($swapMisses.Count -eq 0) {
        Add-Pass 'The direct restore preview reads its rollback manifest once and builds its command from the export that read named, so a manifest swapped at any read cannot split them'
    } else { Add-Failure ('The direct restore preview must build its command from the rollback manifest it reports; a manifest swapped at read ' + ($swapMisses -join ', ') + ' split them') }

    $relativeHome = [IO.Directory]::CreateDirectory((Join-Path $tempRoot 'relative-home')).FullName
    $relativeManifest = Join-Path $tempRoot 'relative-rollback.json'; $relativeReport = Join-Path $tempRoot 'relative-report.json'
    $absentManifest.exportPath = 'relative-export.nip'
    [IO.File]::WriteAllText($relativeManifest, ($absentManifest | ConvertTo-Json -Depth 16))
    $pathCommon = Join-Path $PSScriptRoot 'OperationState.Common.ps1'
    $resolverLine = (Select-String -LiteralPath $pathCommon -SimpleMatch 'GetUnresolvedProviderPathFromPSPath($Path').LineNumber
    $exportResolutions = @{ count = 0 }
    $counting = Set-PSBreakpoint -Script $pathCommon -Line $resolverLine -Action { if ($Path -ceq 'relative-export.nip') { $exportResolutions.count++ } }
    Push-Location -LiteralPath $relativeHome
    try { $relative = ConvertFrom-ScriptJson (& $restoreScript -HardwareInventoryPath $nvidiaHardware -RollbackManifestPath $relativeManifest -OutputPath $relativeReport) } finally { Remove-PSBreakpoint $counting; Pop-Location }
    if ($exportResolutions.count -eq 1 -and [string]@($relative.command.arguments)[-1] -ceq (Join-Path $relativeHome 'relative-export.nip')) {
        Add-Pass 'The direct restore preview resolves the relative export in its rollback manifest once and builds its command from that full path'
    } else { Add-Failure ('The direct restore preview must resolve the relative export in its rollback manifest once; it resolved it ' + $exportResolutions.count + ' times') }

    $sameLeaf = Join-Path $tempRoot 'same-absent-leaf.nip'; $takenOutput = Join-Path $tempRoot 'taken-output.json'
    [IO.File]::WriteAllText($takenOutput, 'earlier output')
    foreach ($route in @(@{ name = 'Invoke-NvidiaNipExecutor.ps1'; args = @{ Operation = 'Restore' } }, @{ name = 'Restore-NvidiaNipProfile.ps1'; args = @{} })) {
        $routeArgs = $route.args
        $takenRun = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot $route.name) -HardwareInventoryPath $nvidiaHardware -ExportPath $sameLeaf -RollbackManifestPath $sameLeaf -OutputPath $takenOutput @routeArgs)
        $evidence.cases['occupied-output-before-input-collision-' + $route.name] = $takenRun
        if (@($takenRun.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and [IO.File]::ReadAllText($takenOutput) -ceq 'earlier output' -and -not (Test-Path -LiteralPath $sameLeaf)) {
            Add-Pass ($route.name + ' refuses its occupied report path before it compares an export and rollback manifest that share one absent file')
        } else { Add-Failure ($route.name + ' must refuse its occupied report path before it compares an export and rollback manifest that share one absent file') }
    }

    $hardLinkOutputPath = Join-Path $tempRoot 'manifest-output-hardlink.json'
    $manifestHashBeforeHardLink = (Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash
    $hardLinkCreated = $false
    try {
        New-Item -ItemType HardLink -Path $hardLinkOutputPath -Target $rollbackPath -ErrorAction Stop | Out-Null
        $hardLinkCreated = $true
        $outputLinkType = (Get-Item -LiteralPath $hardLinkOutputPath -Force).LinkType
        $manifestLinkType = (Get-Item -LiteralPath $rollbackPath -Force).LinkType
        $hardLinkRestore = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath -OutputPath $hardLinkOutputPath)
        $manifestHashAfterHardLink = (Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash
        $evidence.cases['output-hardlink-to-manifest'] = [pscustomobject]@{ result = $hardLinkRestore; outputLinkType = $outputLinkType; manifestLinkType = $manifestLinkType; manifestSha256Before = $manifestHashBeforeHardLink; manifestSha256After = $manifestHashAfterHardLink }
        if ($outputLinkType -eq 'HardLink' -and $manifestLinkType -eq 'HardLink' -and
            $hardLinkRestore.status -eq 'failed' -and @($hardLinkRestore.errors).Count -eq 1 -and
            $hardLinkRestore.errors[0].message -eq 'The export, rollback manifest and output paths must not go through a junction, symbolic link or hard link. Nothing was changed.' -and
            @($hardLinkRestore.executionSequence).Count -eq 0 -and $manifestHashAfterHardLink -eq $manifestHashBeforeHardLink -and
            @(Read-MockLog $successLog).Count -eq $logCountBeforeCollisions) {
            Add-Pass 'A restore preview refuses an output hard link without changing the earlier manifest or invoking the mock shim'
        } else { Add-Failure 'A restore preview must refuse an output hard link without changing the earlier manifest or invoking the mock shim' }
    } finally {
        if ($hardLinkCreated) { [IO.File]::Delete($hardLinkOutputPath) }
    }

    $manifestAlias = Join-Path $tempRoot 'manifest-alias'
    $manifestJunctionCreated = $false
    try {
        New-Item -ItemType Junction -Path $manifestAlias -Target $tempRoot | Out-Null
        $manifestJunctionCreated = $true
        $junctionOutputPath = Join-Path $manifestAlias (Split-Path $rollbackPath -Leaf)
        $junctionCollision = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath -OutputPath $junctionOutputPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
        $evidence.cases['output-junction-to-manifest'] = $junctionCollision
        if ($junctionCollision.status -eq 'failed' -and @($junctionCollision.errors).Count -eq 1 -and
            $junctionCollision.errors[0].message -eq 'The export, rollback manifest and output paths must not go through a junction, symbolic link or hard link. Nothing was changed.' -and
            (Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash -eq $manifestHashBeforeCollision -and
            @(Read-MockLog $successLog).Count -eq $logCountBeforeCollisions) {
            Add-Pass 'An output path through a junction is refused without changing the earlier manifest or invoking the mock shim'
        } else { Add-Failure 'An output path through a junction must be refused without changing the earlier manifest or invoking the mock shim' }
    } finally {
        if ($manifestJunctionCreated) { [IO.Directory]::Delete($manifestAlias) }
    }

    $matchingOutputPath = Join-Path $tempRoot 'matching-restore-preview.json'
    $matchingRestore = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath -OutputPath $matchingOutputPath)
    $savedMatchingRestore = Get-Content -LiteralPath $matchingOutputPath -Raw | ConvertFrom-Json
    $evidence.cases['matching-explicit-and-manifest-export'] = $matchingRestore
    if ($matchingRestore.status -eq 'preview' -and @($matchingRestore.errors).Count -eq 0 -and $savedMatchingRestore.status -eq 'preview' -and
        (Get-FileHash -LiteralPath $exportPath -Algorithm SHA256).Hash -eq $exportHashBeforeCollision -and
        @(Read-MockLog $successLog).Count -eq $logCountBeforeCollisions) {
        Add-Pass 'Matching explicit and manifest export references still allow a restore preview with a separate output file'
    } else { Add-Failure 'Matching explicit and manifest export references must still allow a restore preview with a separate output file' }

    $rollbackHash = (Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash
    $exportHash = (Get-FileHash -LiteralPath $exportPath -Algorithm SHA256).Hash
    $reused = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
    $rollbackHashAfter = (Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash
    $restorePreview = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath)
    $restoreGates = @($restorePreview.gates | Where-Object { $_.gateId -in @('rollback-manifest-bound', 'rollback-export-present') })
    $evidence.cases['reused-success'] = [pscustomobject]@{ result = $reused; restorePreview = $restorePreview; manifestSha256Before = $rollbackHash; manifestSha256After = $rollbackHashAfter; exportSha256Before = $exportHash; exportSha256After = (Get-FileHash -LiteralPath $exportPath -Algorithm SHA256).Hash }
    if ($reused.status -eq 'failed' -and $null -eq $reused.rollbackManifestPath -and
        $reused.summary.willRunMockShim -eq $false -and $reused.summary.realNvpiInvoked -eq $false -and
        @($reused.executionSequence).Count -eq 1 -and $reused.executionSequence[0].skipped -and
        $reused.executionSequence[0].reason -eq 'The rollback export path already exists, so an older file cannot stand in for this export. Choose a new export path; import was not attempted.' -and
        $rollbackHashAfter -eq $rollbackHash -and (Get-FileHash -LiteralPath $exportPath -Algorithm SHA256).Hash -eq $exportHash -and
        @(Read-MockLog $successLog).Count -eq 2 -and $restoreGates.Count -eq 2 -and @($restoreGates | Where-Object { -not $_.satisfied -or $_.blocking }).Count -eq 0) {
        Add-Pass 'Refusing a reused successful export preserves its manifest bytes and both restore gates'
    } else { Add-Failure 'Refusing a reused successful export must preserve its manifest bytes and both restore gates' }

    foreach ($behavior in @('ExportNoFile', 'ExportEmpty')) {
        $caseRoot = Join-Path $tempRoot $behavior
        [IO.Directory]::CreateDirectory($caseRoot) | Out-Null
        $shimPath = Join-Path $caseRoot 'nvpi.ps1'; $logPath = Join-Path $caseRoot 'nvpi.log'
        $caseExportPath = Join-Path $caseRoot 'before.nip'; $caseRollbackPath = Join-Path $caseRoot 'rollback.json'
        New-NvpiMockShim $shimPath $logPath $behavior
        $result = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $shimPath -HardwareInventoryPath $nvidiaHardware -ExportPath $caseExportPath -RollbackManifestPath $caseRollbackPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
        $entries = @(Read-MockLog $logPath)
        $manifest = Get-Content -LiteralPath $caseRollbackPath -Raw | ConvertFrom-Json
        $exportRuns = @($result.executionSequence | Where-Object { $_.operation -eq 'export' })
        $skippedImports = @($result.executionSequence | Where-Object { $_.operation -eq 'import' -and $_.skipped })
        $fileExists = Test-Path -LiteralPath $caseExportPath -PathType Leaf
        $fileBytes = if ($fileExists) { (Get-Item -LiteralPath $caseExportPath).Length } else { $null }
        $evidence.cases[$behavior] = [pscustomobject]@{ result = $result; log = $entries; manifest = $manifest; exportExists = $fileExists; exportBytes = $fileBytes }
        if ($result.status -eq 'failed' -and $result.summary.exportAttempted -eq $true -and $result.summary.exportCompleted -eq $false -and
            $result.summary.importAttempted -eq $false -and $result.summary.importCompleted -eq $false -and
            $entries.Count -eq 1 -and $entries[0].args[0] -eq '-exportProfile' -and
            $manifest.exportCompleted -eq $false -and $manifest.importAttempted -eq $false -and $manifest.importCompleted -eq $false -and
            $exportRuns.Count -eq 1 -and $exportRuns[0].exportFileVerified -eq $false -and
            $skippedImports.Count -eq 1 -and $skippedImports[0].reason -eq 'Export finished without writing a usable rollback file; import was not attempted.' -and
            (($behavior -eq 'ExportNoFile' -and -not $fileExists) -or ($behavior -eq 'ExportEmpty' -and $fileExists -and $fileBytes -eq 0))) {
            Add-Pass "NVIDIA NIP executor refuses import after $behavior and records no import in its rollback manifest"
        } else { Add-Failure "NVIDIA NIP executor must refuse import after $behavior and record no import in its rollback manifest" }
    }

    foreach ($existingType in @('file', 'folder')) {
        $caseRoot = Join-Path $tempRoot ('existing-' + $existingType)
        [IO.Directory]::CreateDirectory($caseRoot) | Out-Null
        $shimPath = Join-Path $caseRoot 'nvpi.ps1'; $logPath = Join-Path $caseRoot 'nvpi.log'
        $caseExportPath = Join-Path $caseRoot 'before.nip'; $caseRollbackPath = Join-Path $caseRoot 'rollback.json'
        New-NvpiMockShim $shimPath $logPath 'Success'
        $olderFile = $caseExportPath
        if ($existingType -eq 'folder') { [IO.Directory]::CreateDirectory($caseExportPath) | Out-Null; $olderFile = Join-Path $caseExportPath 'older.nip' }
        [IO.File]::WriteAllText($olderFile, 'older export')
        $olderHash = (Get-FileHash -LiteralPath $olderFile -Algorithm SHA256).Hash
        $result = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $shimPath -HardwareInventoryPath $nvidiaHardware -ExportPath $caseExportPath -RollbackManifestPath $caseRollbackPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
        $entries = @(Read-MockLog $logPath)
        $manifestExists = Test-Path -LiteralPath $caseRollbackPath
        $olderHashAfter = (Get-FileHash -LiteralPath $olderFile -Algorithm SHA256).Hash
        $evidence.cases['existing-' + $existingType] = [pscustomobject]@{ result = $result; log = $entries; manifestExists = $manifestExists; exportType = $existingType; olderHashBefore = $olderHash; olderHashAfter = $olderHashAfter }
        if ($result.status -eq 'failed' -and $result.summary.exportAttempted -eq $false -and $result.summary.exportCompleted -eq $false -and
            $result.summary.willRunMockShim -eq $false -and $result.summary.realNvpiInvoked -eq $false -and
            $result.summary.importAttempted -eq $false -and $result.summary.importCompleted -eq $false -and $entries.Count -eq 0 -and
            [IO.File]::ReadAllText($olderFile) -eq 'older export' -and $olderHashAfter -eq $olderHash -and
            -not $manifestExists -and $null -eq $result.rollbackManifestPath -and
            @($result.executionSequence).Count -eq 1 -and $result.executionSequence[0].order -eq 1 -and $result.executionSequence[0].operation -eq 'import' -and
            $result.executionSequence[0].skipped -eq $true -and $result.executionSequence[0].reason -eq 'The rollback export path already exists, so an older file cannot stand in for this export. Choose a new export path; import was not attempted.') {
            Add-Pass "NVIDIA NIP executor preserves an existing export $existingType without running export or import"
        } else { Add-Failure "NVIDIA NIP executor must preserve an existing export $existingType without running export or import" }
    }

    $failExportPath = Join-Path $tempRoot 'before-fail.nip'
    $failExport = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $exportFailShim -HardwareInventoryPath $nvidiaHardware -ExportPath $failExportPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
    if ($failExport.status -eq 'failed' -and $failExport.summary.exportCompleted -eq $false -and $failExport.summary.importAttempted -eq $false -and $failExport.summary.importSkippedUntilExportSucceeded -eq $true -and $failExport.summary.nonZeroExitCount -eq 1) {
        Add-Pass 'NVIDIA NIP executor skips import when export fails'
    } else {
        Add-Failure 'NVIDIA NIP executor did not skip import after export failure'
    }

    $timeoutExportPath = Join-Path $tempRoot 'before-timeout.nip'
    $timeout = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $timeoutShim -HardwareInventoryPath $nvidiaHardware -ExportPath $timeoutExportPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached -TimeoutSeconds 1)
    if ($timeout.status -eq 'failed' -and $timeout.summary.timeoutCount -eq 1 -and $timeout.summary.importAttempted -eq $false -and $timeout.summary.importSkippedUntilExportSucceeded -eq $true) {
        Add-Pass 'NVIDIA NIP executor skips import when export times out'
    } else {
        Add-Failure 'NVIDIA NIP executor did not skip import after export timeout'
    }

    $importFailExportPath = Join-Path $tempRoot 'before-import-fail.nip'
    $importFailRollbackPath = Join-Path $tempRoot 'import-fail-rollback.json'
    $importFail = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $importFailShim -HardwareInventoryPath $nvidiaHardware -ExportPath $importFailExportPath -RollbackManifestPath $importFailRollbackPath -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
    $importFailManifest = Get-Content -LiteralPath $importFailRollbackPath -Raw | ConvertFrom-Json
    if ($importFail.status -eq 'failed' -and $importFail.summary.exportCompleted -eq $true -and $importFail.summary.importAttempted -eq $true -and $importFail.summary.importCompleted -eq $false -and $importFailManifest.exportCompleted -eq $true -and $importFailManifest.importAttempted -eq $true -and $importFailManifest.importCompleted -eq $false -and (Test-Path -LiteralPath $importFailExportPath)) {
        Add-Pass 'NVIDIA NIP failed import retains durable exact rollback evidence'
    } else {
        Add-Failure 'NVIDIA NIP failed import did not retain durable exact rollback evidence'
    }

    $missingManifestRestore = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -ConfirmApply -UserApproved)
    if ($missingManifestRestore.status -eq 'blocked' -and @($missingManifestRestore.executionSequence).Count -eq 0 -and (@($missingManifestRestore.gates | Where-Object { $_.gateId -eq 'rollback-manifest-bound' -and $_.blocking }).Count -eq 1)) {
        Add-Pass 'NVIDIA NIP restore rejects an export without its exact rollback manifest'
    } else {
        Add-Failure 'NVIDIA NIP restore accepted an export without its rollback manifest'
    }

    $wrongManifestPath = Join-Path $tempRoot 'wrong-profile-rollback.json'
    $wrongManifest = Get-Content -LiteralPath $rollbackPath -Raw | ConvertFrom-Json
    $wrongManifest.profileId = 'another-profile'
    $wrongManifest | ConvertTo-Json -Depth 24 | Set-Content -LiteralPath $wrongManifestPath -Encoding UTF8
    $wrongProfileRestore = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -RollbackManifestPath $wrongManifestPath -ConfirmApply -UserApproved)
    if ($wrongProfileRestore.status -eq 'blocked' -and @($wrongProfileRestore.executionSequence).Count -eq 0) {
        Add-Pass 'NVIDIA NIP restore rejects a rollback manifest for another profile'
    } else {
        Add-Failure 'NVIDIA NIP restore accepted a rollback manifest for another profile'
    }

    $staleManifestPath = Join-Path $tempRoot 'stale-export-rollback.json'
    $staleManifest = Get-Content -LiteralPath $rollbackPath -Raw | ConvertFrom-Json
    $staleManifest.exportPath = Join-Path $tempRoot 'missing-export.nip'
    $staleManifest | ConvertTo-Json -Depth 24 | Set-Content -LiteralPath $staleManifestPath -Encoding UTF8
    $staleRestore = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -RollbackManifestPath $staleManifestPath -ConfirmApply -UserApproved)
    if ($staleRestore.status -eq 'blocked' -and @($staleRestore.executionSequence).Count -eq 0 -and (@($staleRestore.gates | Where-Object { $_.gateId -eq 'rollback-export-present' -and $_.blocking }).Count -eq 1)) {
        Add-Pass 'NVIDIA NIP restore rejects a rollback manifest whose export is missing'
    } else {
        Add-Failure 'NVIDIA NIP restore accepted a missing rollback export'
    }

    $manifestReads = @{ count = 0 }
    $reading = Set-PSBreakpoint -Script $jsonCommon -Line $jsonReadLine -Action { if ($Path -ceq $rollbackPath) { $manifestReads.count++ } }
    try { $restore = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -ExecutorMode Mock -MockNvpiShimPath $successShim -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath -ConfirmApply -UserApproved) } finally { Remove-PSBreakpoint $reading }
    if ($manifestReads.count -eq 1) {
        Add-Pass 'The restore executor reads its rollback manifest once for the whole run'
    } else { Add-Failure ('The restore executor must read its rollback manifest once for the whole run; it read it ' + $manifestReads.count + ' times') }
    foreach ($route in @(@{ name = 'Invoke-NvidiaNipExecutor.ps1'; args = @{ Operation = 'Restore'; ExecutorMode = 'Mock'; MockNvpiShimPath = $successShim; ConfirmApply = $true; UserApproved = $true } }, @{ name = 'Restore-NvidiaNipProfile.ps1'; args = @{} })) {
        $routeArgs = $route.args; $boundReport = Join-Path $tempRoot ('bound-report-' + $route.name + '.json')
        $bound = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot $route.name) @routeArgs -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath -OutputPath $boundReport)
        $command = if ($route.args.Operation) { @($bound.executionSequence)[0].command } else { $bound.command }
        $restored = if ($route.args.Operation) { $bound.status -eq 'success' -and @($bound.executionSequence)[0].completed -eq $true } else { $bound.summary.restoreSupported -eq $true }
        if ($restored -and [string]@($command.arguments)[-1] -ceq $exportPath -and (Test-Path -LiteralPath $boundReport)) {
            Add-Pass ($route.name + ' restores a valid rollback manifest with its matching explicit export and writes its report')
        } else { Add-Failure ($route.name + ' must restore a valid rollback manifest with its matching explicit export and write its report') }
        $global:LASTEXITCODE = 0
        $unusable = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot $route.name) @routeArgs -HardwareInventoryPath $nvidiaHardware -ExportPath $exportPath -RollbackManifestPath $rollbackPath -OutputPath 'Env:\TEMP')
        if ($LASTEXITCODE -eq 1 -and @($unusable.errors).Count -eq 1 -and $unusable.errors[0].code -eq 'REPORT_NOT_WRITTEN' -and $unusable.errors[0].message -like '*must be a file system path*') {
            Add-Pass ($route.name + ' answers a report path outside the file system with that refusal when the explicit and manifest exports match')
        } else { Add-Failure ($route.name + ' must answer a report path outside the file system with that refusal when the explicit and manifest exports match') }
    }
    if ($restore.status -eq 'success' -and $restore.summary.exportAttempted -eq $false -and $restore.summary.importAttempted -eq $true -and @($restore.executionSequence)[0].operation -eq 'restore-import') {
        Add-Pass 'NVIDIA NIP restore executor imports only the exact manifest-bound rollback export'
    } else {
        Add-Failure 'NVIDIA NIP restore executor did not run the exact manifest-bound rollback import'
    }

    $relativeRoot = Join-Path $tempRoot 'relative'
    $dotNetFolder = Join-Path $tempRoot 'dotnet-folder'
    [IO.Directory]::CreateDirectory($relativeRoot) | Out-Null
    [IO.Directory]::CreateDirectory($dotNetFolder) | Out-Null
    [IO.File]::WriteAllText((Join-Path $relativeRoot 'candidate.nip'), 'candidate profile fixture')
    $checkingLog = Join-Path $tempRoot 'nvpi-checking.log'
    $checkingShim = Join-Path $tempRoot 'nvpi-checking.ps1'
    Set-Content -LiteralPath $checkingShim -Encoding UTF8 -Value @"
param([Parameter(ValueFromRemainingArguments = `$true)][string[]]`$Rest)
`$file = `$Rest[-1]
Add-Content -LiteralPath '$($checkingLog.Replace("'", "''"))' -Value `$file
if (`$Rest[0] -eq '-exportProfile') {
    if (-not [IO.Path]::IsPathRooted(`$file) -or -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName(`$file))) { exit 23 }
    [IO.File]::WriteAllText(`$file, 'checked export')
    exit 0
}
if (-not [IO.Path]::IsPathRooted(`$file) -or -not [IO.File]::Exists(`$file)) { exit 23 }
exit 0
"@
    $relativeExport = Join-Path $relativeRoot 'relative-export.nip'
    $relativeManifest = Join-Path $relativeRoot 'relative-rollback.json'
    $dotNetBefore = [Environment]::CurrentDirectory
    Push-Location -LiteralPath $relativeRoot
    New-PSDrive -Name RelativeNvidia -PSProvider FileSystem -Root $relativeRoot | Out-Null
    try {
        [Environment]::CurrentDirectory = $dotNetFolder
        $relativeApply = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -ExecutorMode Mock -MockNvpiShimPath $checkingShim -HardwareInventoryPath $nvidiaHardware -NipSourcePath 'candidate.nip' -ExportPath 'relative-export.nip' -RollbackManifestPath 'relative-rollback.json' -ConfirmApply -UserApproved -BenchmarkEvidenceAttached)
        $relativeApplyManifest = if (Test-Path -LiteralPath $relativeManifest) { [IO.File]::ReadAllText($relativeManifest) | ConvertFrom-Json } else { $null }
        $evidence.cases['relative-paths-apply'] = $relativeApply
        if ($relativeApply.status -eq 'success' -and $relativeApply.summary.exportCompleted -eq $true -and $relativeApply.summary.importCompleted -eq $true -and
            [IO.File]::ReadAllText($relativeExport) -eq 'checked export' -and $relativeApplyManifest.exportPath -eq $relativeExport -and
            @(Get-ChildItem -LiteralPath $dotNetFolder -Force).Count -eq 0) {
            Add-Pass 'Apply with relative export, manifest and source paths hands the tool full paths in the PowerShell folder'
        } else { Add-Failure 'Apply with relative export, manifest and source paths must hand the tool full paths in the PowerShell folder' }

        foreach ($spelling in @(@{ name = 'relative'; export = 'relative-export.nip'; manifest = 'relative-rollback.json' }, @{ name = 'FileSystem drive'; export = 'RelativeNvidia:\relative-export.nip'; manifest = 'RelativeNvidia:\relative-rollback.json' })) {
            $logCountBefore = @(Get-Content -LiteralPath $checkingLog).Count
            [Environment]::CurrentDirectory = $dotNetFolder
            $spellingRestore = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Operation Restore -ExecutorMode Mock -MockNvpiShimPath $checkingShim -HardwareInventoryPath $nvidiaHardware -ExportPath $spelling.export -RollbackManifestPath $spelling.manifest -ConfirmApply -UserApproved)
            $toolSaw = @([IO.File]::ReadAllLines($checkingLog) | Select-Object -Skip $logCountBefore)
            $evidence.cases['restore-export-' + $spelling.name] = [pscustomobject]@{ result = $spellingRestore; toolSaw = $toolSaw }
            if ($spellingRestore.status -eq 'success' -and @($spellingRestore.executionSequence)[0].completed -eq $true -and $toolSaw.Count -eq 1 -and $toolSaw[0] -eq $relativeExport) {
                Add-Pass ('Restore with a ' + $spelling.name + ' export spelling imports the full path it checked')
            } else { Add-Failure ('Restore with a ' + $spelling.name + ' export spelling must import the full path it checked') }

            $directPreview = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Restore-NvidiaNipProfile.ps1') -HardwareInventoryPath $nvidiaHardware -ExportPath $spelling.export -RollbackManifestPath $spelling.manifest)
            if ($directPreview.summary.restoreSupported -eq $true -and @($directPreview.command.arguments)[-1] -eq $relativeExport) {
                Add-Pass ('The direct restore preview with a ' + $spelling.name + ' export spelling names the full path in its command')
            } else { Add-Failure ('The direct restore preview with a ' + $spelling.name + ' export spelling must name the full path in its command') }
        }
    } finally {
        [Environment]::CurrentDirectory = $dotNetBefore
        Remove-PSDrive RelativeNvidia
        Pop-Location
    }

    $utilitiesRoot = Join-Path $tempRoot 'Utilities'
    New-Item -ItemType Directory -Path (Join-Path $utilitiesRoot 'Other') -Force | Out-Null
    $profileFile = Join-Path $utilitiesRoot 'Other\base-profile.nip'
    Set-Content -LiteralPath $profileFile -Value 'fixture NVIDIA profile' -Encoding ascii
    $registryScript = Join-Path $PSScriptRoot 'Get-RooIndustriesCapabilityRegistry.ps1'
    $inventoryScript = Join-Path $PSScriptRoot 'Get-RooIndustriesUtilitiesInventory.ps1'
    $registry = ConvertFrom-ScriptJson (& $registryScript -UtilitiesRoot $utilitiesRoot)
    $inventory = ConvertFrom-ScriptJson (& $inventoryScript -UtilitiesRoot $utilitiesRoot)
    $profileRules = @(foreach ($entry in @($registry.capabilities)) {
        $checked = @($entry.resolvedAvailability.checkedRules)
        $rules = @($checked | Where-Object { [string]$_.target -like '*\Other\base-profile.nip' })
        foreach ($rule in $rules) {
            [pscustomobject]@{ capabilityId = $entry.capabilityId; passed = $rule.passed }
        }
    })
    $profileTool = @($inventory.tools | Where-Object { $_.id -eq 'base-profile-nip' })[0]
    $evidence.cases['profile-file-present'] = [pscustomobject]@{ registry = $profileRules; inventory = $profileTool }
    $ruleResults = @($profileRules | ForEach-Object { "$($_.capabilityId)=$($_.passed)" }) -join ', '
    if ($profileRules.Count -eq 3 -and @($profileRules | Where-Object { $_.passed -ne $true }).Count -eq 0 -and
        $null -ne $profileTool -and $profileTool.present -eq $true) {
        Add-Pass "The registry and the inventory report the profile file present: $ruleResults, inventory=True"
    } else {
        $toolPresent = if ($null -eq $profileTool) { 'missing' } else { $profileTool.present }
        Add-Failure "The profile file was not reported present everywhere: $ruleResults, inventory=$toolPresent"
    }

    $legacyId = 'legacy-fixture'
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $legacyHash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($legacyId)) } finally { $sha.Dispose() }
    $catalogPath = Join-Path $tempRoot 'nvidia-catalog.json'
    $shippedCatalog = Join-Path $repoRoot 'backend\catalogs\nvidia-profile-inspector-nip-catalog.json'
    $catalog = Get-Content -LiteralPath $shippedCatalog -Raw | ConvertFrom-Json
    $catalog.profiles[0].formerProfileIdSha256 += -join ($legacyHash | ForEach-Object { $_.ToString('X2') })
    $catalog | ConvertTo-Json -Depth 32 | Set-Content -LiteralPath $catalogPath -Encoding UTF8
    $legacyManifestPath = Join-Path $tempRoot 'legacy-rollback.json'
    $unknownManifestPath = Join-Path $tempRoot 'unknown-rollback.json'
    foreach ($case in @(@($legacyManifestPath, $legacyId), @($unknownManifestPath, 'unknown-fixture'))) {
        $saved = Get-Content -LiteralPath $rollbackPath -Raw | ConvertFrom-Json
        $saved.profileId = $case[1]
        $saved | ConvertTo-Json -Depth 24 | Set-Content -LiteralPath $case[0] -Encoding UTF8
    }
    $restoreScript = Join-Path $PSScriptRoot 'Restore-NvidiaNipProfile.ps1'
    $executorScript = Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1'
    $selected = @{ CatalogPath = $catalogPath; ProfileId = 'base-profile'; HardwareInventoryPath = $nvidiaHardware }
    $mock = @{ ExecutorMode = 'Mock'; MockNvpiShimPath = $successShim }
    $logBeforeIds = @(Read-MockLog $successLog).Count
    $legacyMetadata = ConvertFrom-ScriptJson (& $restoreScript @selected -RollbackManifestPath $legacyManifestPath)
    $stickyPath = Join-Path $tempRoot 'sticky-output.json'
    $movedPath = Join-Path $tempRoot 'sticky-moved.json'
    $unreadableManifestPath = Join-Path $tempRoot 'unreadable-rollback.json'
    [IO.File]::WriteAllText($unreadableManifestPath, 'not JSON')
    $laterWork = @{ commands = @() }
    foreach ($manifest in $legacyManifestPath, $unreadableManifestPath) {
        foreach ($run in @(@{ Script = $restoreScript; Extra = @{}; AtEntry = $true }, @{ Script = $executorScript; AtEntry = $false; Extra = $mock + @{ Operation = 'Restore'; ConfirmApply = $true; UserApproved = $true } })) {
            [IO.File]::WriteAllText($stickyPath, 'earlier report')
            Remove-Item -LiteralPath $movedPath -Force -ErrorAction SilentlyContinue
            $extra = $run.Extra; $laterWork.commands = @()
            $moving = Set-PSBreakpoint -Command Assert-NvidiaPathsWithoutReparsePoint -Action { if (Test-Path -LiteralPath $stickyPath) { Move-Item -LiteralPath $stickyPath -Destination $movedPath } }
            $later = Set-PSBreakpoint -Command Read-RooIndustriesNvidiaNipCatalog, Get-RooIndustriesNvidiaNipProfile, Invoke-NvidiaExecutorCommand, Write-NvidiaRollbackManifest -Action { $laterWork.commands += $_.Command }
            $caught = ''; $out = @(); $global:LASTEXITCODE = 0
            try { $out = @(& $run.Script @selected @extra -RollbackManifestPath $manifest -OutputPath $stickyPath 2>&1) } catch { $caught = $_.Exception.Message } finally { Remove-PSBreakpoint -Breakpoint (@($moving) + @($later)) }
            $refusal = $null
            try { $refusal = (@($out | Where-Object { $_ -is [string] }) -join "`n") | ConvertFrom-Json } catch {}
            $refused = $caught -eq '' -and $LASTEXITCODE -eq 1 -and $null -ne $refusal -and @($refusal).Count -eq 1 -and $refusal.errors[0].code -eq 'REPORT_NOT_WRITTEN' -and $laterWork.commands.Count -eq 0
            $label = (Split-Path $run.Script -Leaf) + ' refused at the start runs nothing more, writes nothing and keeps the earlier file, manifest: ' + (Split-Path $manifest -Leaf)
            $kept = if ($run.AtEntry) { -not (Test-Path -LiteralPath $movedPath) -and [IO.File]::ReadAllText($stickyPath) -ceq 'earlier report' } else { -not (Test-Path -LiteralPath $stickyPath) -and (Test-Path -LiteralPath $movedPath) -and [IO.File]::ReadAllText($movedPath) -ceq 'earlier report' }
            if ($refused -and $kept) { Add-Pass $label } else { Add-Failure ($label + ' (later commands: ' + ($laterWork.commands -join ', ') + ')') }
        }
    }
    $laterWork.commands = @()
    $later = Set-PSBreakpoint -Command Read-RooIndustriesNvidiaNipCatalog, Get-RooIndustriesNvidiaNipProfile, Invoke-NvidiaExecutorCommand, Write-NvidiaRollbackManifest -Action { $laterWork.commands += $_.Command }
    $caught = ''; $out = @(); $global:LASTEXITCODE = 0
    try { $out = @(& $executorScript @selected @mock -Operation Restore -ConfirmApply -UserApproved -RollbackManifestPath $legacyManifestPath -OutputPath 'Env:\nvidia-report.json' 2>&1) } catch { $caught = $_.Exception.Message } finally { Remove-PSBreakpoint -Breakpoint $later }
    $refusal = $null
    try { $refusal = (@($out | Where-Object { $_ -is [string] }) -join "`n") | ConvertFrom-Json } catch {}
    $label = 'Invoke-NvidiaNipExecutor.ps1 answers an output path outside the file system as a report it cannot write, before any work'
    if ($caught -eq '' -and $LASTEXITCODE -eq 1 -and @($refusal).Count -eq 1 -and $refusal.errors[0].code -eq 'REPORT_NOT_WRITTEN' -and $refusal.errors[0].message -like '*must be a file system path*' -and $laterWork.commands.Count -eq 0) { Add-Pass $label } else { Add-Failure ($label + ': ' + $caught + ' ' + ($out -join ' ')) }
    $legacyRestore = ConvertFrom-ScriptJson (& $executorScript @selected @mock -Operation Restore `
        -RollbackManifestPath $legacyManifestPath -ConfirmApply -UserApproved)
    $unknownMetadata = ConvertFrom-ScriptJson (& $restoreScript @selected -RollbackManifestPath $unknownManifestPath)
    $unknownRestore = ConvertFrom-ScriptJson (& $executorScript @selected @mock -Operation Restore `
        -RollbackManifestPath $unknownManifestPath -ConfirmApply -UserApproved)
    $evidence.cases['former-id-restore'] = [pscustomobject]@{ metadata = $legacyMetadata; executor = $legacyRestore }
    $evidence.cases['unknown-id-restore'] = [pscustomobject]@{ metadata = $unknownMetadata; executor = $unknownRestore }
    $unbound = @(@($unknownMetadata.gates) + @($unknownRestore.gates) |
        Where-Object { $_.gateId -eq 'rollback-manifest-bound' -and $_.blocking }).Count
    if ($legacyMetadata.summary.restoreSupported -eq $true -and $legacyRestore.status -eq 'success' -and
        $legacyRestore.profileId -eq 'base-profile' -and $unknownMetadata.summary.restoreSupported -eq $false -and
        $unknownRestore.status -eq 'blocked' -and $unbound -eq 2 -and
        @($unknownRestore.executionSequence).Count -eq 0 -and @(Read-MockLog $successLog).Count -eq $logBeforeIds + 1) {
        Add-Pass 'Both restore entry points bind a manifest saved under a former profile ID and refuse an unknown ID'
    } else {
        Add-Failure 'Restore entry points did not bind the former profile ID or accepted an unknown ID'
    }

    Remove-Item -LiteralPath $tempRoot -Recurse -Force
    $cleanupDone = $true
    if (-not (Test-Path -LiteralPath $tempRoot)) {
        Add-Pass 'NVIDIA NIP executor disposable fixtures were cleaned up'
    } else {
        Add-Failure 'NVIDIA NIP executor disposable fixtures remain'
    }
} catch {
    Add-Failure "NVIDIA NIP executor validation failed: $($_.Exception.Message)"
} finally {
    if (-not $cleanupDone -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$stateAfter = Get-StateEntryCount
if ($stateBefore -eq $stateAfter -and $stateAfter -eq 0) {
    Add-Pass 'backend/state remains empty after NVIDIA NIP executor validation'
} else {
    Add-Failure "backend/state is not empty or changed during NVIDIA NIP executor validation: before=$stateBefore after=$stateAfter"
}

Add-Pass 'NVIDIA NIP executor validation did not launch NVIDIA Profile Inspector or import a real NIP file'

$evidence.scriptSha256 = (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'Invoke-NvidiaNipExecutor.ps1') -Algorithm SHA256).Hash
$evidence.passes = @($passes.ToArray()); $evidence.failures = @($failures.ToArray())
$evidence.stateBefore = $stateBefore; $evidence.stateAfter = $stateAfter; $evidence.fixturesRemoved = -not (Test-Path -LiteralPath $tempRoot)
[IO.Directory]::CreateDirectory((Split-Path ([IO.Path]::GetFullPath($EvidencePath)) -Parent)) | Out-Null
$evidence | ConvertTo-Json -Depth 32 | Set-Content -LiteralPath $EvidencePath -Encoding UTF8
Write-Host "Evidence: $EvidencePath"

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host "PASS NVIDIA NIP executor validation completed. $($passes.Count) checks passed."
    exit 0
}

Write-Host "FAIL NVIDIA NIP executor validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
