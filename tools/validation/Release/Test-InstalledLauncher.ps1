param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir,[ValidateSet('','Unmarked')][string]$Fault='')
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
New-Item -ItemType Directory -Path $OutDir|Out-Null
. (Join-Path $Source 'tools\scripts\Release.Checks.ps1')
$checks=New-Object System.Collections.Generic.List[object]
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){
    $checks.Add([pscustomobject]@{passed=$Passed;check=$Name;detail=$Detail})
    $(if($Passed){'PASS '}else{'FAIL '})+$Name+' :: '+$Detail
}
$fixture=Join-Path $OutDir 'fixture'
$selfContained='{"runtimeOptions":{"tfm":"net8.0","includedFrameworks":[{"name":"Microsoft.NETCore.App","version":"8.0.0"}]}}'
$frameworkDependent='{"runtimeOptions":{"tfm":"net8.0","framework":{"name":"Microsoft.NETCore.App","version":"8.0.0"}}}'
$ps=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
try {
    New-Item -ItemType Directory -Path $fixture|Out-Null
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    Check ([Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) 'The routes run from an elevated caller, as setup and the scheduled tasks run them'
    $standIn=Join-Path $fixture 'stand-in.exe'
    Add-Type -OutputAssembly $standIn -OutputType ConsoleApplication -TypeDefinition @'
public static class StandIn {
    public static int Main() {
        string self = System.Diagnostics.Process.GetCurrentProcess().MainModule.FileName;
        System.IO.File.WriteAllText(self + ".started", self);
        System.Console.WriteLine("{\"status\":\"failed\",\"error\":{\"message\":\"stand-in started\"}}");
        return 1;
    }
}
'@
    $others=@((Join-Path $fixture 'other\dotnet.exe'),(Join-Path $fixture 'profile\.dotnet\dotnet.exe'),(Join-Path $fixture 'path\dotnet.exe'))
    foreach($other in $others){New-Item -ItemType Directory -Path (Split-Path $other -Parent) -Force|Out-Null;Copy-Item -LiteralPath $standIn -Destination $other}
    function New-Layout([string]$Name,[bool]$Installed){
        $root=Join-Path $fixture $Name
        if($Installed -and $Fault -ne 'Unmarked'){Copy-ReleaseScripts $Source $root}
        else {
            $scripts=Join-Path $root 'backend\scripts'
            New-Item -ItemType Directory -Path $scripts -Force|Out-Null
            foreach($name in @(Get-ReleaseScriptNames $Source)){Copy-Item -LiteralPath (Join-Path $Source ('backend\scripts\'+$name)) -Destination (Join-Path $scripts $name)}
        }
        Copy-Item -LiteralPath (Join-Path $Source 'backend\profiles') -Destination (Join-Path $root 'backend') -Recurse
        if(-not $Installed){
            $marker=Join-Path $root 'backend\native\Optimizer.Core'
            New-Item -ItemType Directory -Path $marker -Force|Out-Null
            Copy-Item -LiteralPath (Join-Path $Source 'backend\native\Optimizer.Core\Optimizer.Core.csproj') -Destination $marker
        }
        $hostFolder=Join-Path $root 'backend\bin\optimizer'
        New-Item -ItemType Directory -Path $hostFolder -Force|Out-Null
        Copy-Item -LiteralPath $standIn -Destination (Join-Path $hostFolder 'Optimizer.Host.exe')
        foreach($name in @('Optimizer.Host.dll','Optimizer.Core.dll','hostfxr.dll','hostpolicy.dll','coreclr.dll','System.Private.CoreLib.dll')){[IO.File]::WriteAllText((Join-Path $hostFolder $name),'stand-in')}
        [IO.File]::WriteAllText((Join-Path $hostFolder 'Optimizer.Host.runtimeconfig.json'),$selfContained)
        return $root
    }
    $routes=@(
        @{name='cleanup exclusions';script='Invoke-CleanupExclusions.ps1';arguments={param($Arm) "-Action Status"}},
        @{name='process policy worker';script='Invoke-ProcessPolicyWorker.ps1';arguments={param($Arm) "-Action Status -PolicyRoot '"+(Join-Path $fixture ('policy-'+$Arm))+"'"}},
        @{name='protected game session';script='Invoke-ProtectedGameSession.ps1';arguments={param($Arm) "-Action Status -SessionRoot '"+(Join-Path $fixture ('session-'+$Arm))+"'"}}
    )
    function Invoke-Arm([string]$Root,$Route,[string]$Arm){
        $hostFolder=Join-Path $Root 'backend\bin\optimizer'
        $bundled=Join-Path $hostFolder 'Optimizer.Host.exe'
        foreach($file in @($bundled)+$others){Remove-Item -LiteralPath ($file+'.started') -Force -ErrorAction SilentlyContinue}
        if($Arm -eq 'missing'){
            Remove-Item -LiteralPath (Join-Path $hostFolder 'hostpolicy.dll') -Force
        }
        if($Arm -eq 'config'){[IO.File]::WriteAllText((Join-Path $hostFolder 'Optimizer.Host.runtimeconfig.json'),$frameworkDependent)}
        try {
            $variable=if($Arm -eq 'variable'){"`$env:ROO_INDUSTRIES_DOTNET_EXE='"+$others[0]+"'"}else{"Remove-Item Env:\ROO_INDUSTRIES_DOTNET_EXE -ErrorAction SilentlyContinue"}
            $explicit=if($Arm -eq 'explicit'){" -DotNetPath '"+$others[0]+"'"}else{''}
            $body=@"
`$ErrorActionPreference='Stop';`$ProgressPreference='SilentlyContinue';[Console]::OutputEncoding=[Text.UTF8Encoding]::new(`$false);`$OutputEncoding=[Console]::OutputEncoding
`$env:USERPROFILE='$(Join-Path $fixture 'profile')';`$env:PATH='$(Join-Path $fixture 'path');'+`$env:PATH;$variable
try { & '$(Join-Path $Root ('backend\scripts\'+$Route.script))' $(& $Route.arguments $Arm)$explicit } catch { Write-Output ('FATAL '+`$_.Exception.Message) }
"@
            $output=Join-Path $OutDir ($Route.script+'-'+(Split-Path $Root -Leaf)+'-'+$Arm+'.out')
            $errorLog=[IO.Path]::ChangeExtension($output,'.err')
            Start-Process -FilePath $ps -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand',[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($body))) -Wait -RedirectStandardOutput $output -RedirectStandardError $errorLog|Out-Null
            return [pscustomobject]@{
                text=[IO.File]::ReadAllText($output)+[IO.File]::ReadAllText($errorLog)
                bundled=(Test-Path -LiteralPath ($bundled+'.started'))
                other=@($others|Where-Object {Test-Path -LiteralPath ($_+'.started')})
            }
        } finally {
            [IO.File]::WriteAllText((Join-Path $hostFolder 'hostpolicy.dll'),'stand-in')
            [IO.File]::WriteAllText((Join-Path $hostFolder 'Optimizer.Host.runtimeconfig.json'),$selfContained)
        }
    }
    $installed=New-Layout 'installed' $true
    $development=New-Layout 'development' $false
    foreach($route in $routes){
        foreach($arm in @('variable','explicit')){
            $run=Invoke-Arm $installed $route $arm
            Check ($run.bundled -and $run.other.Count -eq 0) ('Installed '+$route.name+' with the runtime override '+$(if($arm -eq 'variable'){'variable'}else{'passed as DotNetPath'})+' starts only its bundled host') ('other='+($run.other -join ',')+' '+$run.text)
        }
        $run=Invoke-Arm $installed $route 'missing'
        Check (-not $run.bundled -and $run.other.Count -eq 0 -and $run.text -match 'hostpolicy\.dll is missing') ('Installed '+$route.name+' without hostpolicy.dll refuses, names the file and starts no other runtime') ('other='+($run.other -join ',')+' '+$run.text)
        $run=Invoke-Arm $installed $route 'config'
        Check (-not $run.bundled -and $run.other.Count -eq 0 -and $run.text -match 'Optimizer\.Host\.runtimeconfig\.json does not match') ('Installed '+$route.name+' with every runtime file present but a shared-runtime config refuses and names the config') ('other='+($run.other -join ',')+' '+$run.text)
        foreach($arm in @('variable','explicit','missing')){
            $run=Invoke-Arm $development $route $arm
            $expected=if($arm -eq 'missing'){$others[1]}else{$others[0]}
            $honored=if($route.script -eq 'Invoke-ProtectedGameSession.ps1' -and $arm -eq 'variable'){$run.bundled -and $run.other.Count -eq 0}else{-not $run.bundled -and $run.other.Count -eq 1 -and $run.other[0] -eq $expected}
            Check $honored ('Development '+$route.name+' keeps its '+@{variable='runtime override variable';explicit='explicit DotNetPath';missing='development .NET'}[$arm]) ('bundled='+$run.bundled+' other='+($run.other -join ',')+' '+$run.text)
        }
    }
} finally {
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
$passed=@($checks|Where-Object {-not $_.passed}).Count -eq 0
[pscustomobject]@{passed=$passed;fault=$Fault;checks=$checks.ToArray();source=$Source}|ConvertTo-Json -Depth 8|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
exit [int](-not $passed)
