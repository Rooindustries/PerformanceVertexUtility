$ErrorActionPreference = 'Stop'

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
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

function Test-JsonFile {
    param([string]$Path)
    try {
        Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json | Out-Null
        Add-Pass "JSON parsed: $((Resolve-Path -LiteralPath $Path).Path.Substring($repoRoot.Path.Length + 1))"
    } catch {
        Add-Failure "JSON parse failed: $Path :: $($_.Exception.Message)"
    }
}

$jsonRoots = @(
    (Join-Path $repoRoot 'modules'),
    (Join-Path $repoRoot 'backend\contracts'),
    (Join-Path $repoRoot 'backend\samples'),
    (Join-Path $repoRoot 'backend\profiles'),
    (Join-Path $repoRoot 'backend\uninstall'),
    (Join-Path $repoRoot 'backend\catalogs'),
    (Join-Path $repoRoot 'backend\capabilities')
)

foreach ($root in $jsonRoots) {
    if (Test-Path -LiteralPath $root) {
        foreach ($file in Get-ChildItem -LiteralPath $root -Filter '*.json' -Recurse -File) {
            Test-JsonFile $file.FullName
        }
    }
}

try {
    $processInventory = & (Join-Path $PSScriptRoot 'Get-ProcessInventory.ps1') | ConvertFrom-Json
    if ($processInventory.productName -eq 'Roo Industries Optimization Suite' -and $processInventory.summary.processCount -gt 0) {
        Add-Pass "Read-only process inventory returned $($processInventory.summary.processCount) processes"
    } else {
        Add-Failure "Read-only process inventory returned an unexpected shape"
    }
} catch {
    Add-Failure "Read-only process inventory failed: $($_.Exception.Message)"
}

try {
    $appInventory = & (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1') | ConvertFrom-Json
    if ($appInventory.productName -eq 'Roo Industries Optimization Suite' -and $null -ne $appInventory.summary.appCount) {
        Add-Pass "Read-only installed app inventory returned $($appInventory.summary.appCount) apps"
    } else {
        Add-Failure "Read-only installed app inventory returned an unexpected shape"
    }
} catch {
    Add-Failure "Read-only installed app inventory failed: $($_.Exception.Message)"
}

try {
    $driverSummary = & (Join-Path $PSScriptRoot 'Get-DriverHardwareSummary.ps1') | ConvertFrom-Json
    if ($driverSummary.productName -eq 'Roo Industries Optimization Suite' -and $null -ne $driverSummary.machine) {
        Add-Pass "Read-only driver and hardware summary returned machine metadata"
    } else {
        Add-Failure "Read-only driver and hardware summary returned an unexpected shape"
    }
    $rawDates = @(@($driverSummary.gpus | ForEach-Object { $_.driverDate }) + @($driverSummary.installedDrivers | ForEach-Object { $_.date }) | Where-Object { $null -ne $_ -and [string]$_ -notmatch '^\d{4}-\d{2}-\d{2}$' })
    if ($rawDates.Count -eq 0) {
        Add-Pass "Driver dates in the hardware summary are yyyy-MM-dd"
    } else {
        Add-Failure "Driver dates in the hardware summary are not yyyy-MM-dd: $(($rawDates | Select-Object -Unique -First 3) -join ', ')"
    }
} catch {
    Add-Failure "Read-only driver and hardware summary failed: $($_.Exception.Message)"
}

Write-Host ""
if ($failures.Count -eq 0) {
    Write-Host "PASS Backend contract validation completed. $($passes.Count) checks passed."
    exit 0
}

Write-Host "FAIL Backend contract validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
