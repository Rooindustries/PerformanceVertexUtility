param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-client-boundary-' + [Guid]::NewGuid().ToString('N'))
$markerKey = 'Software\RooIndustriesClientBoundaryFixture-' + [Guid]::NewGuid().ToString('N')
$unmarked = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-client-unmarked-' + [Guid]::NewGuid().ToString('N'))
$project = Join-Path $root 'tools\validation\ClientBoundary\ClientBoundary.csproj'
$savedEnvironment = Save-RooIndustriesEnvironment 'ROO_INDUSTRIES_TEST_DATA_ROOT', 'ROO_INDUSTRIES_TEST_REGISTRY_ROOT'
$ownedKey = $false
try {
    $ownedKey = New-RooIndustriesOwnedMachineKey $markerKey
    Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -Folders @($fixture, $unmarked)
    New-RooIndustriesFixtureFolder $fixture
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT = Join-Path $fixture 'data'
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT = $markerKey
    $app = Join-Path $fixture 'app'
    $null = New-RooIndustriesTestBackend $root $app $DotNetPath
    $helper = Join-Path $app 'backend\bin\optimizer'
    foreach ($run in @(@{ name = 'app-with-hooks'; build = @('-p:RooIndustriesTestHooks=true'); mode = @() }, @{ name = 'release-app'; build = @('-p:RooIndustriesTestHooks=false'); mode = @('--release-app') })) {
        $output = Join-Path $fixture ('build-' + $run.name)
        $work = Join-Path $fixture ('work-' + $run.name)
        & $DotNetPath build $project --configuration Release -p:GovernorTestHooks=true @($run.build) -p:UseSharedCompilation=false --disable-build-servers -o $output
        if ($LASTEXITCODE -ne 0) { throw ('Client boundary build failed: ' + $run.name) }
        if (-not (Test-Path -LiteralPath $unmarked)) {
            [IO.Directory]::CreateDirectory($unmarked) | Out-Null
            $sentinel = Join-Path $unmarked 'sentinel.txt'
            [IO.File]::WriteAllText($sentinel, 'not a fixture')
            $ErrorActionPreference = 'Continue'
            $answer = (& $DotNetPath (Join-Path $output 'ClientBoundary.dll') $app $unmarked 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
            $exit = $LASTEXITCODE
            $ErrorActionPreference = 'Stop'
            $refused = $exit -ne 0 -and $answer.Contains('The work folder must stay inside a marked test fixture folder') -and [IO.File]::ReadAllText($sentinel) -eq 'not a fixture'
            if (-not $refused) { throw ('ClientBoundary must refuse a work folder outside a marked test fixture folder and delete nothing: ' + $answer) }
            Write-Output 'PASS ClientBoundary refuses a work folder outside a marked test fixture folder and deletes nothing'
        }
        [IO.Directory]::CreateDirectory((Join-Path $work 'backend\bin')) | Out-Null
        Copy-Item -LiteralPath $helper -Destination (Join-Path $work 'backend\bin\optimizer') -Recurse
        & $DotNetPath (Join-Path $output 'ClientBoundary.dll') $app $work @($run.mode)
        if ($LASTEXITCODE -ne 0) { throw "Client cleanup boundary regression failed with exit code $LASTEXITCODE." }
    }
} finally {
    Restore-RooIndustriesEnvironment $savedEnvironment
    if ($ownedKey) { [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey, $false) }
    foreach ($folder in $fixture, $unmarked) { if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force } }
}
