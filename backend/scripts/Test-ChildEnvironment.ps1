param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[ValidateSet('all','control-helper','restart','hibernation','cleanup-temp-root','data-folder-schtasks','leftover-temp','data-root-profile','registry-hook','test-modules','firmware-provider','firmware-extractor','host-script','host-watcher','session-host-watcher','child-launch','app-host','app-script','app-live-script')][string]$Scenario='all',[switch]$Release)
$ErrorActionPreference='Stop'
$root=(Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $root 'tools\scripts\Release.Checks.ps1')
. (Join-Path $root 'backend\scripts\Validation.Common.ps1')
if([string]::IsNullOrWhiteSpace($DotNetPath)){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$mode=if($Release){'release'}else{'dev'}
$properties=@();if($Release){$properties+='-p:RooIndustriesRelease=true'}
$core=Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj'
$boundary=Join-Path $root 'tools\validation\ClientBoundary\ClientBoundary.csproj'
$scenarios=if($Scenario -eq 'all'){@('control-helper','restart','hibernation','cleanup-temp-root','data-folder-schtasks','leftover-temp','data-root-profile','firmware-provider','firmware-extractor','host-script','host-watcher','session-host-watcher','app-host','app-script','app-live-script','registry-hook','test-modules')+@(if($Release){'child-launch'})|Where-Object {-not($Release -and $_ -eq 'app-host')}}else{@($Scenario)}
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-child-env-run-'+[Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($work)|Out-Null
$builds=Join-Path $root ('tools\validation\OptimizerCore\bin\child-env-'+[Guid]::NewGuid().ToString('N'))
$shape=if($Release){@('-r','win-x64','--self-contained','true')}else{@('--self-contained','false')}
$failed=@()
$fixture=$null
function Stage([string]$Name){if(-not $script:fixture){$script:fixture=New-RooIndustriesProtectedFixtureRoot};Join-Path $script:fixture $Name}
function Compile([string]$Source,[string]$Output){
    $compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if(-not(Test-Path -LiteralPath $compiler)){throw "The fixtures need the Windows .NET Framework C# compiler: $compiler"}
    & $compiler /nologo /target:exe /platform:x64 ('/out:'+$Output) (Join-Path $root ('tools\validation\fixtures\'+$Source))
    if($LASTEXITCODE -ne 0){throw "Could not compile $Source"}
}
try {
    foreach($name in $scenarios){
        Write-Output ('=== '+$name+' ('+$mode+')')
        switch -Wildcard ($name){
            'app-*' {& $DotNetPath run --project $boundary --configuration Release @properties -- $root '--child-environment' $name $mode}
            'firmware-*' {
                $fixture=Join-Path $work 'firmware';[IO.Directory]::CreateDirectory($fixture)|Out-Null
                if(-not(Test-Path (Join-Path $fixture 'SCEWIN64.exe'))){
                    Compile 'FirmwareHelperFixture.cs' (Join-Path $fixture 'SCEWIN64.exe')
                    Compile 'EnvironmentReporter.cs' (Join-Path $fixture 'EnvironmentReporter.exe')
                    [IO.File]::WriteAllText((Join-Path $fixture 'fixture-authority.txt'),'roo-industries-firmware-cli-fixture/v1')
                }
                & $DotNetPath run --project $core --configuration Release @properties -- '--child-env' $name $mode $fixture
            }
            'host-*' {
                $binaries=if($Release){Stage 'host\backend\bin\optimizer'}else{Join-Path $builds ('host-'+$mode)}
                if(-not(Test-Path $binaries)){& $DotNetPath publish (Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release @shape -o $binaries @properties|Out-Null;if($LASTEXITCODE -ne 0){throw 'Optimizer host publish failed.'};if($Release){Write-ReleaseFileManifest $binaries 'Optimizer.Host'}}
                & $DotNetPath run --project $core --configuration Release @properties -- '--child-env' $name $mode $binaries
            }
            'session-host-watcher' {
                $binaries=if($Release){Stage 'session-host\backend\bin\optimizer\session'}else{Join-Path $builds ('session-host-'+$mode)}
                if(-not(Test-Path $binaries)){& $DotNetPath publish (Join-Path $root 'backend\native\Optimizer.SessionHost\Optimizer.SessionHost.csproj') -c Release @shape -o $binaries @properties|Out-Null;if($LASTEXITCODE -ne 0){throw 'Session host publish failed.'};if($Release){Write-ReleaseFileManifest $binaries 'RooIndustries.SessionHost'}}
                & $DotNetPath run --project $core --configuration Release @properties -- '--child-env' $name $mode $binaries
            }
            'child-launch' {
                $binaries=Stage 'child-launch'
                foreach($build in @(@('hooks','-p:RooIndustriesReleaseEntry=true'),@('stamped','-p:RooIndustriesRelease=true'))){$output=Join-Path $binaries ($build[0]+'\backend\bin\optimizer');& $DotNetPath publish (Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release -r win-x64 --self-contained true -o $output '-p:GovernorTestHooks=true' $build[1]|Out-Null;if($LASTEXITCODE -ne 0){throw 'Optimizer host publish failed.'};Write-ReleaseFileManifest $output 'Optimizer.Host'}
                $output=Join-Path $binaries 'stamped\backend\bin\optimizer\session';& $DotNetPath publish (Join-Path $root 'backend\native\Optimizer.SessionHost\Optimizer.SessionHost.csproj') -c Release -r win-x64 --self-contained true -o $output '-p:GovernorTestHooks=true' '-p:RooIndustriesRelease=true'|Out-Null;if($LASTEXITCODE -ne 0){throw 'Session host publish failed.'};Write-ReleaseFileManifest $output 'RooIndustries.SessionHost'
                & $DotNetPath run --project $core --configuration Release @properties -- '--child-env' $name $mode $binaries
            }
            {$_ -in 'registry-hook','test-modules'} {& $DotNetPath run --project $core --configuration Release @properties '-p:RooIndustriesTestHooks=true' -- '--child-env' $name $mode}
            default {& $DotNetPath run --project $core --configuration Release @properties -- '--child-env' $name $mode}
        }
        if($LASTEXITCODE -ne 0){$failed+=$name;Write-Output ('FAILED '+$name+' (exit '+$LASTEXITCODE+')')}
    }
} finally {foreach($folder in $work,$builds){Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue};Remove-RooIndustriesProtectedFixtureRoot $fixture}
if($failed.Count -gt 0){throw ('Child-environment scenarios failed: '+($failed -join ', '))}
Write-Output ('Child-environment scenarios passed in '+$mode+' mode: '+($scenarios -join ', '))
