param(
    [string]$Source,
    [Parameter(Mandatory = $true)][string]$Out
)

$ErrorActionPreference = 'Stop'
if (-not $Source) { $Source = Join-Path $PSScriptRoot '../../..' }
. (Join-Path $Source 'backend/scripts/OperationState.Common.ps1')
$script:passed = 0
$script:failed = 0
function Check([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passed++ } else { $script:failed++ }
    Write-Host "$(if ($Condition) { 'PASS' } else { 'FAIL' }) $Message"
}

$real = @{ state = ${function:Get-RooIndustriesOperationState}; decide = ${function:Assert-RooIndustriesSavedFixtures}; publish = ${function:Publish-RooIndustriesOperationBytes} }
function Invoke-Due {
    if ($script:nested) { return }
    $script:step++
    foreach ($name in @($script:due[$script:step])) { if ($name) { & $script:events[$name] } }
}
function Get-RooIndustriesOperationState([string]$Path, [string]$ExpectedSha256 = '') {
    $record = & $real.state $Path $ExpectedSha256
    Invoke-Due
    return $record
}
function Assert-RooIndustriesSavedFixtures([string]$Kind, [string]$Path, $Saved) {
    if (-not $script:nested) { $script:mainRead = $true }
    Invoke-Due
    & $real.decide $Kind $Path $Saved
    $script:accepted += [string]$Saved.status
    Invoke-Due
}
function Publish-RooIndustriesOperationBytes([string]$Full, [string]$Source, [byte[]]$Bytes) {
    $published = & $real.publish $Full $Source $Bytes
    Invoke-Due
    return $published
}

$refusals = @('This build of the app does not accept test fixtures.', 'A saved file that names test fixture storage must stay in a test fixture folder.')
$ordinary = '{"schemaVersion":1,"kind":"bulk-uninstall-journal","status":"reviewed","plan":{"queueId":"orders","fixtureRoot":"","entries":[]},"entries":[]}'
$fixture = (@{ schemaVersion = 1; kind = 'bulk-uninstall-journal'; status = 'superseded'; plan = @{ queueId = 'orders'; fixtureRoot = (Join-Path $Out 'fixture'); entries = @() }; entries = @() } | ConvertTo-Json -Depth 4 -Compress)
$written = [pscustomobject]@{ schemaVersion = 1; kind = 'bulk-uninstall-journal'; status = 'written'; plan = [pscustomobject]@{ queueId = 'orders'; fixtureRoot = ''; entries = @() }; entries = @() }
$script:events = @{
    recover = {
        $script:nested = $true
        try { $null = Read-RooIndustriesOperationJson $script:final -Kind bulk-journal } catch { $null = $_ }
        finally { $script:nested = $false }
    }
    replace = {
        $script:replacedFirst = -not $script:mainRead -and -not [IO.File]::Exists($script:final)
        [IO.File]::WriteAllText($script:candidate, $fixture)
        [IO.File]::SetLastWriteTimeUtc($script:candidate, [DateTime]::UtcNow.AddMinutes(-1))
    }
    write = { Write-RooIndustriesOperationJson $written $script:final }
}
function Get-Orderings([object[]]$Names) {
    if ($Names.Count -le 1) { return , @($Names) }
    foreach ($name in $Names) { foreach ($rest in (Get-Orderings @($Names | Where-Object { $_ -ne $name }))) { , (@($name) + @($rest)) } }
}
$orders = New-Object System.Collections.Generic.List[object]
$places = @($null) + 0..4
foreach ($recover in $places) { foreach ($replace in $places) { foreach ($write in $places) {
    $at = @{ recover = $recover; replace = $replace; write = $write }
    $steps = @($at.Values | Where-Object { $null -ne $_ } | Sort-Object -Unique)
    $choices = @(, @())
    foreach ($step in $steps) {
        $here = @($at.Keys | Where-Object { $at[$_] -eq $step } | Sort-Object)
        $choices = @(foreach ($choice in $choices) { foreach ($ordering in (Get-Orderings $here)) { , (@($choice) + @(foreach ($name in $ordering) { , @($step, $name) })) } })
    }
    foreach ($choice in $choices) { $orders.Add($choice) }
} } }

$root = Join-Path $Out 'reader-orders'
try {
    $index = 0
    foreach ($order in $orders) {
        $index++
        $directory = Join-Path $root ([string]$index)
        [IO.Directory]::CreateDirectory($directory) | Out-Null
        $script:final = Join-Path $directory 'journal.json'
        $script:candidate = New-RooIndustriesTemporaryPath $script:final
        [IO.File]::WriteAllText($script:candidate, $ordinary)
        [IO.File]::SetLastWriteTimeUtc($script:candidate, [DateTime]::UtcNow.AddMinutes(-1))
        $script:due = @{}; $script:step = 0; $script:nested = $false; $script:accepted = @(); $script:mainRead = $false; $script:replacedFirst = $false
        $label = @(foreach ($event in $order) { $event[1] + '@' + $event[0] }) -join ' then '
        if (-not $label) { $label = 'no other reader or writer' }
        foreach ($event in $order) {
            if ($event[0] -eq 0) { & $script:events[$event[1]] } else { $script:due[$event[0]] = @($script:due[$event[0]]) + $event[1] }
        }
        $outcome = $null; $failure = ''
        try { $outcome = (Read-RooIndustriesOperationJson $script:final -Kind bulk-journal).data.status } catch { $failure = $_.Exception.Message }
        $saved = if ([IO.File]::Exists($script:final)) { ([IO.File]::ReadAllText($script:final) | ConvertFrom-Json).status } else { $null }
        $held = if ($outcome) { $outcome -in $script:accepted -and $outcome -cne 'superseded' } else { $failure -in $refusals -and $script:replacedFirst -and $null -eq $saved }
        Check ($held -and $saved -cne 'superseded') ("The reader returns and publishes only bytes it decided ($label): got " + $(if ($outcome) { $outcome } else { $failure }) + ', saved ' + $(if ($saved) { $saved } else { 'nothing' }))
    }
} finally {
    if ([IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force }
}
Write-Host ("Reader orders: {0} passed, {1} failed." -f $script:passed, $script:failed)
if ($script:failed) { exit 1 }
