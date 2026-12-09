param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir,[string]$DotNetPath=(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'))
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')
. (Join-Path $Source 'tools\scripts\Release.Checks.ps1')
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Run the check as an administrator.'}
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$taskName='RooIndustries.Timer.'+(-join ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($sid))|ForEach-Object {$_.ToString('X2')})).Substring(0,16)
function Test-Task{$service=New-Object -ComObject Schedule.Service;$service.Connect();try{$service.GetFolder('\').GetTask($taskName)|Out-Null;$true}catch{if($_.Exception.HResult -eq -2147024894 -or $_.Exception.InnerException.HResult -eq -2147024894){$false}else{throw}}finally{[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($service)}}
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
$fixtureRoot=$null
$rows=[Collections.Generic.List[object]]::new()
New-Item -ItemType Directory -Path $OutDir -Force|Out-Null
function Add-Row([string]$Scenario,[int]$Point,[bool]$Reached,[bool]$Right,[string]$Detail,$Changes=$null){$rows.Add(@{scenario=$Scenario;point=$Point;reached=$Reached;right=($Reached -and $Right);detail=$Detail;changes=$Changes})}
function Invoke-Host([string[]]$Arguments){
    $ErrorActionPreference='Continue'
    $output=& $hostExe @Arguments 2>&1|ForEach-Object {[string]$_}
    [pscustomobject]@{exit=$LASTEXITCODE;output=(@($output) -join "`n")}
}
function Get-State{$result=Invoke-Host @('state');if($result.exit -ne 0){throw 'The fixture could not read the timer state: '+$result.output};$result.output|ConvertFrom-Json}
function Restore-Host{if($null -ne $hostLength){$stream=[IO.File]::Open($hostExe,'Open','Write');try{$stream.SetLength($hostLength)}finally{$stream.Dispose()}}}
function Remove-FixtureTask{
    if(-not (Test-Task)){return}
    $service=New-Object -ComObject Schedule.Service;$service.Connect()
    try{$arguments=try{[string]$service.GetFolder('\').GetTask($taskName).Definition.Actions.Item(1).Arguments}catch{''}}finally{[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($service)}
    $named=''
    if($arguments -cmatch ' ([0-9A-F]+)$' -and $Matches[1].Length % 2 -eq 0){$hex=$Matches[1];$named=[Text.Encoding]::UTF8.GetString([byte[]]@(for($i=0;$i -lt $hex.Length;$i+=2){[Convert]::ToByte($hex.Substring($i,2),16)}))}
    $current=$fixtureRoot -and $named -eq $fixtureRoot -and $arguments.IndexOf('"'+$shipped+'"',[StringComparison]::OrdinalIgnoreCase) -ge 0
    $earlier=$fixtureRoot -and $arguments.EndsWith('-File "'+(Join-Path $fixtureRoot 'startup.ps1')+'"',[StringComparison]::OrdinalIgnoreCase)
    if(-not ($current -or $earlier)){throw 'A sign-in timer task the check did not make exists; it was kept.'}
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
}
function Reset-Timer{
    Restore-Host
    if(Test-Path -LiteralPath $hostExe){$null=Invoke-Host @('off')}
    Remove-FixtureTask
    if(Test-Path -LiteralPath $work){foreach($item in @(Get-ChildItem -LiteralPath $local -Force)+@(Get-ChildItem -LiteralPath $work -Filter '*.hive*' -Force)){Remove-Item -LiteralPath $item.FullName -Recurse -Force}}
}
function Invoke-Interrupted([hashtable]$Scenario,[int]$Point){
    foreach($step in $Scenario.setup){$result=Invoke-Host ($step -split ' ');if($result.exit -ne 0){throw 'The setup step '+$step+' failed: '+$result.output}}
    if($Scenario.grow){$stream=[IO.File]::Open($hostExe,'Append');try{$stream.WriteByte(0)}finally{$stream.Dispose()}}
    $before=Get-State
    $run=Invoke-Host @('interrupt',[string]$Point,$Scenario.verb)
    $cut=Get-State
    if($run.output -notmatch 'hits=(\d+) killed=(True|False) exit=(-?\d+)'){return [pscustomobject]@{hits=-1;killed=$false;exit=$null;output=$run.output;before=$before;cut=$cut}}
    [pscustomobject]@{hits=[int]$Matches[1];killed=($Matches[2] -eq 'True');exit=[int]$Matches[3];output=$run.output;before=$before;cut=$cut}
}
$scenarios=[ordered]@{
    'update-refresh'=@{setup=@('on');grow=$true;verb='refresh';want='on';changes=@('publish')}
    'earlier-quote-refresh'=@{setup=@('earlier quote');verb='refresh';want='on';changes=@('publish','delete','register')}
    'earlier-base64-refresh'=@{setup=@('earlier base64');verb='refresh';want='on';changes=@('publish','delete','register')}
    'earlier-quote-toggle-on'=@{setup=@('earlier quote');verb='on';want='on';toggle=$true;changes=@('publish','delete','register')}
    'toggle-off'=@{setup=@('on');verb='off';want='off';changes=@('publish','delete')}
    'earlier-toggle-off'=@{setup=@('earlier base64');verb='off';want='off';changes=@('publish','delete')}
    'earlier-creating-refresh'=@{setup=@('earlier quote creating');verb='refresh';want='on';changes=@('publish','register')}
    'earlier-removing-toggle-on'=@{setup=@('earlier base64 removing');verb='on';want='on';toggle=$true;shipped=$true;changes=@('publish','register')}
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
    $fixtureRoot=(Get-State).root
    foreach($name in $scenarios.Keys){
        $scenario=$scenarios[$name]
        if($scenario.shipped -and -not (Test-Path -LiteralPath $shipped)){Add-Row $name 0 $true $true 'Skipped: this source has no removing phase for an earlier task.';continue}
        try{$dry=Invoke-Interrupted $scenario 0}catch{$dry=[pscustomobject]@{hits=-1;exit=$null;output=$_.Exception.Message}}finally{Reset-Timer}
        if($dry.hits -lt 0 -or $dry.exit -ne 0){Add-Row $name 0 $false $false ('The uninterrupted run failed: '+$dry.output);continue}
        if(-not $dry.hits){Add-Row $name 0 $false $false 'The uninterrupted run reached no cut point.';continue}
        $cuts=[Collections.Generic.List[object]]::new()
        foreach($point in 1..$dry.hits){
            try{
                $run=Invoke-Interrupted $scenario $point
                if($run.killed){$cuts.Add([pscustomobject]@{published=(($run.cut.receipt -and $run.cut.receipt -ne $run.before.receipt) -or $run.cut.pending -gt 0);task=[bool]$run.cut.task})}
                $want=if($run.cut.phase -eq 'created'){'on'}else{$scenario.want}
                $recovery=@(Invoke-Host @('refresh'))
                if($scenario.toggle -and -not (Get-State).on){$recovery+=Invoke-Host @('on')}
                $state=Get-State
                $detail='want '+$want+' | cut '+($run.cut|ConvertTo-Json -Compress)+' | '+$run.output+' | '+(@($recovery|ForEach-Object {$_.output}) -join ' | ')+' | '+($state|ConvertTo-Json -Compress)
                if($want -eq 'on'){
                    $right=-not $state.error -and $state.on -and -not $state.lost -and $state.phase -eq 'created' -and $state.task -and $state.enabled -and (-not (Test-Path -LiteralPath $shipped) -or ($state.arguments.Contains('Start-RooIndustriesTimer.ps1') -and -not $state.script))
                    if($scenario.grow){$helper=@(([IO.File]::ReadAllText((Join-Path $state.root 'startup.json'))|ConvertFrom-Json).verify|Where-Object {$_.location -eq $hostExe});$right=$right -and $helper.Count -eq 1 -and $helper[0].hash -eq (Get-FileHash -LiteralPath $hostExe -Algorithm SHA256).Hash}
                    $off=Invoke-Host @('off');$after=Get-State
                    $right=$right -and $off.exit -eq 0 -and -not $after.task -and -not $after.phase
                    $detail+=' | off: '+$off.output+' '+($after|ConvertTo-Json -Compress)
                }else{
                    $right=-not $state.error -and -not $state.on -and -not $state.lost -and -not $state.task -and -not $state.phase -and -not $state.script
                }
                $aged=Invoke-Host @('age')
                $null=Get-State
                $again=Invoke-Host @('refresh')
                $last=Get-State
                $right=$right -and -not @($recovery|Where-Object {$_.exit -ne 0}).Count -and $aged.exit -eq 0 -and $again.exit -eq 0 -and -not $last.error -and -not $last.on -and -not $last.task -and -not $last.phase -and $last.pending -eq 0
                $detail+=' | '+$aged.output+' | '+$again.output+' '+($last|ConvertTo-Json -Compress)
                Add-Row $name $point $run.killed $right $detail
            }catch{
                Add-Row $name $point $false $false ('The point stopped early: '+$_.Exception.Message)
            }finally{Reset-Timer}
        }
        $tasks=@($cuts|ForEach-Object {$_.task})
        $gone=[array]::IndexOf($tasks,$false)
        $changes=[ordered]@{}
        foreach($change in $scenario.changes){$changes[$change]=switch($change){'publish'{@($cuts|Where-Object {$_.published}).Count -gt 0}'delete'{$gone -ge 0}'register'{$gone -ge 0 -and [array]::LastIndexOf($tasks,$true) -gt $gone}}}
        Add-Row $name 0 $true (-not @($changes.Values|Where-Object {-not $_}).Count) ('Cuts landed after: '+(@($changes.Keys|ForEach-Object {$_+'='+$changes[$_]}) -join ' ')) $changes
    }
}catch{
    Add-Row 'check' 0 $false $false ('The check stopped early: '+$_.Exception.Message)
}finally{
    try{Reset-Timer}catch{Add-Row 'cleanup' 0 $false $false ('The check could not reset its timer: '+$_.Exception.Message)}
    $taskLeft=$null;try{$taskLeft=Test-Task}catch{Add-Row 'cleanup' 0 $false $false ('The check could not ask Task Scheduler for its timer task: '+$_.Exception.Message)}
    if($taskLeft -eq $false){try{if(Test-Path -LiteralPath $base){Remove-Item -LiteralPath $base -Recurse -Force}}catch{Add-Row 'cleanup' 0 $false $false ('The check could not remove its fixture folder: '+$_.Exception.Message)}}
    $left=@($(if(Test-Path -LiteralPath $base){'fixture folder'}),$(if($taskLeft){'timer task'}))|Where-Object {$_}
    if($left.Count){Add-Row 'cleanup' 0 $false $false ('Left behind: '+($left -join ', '))}
    $rows|ConvertTo-Json -Depth 4|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
}
$wrong=@($rows|Where-Object {-not $_.right}).Count
'WRONG '+$wrong
if($wrong){exit 1}
