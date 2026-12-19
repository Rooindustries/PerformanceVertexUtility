param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[ValidateSet('all','control-helper','restart','hibernation','cleanup-temp-root','data-folder-schtasks','leftover-temp','data-root-profile','registry-hook','test-modules','firmware-provider','firmware-extractor','host-script','host-watcher','session-host-watcher','app-host','app-script','app-live-script','app-script-constrained','app-host-constrained')][string]$Scenario='all',[switch]$Release)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
try {
$root=(Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if([string]::IsNullOrWhiteSpace($DotNetPath)){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
if($Release){. (Join-Path $root 'tools\validation\Shared\RegistryRedirect.ps1');Assert-RooIndustriesDisposableMachine;$machineKeys=Get-RooIndustriesMachineKeySnapshot}
$mode=if($Release){'release'}else{'dev'}
$properties=@();if($Release){$properties+='-p:RooIndustriesRelease=true'}
$hooks=@();if(-not$Release){$hooks+='-p:GovernorTestHooks=true'}
$core=Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj'
$boundary=Join-Path $root 'tools\validation\ClientBoundary\ClientBoundary.csproj'
$scenarios=if($Scenario -eq 'all'){@('control-helper','restart','hibernation','cleanup-temp-root','data-folder-schtasks','leftover-temp','data-root-profile','firmware-provider','firmware-extractor','host-script','host-watcher','session-host-watcher','app-host','app-script','app-live-script','registry-hook','test-modules','app-script-constrained','app-host-constrained')}else{@($Scenario)}
$work=Join-Path $(if($Release){[IO.Path]::GetPathRoot([Environment]::SystemDirectory)}else{[IO.Path]::GetTempPath()}) ('roo-industries-child-env-run-'+[Guid]::NewGuid().ToString('N'))
if($Release){$adminOnly=New-Object Security.AccessControl.DirectorySecurity;$adminOnly.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)');[IO.Directory]::CreateDirectory($work,$adminOnly)|Out-Null}
else{[IO.Directory]::CreateDirectory($work)|Out-Null}
$failed=@()
function Core([string]$Name,[string]$Folder='',[string[]]$Build=@()){
    $arguments=@('--child-env',$Name,$mode)+@($Folder|Where-Object {$_})
    if(-not$Release){& $DotNetPath run --project $core --configuration Release @properties @hooks @Build -- @arguments;return}
    $runner=Join-Path $work $(if($Build.Count){'core-hooks'}else{'core'})
    if(-not(Test-Path $runner)){& $DotNetPath publish $core -c Release --self-contained false -o $runner @properties @Build|Out-Null;if($LASTEXITCODE -ne 0){throw 'Validation runner publish failed.'}}
    & (Join-Path $runner 'OptimizerCore.exe') @arguments
}
function Install([string]$Name){
    $install=Join-Path $work $Name
    [IO.Directory]::CreateDirectory((Join-Path $install 'backend\profiles'))|Out-Null
    Copy-Item -LiteralPath (Join-Path $root 'backend\profiles\protected-processes.json') -Destination (Join-Path $install 'backend\profiles')
    Join-Path $install 'backend\bin\optimizer'
}
function Compile([string]$Source,[string]$Output){
    $compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if(-not(Test-Path -LiteralPath $compiler)){throw "The fixtures need the Windows .NET Framework C# compiler: $compiler"}
    & $compiler /nologo /target:exe /platform:x64 ('/out:'+$Output) (Join-Path $root ('tools\validation\fixtures\'+$Source))
    if($LASTEXITCODE -ne 0){throw "Could not compile $Source"}
}
Push-Location -LiteralPath $root
try {
    foreach($name in $scenarios){
        Write-Output ('=== '+$name+' ('+$mode+')')
        switch -Wildcard ($name){
            'app-script-constrained' {& $DotNetPath run --project $boundary --configuration Release @properties '-p:RooIndustriesTestHooks=true' -- $root '--child-environment' $name $mode $work; break}
            'app-*' {& $DotNetPath run --project $boundary --configuration Release @properties -- $root '--child-environment' $name $mode $work}
            'firmware-*' {
                $fixture=Join-Path $work 'firmware';[IO.Directory]::CreateDirectory($fixture)|Out-Null
                if(-not(Test-Path (Join-Path $fixture 'SCEWIN64.exe'))){
                    Compile 'FirmwareHelperFixture.cs' (Join-Path $fixture 'SCEWIN64.exe')
                    Compile 'EnvironmentReporter.cs' (Join-Path $fixture 'EnvironmentReporter.exe')
                    [IO.File]::WriteAllText((Join-Path $fixture 'fixture-authority.txt'),'roo-industries-firmware-cli-fixture/v1')
                }
                Core $name $fixture
            }
            'host-*' {
                $binaries=Install ('host-'+$mode)
                if(-not(Test-Path $binaries)){& $DotNetPath publish (Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -o $binaries @properties @hooks|Out-Null;if($LASTEXITCODE -ne 0){throw 'Optimizer host publish failed.'}}
                Core $name $binaries
            }
            'session-host-watcher' {
                $binaries=Install ('session-host-'+$mode)
                if(-not(Test-Path $binaries)){& $DotNetPath publish (Join-Path $root 'backend\native\Optimizer.SessionHost\Optimizer.SessionHost.csproj') -c Release -o $binaries @properties @hooks|Out-Null;if($LASTEXITCODE -ne 0){throw 'Session host publish failed.'}}
                Core $name $binaries
            }
            {$_ -in 'registry-hook','test-modules'} {Core $name -Build '-p:RooIndustriesTestHooks=true'}
            default {Core $name}
        }
        if($LASTEXITCODE -ne 0){$failed+=$name;Write-Output ('FAILED '+$name+' (exit '+$LASTEXITCODE+')')}
    }
} finally {
    Pop-Location;Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    if($Release){
        $rows=@(Remove-RooIndustriesRecordedAbsentNames $machineKeys $work @{'SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots key'=$null})
        foreach($row in $rows){Write-Output ($(if($row.Passed){'PASS '}else{'FAIL '})+$row.Row)}
        $keyRows=@(Compare-RooIndustriesMachineKeySnapshot $machineKeys (Get-RooIndustriesMachineKeySnapshot))
        foreach($row in $keyRows){Write-Output ('FAIL The machine keys changed: '+$row)}
        if($keyRows.Count -or @($rows|Where-Object {-not $_.Passed}).Count){$failed+='machine-keys'}
    }
}
if($failed.Count -gt 0){throw ('Child-environment scenarios failed: '+($failed -join ', '))}
Write-Output ('Child-environment scenarios passed in '+$mode+' mode: '+($scenarios -join ', '))
} catch {$governorRootsFailure=$_} finally {
    $governorRootsCleanupProblems=Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
