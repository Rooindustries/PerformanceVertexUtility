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

$root = Join-Path $Out 'reader-orders'
$engine = Join-Path $root 'backend/scripts'
New-Item -ItemType Directory -Path $engine -Force | Out-Null
Copy-Item -Path (Join-Path $Source 'backend/scripts/*.ps1') -Destination $engine
@'
param([string[]]$AppId, [switch]$Quiet, [switch]$IncludeAllAppxUsers, [string]$InventoryPath, [string]$FixtureRoot, [switch]$AllowFixtureExecution, [string]$OutputPath)
$global:OrderState.acted += , (@($AppId) -join ',')
'{"status":"preview"}'
'@ | Set-Content -LiteralPath (Join-Path $engine 'New-BulkUninstallPlan.ps1')
@'

$global:OrderDecide = ${function:Assert-RooIndustriesSavedFixtures}
function Assert-RooIndustriesSavedFixtures([string]$Kind, [string]$Path, $Saved) {
    $text = $global:OrderState.text
    Invoke-OrderStep
    & $global:OrderDecide $Kind $Path $Saved
    $global:OrderState.accepted += , $text
    Invoke-OrderStep
}
'@ | Add-Content -LiteralPath (Join-Path $engine 'BrandCompatibility.Common.ps1')
. (Join-Path $Source 'backend/scripts/OperationState.Common.ps1')

function global:Invoke-OrderStep {
    $state = $global:OrderState
    if (-not $state.armed -or $state.busy) { return }
    $state.step++
    foreach ($name in @($state.due[$state.step])) {
        if (-not $name) { continue }
        $state.busy = $true
        try { & $state.events[$name] } finally { $state.busy = $false }
    }
}
function global:Get-ChildItem { Invoke-OrderStep; Microsoft.PowerShell.Management\Get-ChildItem @args }
function global:Start-Sleep { Invoke-OrderStep; Microsoft.PowerShell.Utility\Start-Sleep @args }
function global:ConvertFrom-Json {
    param([Parameter(ValueFromPipeline = $true)][string]$InputObject)
    process {
        if (-not $global:OrderState.busy) { $global:OrderState.text = $InputObject }
        Invoke-OrderStep
        $InputObject | Microsoft.PowerShell.Utility\ConvertFrom-Json
    }
}

$refusal = 'This build of the app does not accept test fixtures.'
$scratch = Join-Path $root 'versions'
New-Item -ItemType Directory -Path $scratch -Force | Out-Null
$versions = [ordered]@{}
foreach ($version in @(
    @{ name = 'old'; value = [pscustomobject]@{ schemaVersion = 1; appIds = @('old') } },
    @{ name = 'new'; value = [pscustomobject]@{ schemaVersion = 1; appIds = @('new') } },
    @{ name = 'fixture'; value = [pscustomobject]@{ schemaVersion = 1; appIds = @('fixture'); inventoryPath = 'fixture-inventory.json' } })) {
    $path = Join-Path $scratch ($version.name + '.json')
    Write-RooIndustriesOperationJson $version.value $path
    $versions[$version.name] = [pscustomobject]@{ value = $version.value; text = [IO.File]::ReadAllText($path).TrimStart([char]0xfeff) }
}
function Get-VersionName([string]$Text) { @($versions.Keys | Where-Object { $versions[$_].text -ceq $Text })[0] }

$global:OrderState = @{ armed = $false; busy = $false }
$global:OrderState.events = @{
    'save-new' = { Write-RooIndustriesOperationJson $versions['new'].value $global:OrderState.final }
    'save-fixture' = { Write-RooIndustriesOperationJson $versions['fixture'].value $global:OrderState.final }
}

function Invoke-Order([string]$Start, [object[]]$Order, [string]$Directory) {
    [IO.Directory]::CreateDirectory($Directory) | Out-Null
    $final = Join-Path $Directory 'request.json'
    $target = if ($Start -eq 'live') { $final } else { New-RooIndustriesTemporaryPath $final }
    [IO.File]::WriteAllText($target, $versions['old'].text)
    if ($Start -ne 'live') { [IO.File]::SetLastWriteTimeUtc($target, [DateTime]::UtcNow.AddMinutes(-1)) }
    $state = $global:OrderState
    $state.final = $final; $state.step = 0; $state.due = @{}; $state.acted = @(); $state.accepted = @(); $state.text = $null
    foreach ($event in @($Order)) {
        if ($event[0] -eq 0) { & $state.events[$event[1]] } else { $state.due[$event[0]] = @($state.due[$event[0]]) + $event[1] }
    }
    $state.armed = $true
    try { $output = (& (Join-Path $engine 'Invoke-OptimizerRequest.ps1') -Feature BulkUninstall -Action Preview -RequestPath $final 2>&1 | Out-String) }
    catch { $output = [string]$_ }
    finally { $state.armed = $false }
    return [pscustomobject]@{ steps = $state.step; output = $output; acted = @($state.acted); accepted = @($state.accepted | ForEach-Object { Get-VersionName $_ }); decidedText = @($state.accepted)[-1] }
}

function Get-Orderings([object[]]$Names) {
    if ($Names.Count -le 1) { return , @($Names) }
    foreach ($name in $Names) { foreach ($rest in (Get-Orderings @($Names | Where-Object { $_ -ne $name }))) { , (@($name) + @($rest)) } }
}

try {
    $index = 0
    foreach ($start in 'live', 'interrupted') {
        $index++
        $quiet = Invoke-Order $start @() (Join-Path $root ([string]$index))
        $places = @($null) + 0..($quiet.steps + 1)
        $orders = New-Object System.Collections.Generic.List[object]
        foreach ($new in $places) { foreach ($fixture in $places) {
            $at = @{ 'save-new' = $new; 'save-fixture' = $fixture }
            $choices = @(, @())
            foreach ($step in @($at.Values | Where-Object { $null -ne $_ } | Sort-Object -Unique)) {
                $here = @($at.Keys | Where-Object { $at[$_] -eq $step } | Sort-Object)
                $choices = @(foreach ($choice in $choices) { foreach ($ordering in (Get-Orderings $here)) { , (@($choice) + @(foreach ($name in $ordering) { , @($step, $name) })) } })
            }
            foreach ($choice in $choices) { $orders.Add($choice) }
        } }
        foreach ($order in $orders) {
            $index++
            $run = Invoke-Order $start $order (Join-Path $root ([string]$index))
            $label = $start + ' save, ' + $(if (@($order).Count) { (@(foreach ($event in $order) { $event[1] + '@' + $event[0] }) -join ' then ') } else { 'no concurrent save' })
            $refused = $run.output.Contains($refusal)
            $decided = if ($run.decidedText) { Get-VersionName $run.decidedText } else { $null }
            $held = if ($refused) {
                $run.acted.Count -eq 0 -and $run.accepted.Count -eq 0
            } else {
                $run.acted.Count -eq 1 -and $null -ne $decided -and $decided -ne 'fixture' -and $run.acted[0] -ceq (@($versions[$decided].value.appIds) -join ',')
            }
            Check $held ("A fixture request never takes effect and the request script acts only on the bytes it decided ($label): acted " + $(if ($run.acted.Count) { $run.acted -join ' and ' } else { 'on nothing' }) + ', decided ' + $(if ($decided) { $decided } else { 'nothing' }) + $(if ($refused) { ', refused' } else { '' }))
        }
    }
} finally {
    $global:OrderState.armed = $false
    if ([IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force }
}
Write-Host ("Reader orders: {0} passed, {1} failed." -f $script:passed, $script:failed)
if ($script:failed) { exit 1 }
