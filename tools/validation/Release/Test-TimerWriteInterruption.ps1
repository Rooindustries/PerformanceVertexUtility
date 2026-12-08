param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir,[string]$DotNetPath=(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'))
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')
. (Join-Path $Source 'tools\scripts\Release.Checks.ps1')
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Run the check as an administrator.'}
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$taskName='RooIndustries.Timer.'+(-join ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($sid))|ForEach-Object {$_.ToString('X2')})).Substring(0,16)
function Test-Task{$service=New-Object -ComObject Schedule.Service;$service.Connect();try{$service.GetFolder('\').GetTask($taskName)|Out-Null;$true}catch{$false}finally{[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($service)}}
$receipts=@($script:RooIndustriesLegacyIdentity.dataFolder,'RooIndustriesOptimizationSuite'|ForEach-Object {Join-Path (Get-RooIndustriesLocalAppData) ($_+'\operations\windows-timer\startup.json')})
if((Test-Task) -or @($receipts|Where-Object {Test-Path -LiteralPath $_}).Count){throw 'This user''s sign-in timer task or its receipt already exists; the check does not touch it.'}
$id=[Guid]::NewGuid().ToString('N')
$base=Join-Path ([IO.Path]::GetPathRoot([Environment]::SystemDirectory)) ('roo-industries-interrupt-'+$id)
$install=Join-Path $base ('caf'+[char]0xE9+' install')
$hostFolder=Join-Path $install 'backend\bin\optimizer'
$hostExe=Join-Path $hostFolder 'Optimizer.Host.exe'
$shipped=Join-Path $install 'backend\scripts\Start-RooIndustriesTimer.ps1'
$work=Join-Path $base 'work'
$local=Join-Path $base 'local'
$hostLength=$null
$rows=[Collections.Generic.List[object]]::new()
New-Item -ItemType Directory -Path $OutDir -Force|Out-Null
function Add-Row([string]$Scenario,[int]$Point,[bool]$Reached,[bool]$Right,[string]$Detail){$rows.Add(@{scenario=$Scenario;point=$Point;reached=$Reached;right=($Reached -and $Right);detail=$Detail})}
function Invoke-Host([string[]]$Arguments){
    $ErrorActionPreference='Continue'
    $output=& $hostExe @Arguments 2>&1|ForEach-Object {[string]$_}
    [pscustomobject]@{exit=$LASTEXITCODE;output=(@($output) -join "`n")}
}
function Get-State{$result=Invoke-Host @('state');if($result.exit -ne 0){throw 'The fixture could not read the timer state: '+$result.output};$result.output|ConvertFrom-Json}
function Restore-Host{if($null -ne $hostLength){$stream=[IO.File]::Open($hostExe,'Open','Write');try{$stream.SetLength($hostLength)}finally{$stream.Dispose()}}}
function Reset-Timer{
    Restore-Host
    if(Test-Path -LiteralPath $hostExe){$null=Invoke-Host @('off')}
    if(Test-Task){Unregister-ScheduledTask -TaskName $taskName -Confirm:$false}
    if(Test-Path -LiteralPath $work){foreach($item in @(Get-ChildItem -LiteralPath $local -Force)+@(Get-ChildItem -LiteralPath $work -Filter '*.hive*' -Force)){Remove-Item -LiteralPath $item.FullName -Recurse -Force}}
}
function Invoke-Interrupted([hashtable]$Scenario,[int]$Point){
    foreach($step in $Scenario.setup){$result=Invoke-Host ($step -split ' ');if($result.exit -ne 0){throw 'The setup step '+$step+' failed: '+$result.output}}
    if($Scenario.grow){$stream=[IO.File]::Open($hostExe,'Append');try{$stream.WriteByte(0)}finally{$stream.Dispose()}}
    $run=Invoke-Host @('interrupt',[string]$Point,$Scenario.verb)
    if($run.output -notmatch 'hits=(\d+) killed=(True|False) exit=(-?\d+)'){return [pscustomobject]@{hits=-1;killed=$false;exit=$null;output=$run.output}}
    [pscustomobject]@{hits=[int]$Matches[1];killed=($Matches[2] -eq 'True');exit=[int]$Matches[3];output=$run.output}
}
$scenarios=[ordered]@{
    'update-refresh'=@{setup=@('on');grow=$true;verb='refresh';want='on'}
    'earlier-quote-refresh'=@{setup=@('earlier quote');verb='refresh';want='on'}
    'earlier-base64-refresh'=@{setup=@('earlier base64');verb='refresh';want='on'}
    'earlier-quote-toggle-on'=@{setup=@('earlier quote');verb='on';want='on';toggle=$true}
    'toggle-off'=@{setup=@('on');verb='off';want='off'}
    'earlier-toggle-off'=@{setup=@('earlier base64');verb='off';want='off'}
}
try{
    $security=[Security.AccessControl.DirectorySecurity]::new()
    $security.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)')
    $null=[IO.Directory]::CreateDirectory($base,$security)
    New-Item -ItemType Directory -Path $work,$local|Out-Null
    [IO.File]::WriteAllText((Join-Path $work 'fixture-owner.txt'),$id)
    $build=& $DotNetPath publish (Join-Path $Source 'tools\validation\Release\TimerInterruption\TimerInterruption.csproj') -c Release -r win-x64 --self-contained true -p:EnableWindowsTargeting=true -o $hostFolder 2>&1|Out-String
    if($LASTEXITCODE -ne 0){[IO.File]::WriteAllText((Join-Path $OutDir 'build.log'),$build);throw 'The interruption fixture did not build; see build.log'}
    [IO.File]::WriteAllText((Join-Path $hostFolder 'release-host-fixture.json'),(@{work=$work;local=$local}|ConvertTo-Json),[Text.UTF8Encoding]::new($false))
    Copy-ReleaseScripts $Source $install
    Copy-ReleaseData $Source $install
    $null=icacls $install /setowner '*S-1-5-32-544' /T /C
    if($LASTEXITCODE -ne 0){throw 'icacls could not give the fixture install to the Administrators group.'}
    $hostLength=(Get-Item -LiteralPath $hostExe).Length
    foreach($name in $scenarios.Keys){
        $scenario=$scenarios[$name]
        try{$dry=Invoke-Interrupted $scenario 0}catch{$dry=[pscustomobject]@{hits=-1;exit=$null;output=$_.Exception.Message}}finally{Reset-Timer}
        if($dry.hits -lt 0 -or $dry.exit -ne 0){Add-Row $name 0 $false $false ('The uninterrupted run failed: '+$dry.output);continue}
        if(-not $dry.hits){continue}
        foreach($point in 1..$dry.hits){
            try{
                $run=Invoke-Interrupted $scenario $point
                $recovery=@(Invoke-Host @('refresh'))
                if($scenario.toggle -and -not (Get-State).on){$recovery+=Invoke-Host @('on')}
                $state=Get-State
                $detail=$run.output+' | '+(@($recovery|ForEach-Object {$_.output}) -join ' | ')+' | '+($state|ConvertTo-Json -Compress)
                if($scenario.want -eq 'on'){
                    $right=-not $state.error -and $state.on -and -not $state.lost -and $state.phase -eq 'created' -and $state.task -and $state.enabled -and (-not (Test-Path -LiteralPath $shipped) -or ($state.arguments.Contains('Start-RooIndustriesTimer.ps1') -and -not $state.script))
                    $off=Invoke-Host @('off');$after=Get-State
                    $right=$right -and $off.exit -eq 0 -and -not $after.task -and -not $after.phase
                    $detail+=' | off: '+$off.output+' '+($after|ConvertTo-Json -Compress)
                }else{
                    $right=-not $state.error -and -not $state.on -and -not $state.task
                }
                Add-Row $name $point $run.killed $right $detail
            }catch{
                Add-Row $name $point $false $false ('The point stopped early: '+$_.Exception.Message)
            }finally{Reset-Timer}
        }
    }
}catch{
    Add-Row 'check' 0 $false $false ('The check stopped early: '+$_.Exception.Message)
}finally{
    try{Reset-Timer}catch{Add-Row 'cleanup' 0 $false $false ('The check could not reset its timer: '+$_.Exception.Message)}
    try{if(Test-Path -LiteralPath $base){Remove-Item -LiteralPath $base -Recurse -Force}}catch{Add-Row 'cleanup' 0 $false $false ('The check could not remove its fixture folder: '+$_.Exception.Message)}
    $left=@($(if(Test-Path -LiteralPath $base){'fixture folder'}),$(if(Test-Task){'timer task'}))|Where-Object {$_}
    if($left.Count){Add-Row 'cleanup' 0 $false $false ('Left behind: '+($left -join ', '))}
    $rows|ConvertTo-Json -Depth 4|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
}
$wrong=@($rows|Where-Object {-not $_.right}).Count
'WRONG '+$wrong
if($wrong){exit 1}
