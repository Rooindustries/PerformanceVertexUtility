param(
    [string]$Source,
    [Parameter(Mandatory = $true)][string]$Out
)

$ErrorActionPreference = 'Stop'
if (-not $Source) { $Source = Join-Path $PSScriptRoot '../../..' }
$script:passed = 0
$script:failed = 0
function Check([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passed++ } else { $script:failed++ }
    Write-Host "$(if ($Condition) { 'PASS' } else { 'FAIL' }) $Message"
}

$common = Join-Path $Source 'backend/scripts/OperationState.Common.ps1'
. $common
$root = Join-Path $Out 'report-orders'
New-Item -ItemType Directory -Path $root -Force | Out-Null
$operation = Join-Path $root 'operation.ps1'
@'
param([string]$Common, [string]$Path)
$ErrorActionPreference = 'Stop'
. $Common
$global:OrderOpen = ${function:Open-RooIndustriesReportPath}
function Open-RooIndustriesReportPath([string]$Path, [switch]$ForWrite) {
    if ($ForWrite) { Invoke-OrderStep }
    $stream = & $global:OrderOpen $Path -ForWrite:$ForWrite
    Invoke-OrderStep
    return $stream
}
try {
    Assert-RooIndustriesReportPath $Path
    Write-RooIndustriesReport ([pscustomobject]@{ result = 'operation' }) $Path
} catch {
    Write-RooIndustriesReport ([pscustomobject]@{ result = 'failure'; message = $_.Exception.Message }) $Path
}
'@ | Set-Content -LiteralPath $operation

function global:Invoke-OrderStep {
    $state = $global:OrderState
    if (-not $state.armed -or $state.busy) { return }
    $state.step++
    foreach ($name in @($state.due[$state.step])) {
        if (-not $name) { continue }
        $state.busy = $true
        try { & $state.events[$name]; $state.applied += , $name } catch { $state.blocked += , $name } finally { $state.busy = $false }
    }
}
function global:New-Object { Invoke-OrderStep; Microsoft.PowerShell.Utility\New-Object @args }

$utf8 = [Text.UTF8Encoding]::new($false)
$otherBytes = $utf8.GetBytes('{"saved":"another program''s file"}')
$path = Join-Path $root 'report.json'
$staging = Join-Path $root 'staging.json'
Write-RooIndustriesReport ([pscustomobject]@{ result = 'earlier report' }) $staging | Out-Null
$reportBytes = [IO.File]::ReadAllBytes($staging)
[IO.File]::Delete($staging)
function Set-Swapped([byte[]]$Bytes) {
    [IO.File]::WriteAllBytes($staging, $Bytes)
    if ([IO.File]::Exists($path)) { [IO.File]::Replace($staging, $path, $null) } else { [IO.File]::Move($staging, $path) }
}
$events = @{
    'write-other' = { [IO.File]::WriteAllBytes($path, $otherBytes) }
    'swap-other' = { Set-Swapped $otherBytes }
    'swap-report' = { Set-Swapped $reportBytes }
    'delete' = { [IO.File]::Delete($path) }
}
$after = @{ 'write-other' = $otherBytes; 'swap-other' = $otherBytes; 'swap-report' = $reportBytes; 'delete' = $null }
$starts = [ordered]@{ 'absent' = $null; 'report' = $reportBytes; 'other' = $otherBytes }
$marker = $utf8.GetBytes($script:RooIndustriesReportMarker)

function Get-Text([byte[]]$Bytes) { if ($null -eq $Bytes) { '<absent>' } else { [Convert]::ToBase64String($Bytes) } }
function Invoke-Order([string]$Start, [object[]]$Order) {
    foreach ($file in $path, $staging) { if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) } }
    if ($null -ne $starts[$Start]) { [IO.File]::WriteAllBytes($path, $starts[$Start]) }
    $due = @{}
    foreach ($event in $Order) { $due[$event[0]] = @($due[$event[0]]) + @($event[1]) }
    $global:OrderState = [pscustomobject]@{ armed = $true; busy = $false; step = 0; due = $due; events = $events; applied = @(); blocked = @() }
    try { $output = (& $operation $common $path 2>&1 | Out-String) } finally { $global:OrderState.armed = $false }
    [pscustomobject]@{
        output = $output
        steps = $global:OrderState.step
        applied = @($global:OrderState.applied)
        final = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllBytes($path) } else { $null }
    }
}

function Test-Report([byte[]]$Bytes) {
    return $null -ne $Bytes -and $Bytes.Length -ge $marker.Length -and (Get-Text ([byte[]]$Bytes[0..($marker.Length - 1)])) -ceq (Get-Text $marker)
}
function Test-Ours([byte[]]$Bytes) {
    if (-not (Test-Report $Bytes)) { return $false }
    $result = try { ($utf8.GetString($Bytes) | ConvertFrom-Json).result } catch { $null }
    return $result -in @('operation', 'failure')
}

try {
    foreach ($start in $starts.Keys) {
        $places = 1..((Invoke-Order $start @()).steps + 1)
        $orders = New-Object System.Collections.Generic.List[object]
        $orders.Add(@())
        foreach ($first in $places) {
            foreach ($a in $events.Keys) {
                $orders.Add(@(, @($first, $a)))
                foreach ($second in @($places | Where-Object { $_ -ge $first })) {
                    foreach ($b in $events.Keys) { $orders.Add(@(@($first, $a), @($second, $b))) }
                }
            }
        }
        foreach ($order in $orders) {
            $run = Invoke-Order $start $order
            $external = $starts[$start]
            foreach ($name in $run.applied) { $external = $after[$name] }
            $otherKept = $null -eq $external -or (Test-Report $external) -or (Get-Text $run.final) -ceq (Get-Text $external)
            $only = (Get-Text $run.final) -ceq (Get-Text $external) -or (Test-Ours $run.final)
            $label = $start + ' at the report path, ' + $(if (@($order).Count) { (@(foreach ($event in $order) { $event[1] + '@' + $event[0] }) -join ' then ') } else { 'nothing else changes it' })
            Check ($otherKept -and $only) ("A file that isn't a report is never replaced, and the report path ends with the other program's bytes or this operation's report ($label)")
        }
    }
} finally {
    if ([IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force }
}
Write-Host ("Report writer orders: {0} passed, {1} failed." -f $script:passed, $script:failed)
if ($script:failed) { exit 1 }
