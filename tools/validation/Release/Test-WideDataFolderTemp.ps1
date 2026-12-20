param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir,[Parameter(Mandatory=$true)][ValidatePattern('^[0-9a-f]{32}$')][string]$Id,[Parameter(Mandatory=$true)][string]$Journal,[switch]$Recover,[string]$DotNetPath=(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'))
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Join-Path $Source 'backend\scripts\Validation.Common.Process.ps1')
. (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')
. (Join-Path $Source 'tools\validation\Shared\RegistryRedirect.ps1')
$rows=[Collections.Generic.List[object]]::new()
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){$rows.Add(@{passed=$Passed;check=$Name;detail=$Detail});$(if($Passed){'PASS '}else{'FAIL '})+$Name+$(if(-not$Passed -and $Detail){' :: '+$Detail})}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Run the check as an administrator.'}
$wideName='jp '+[char]0x65E5+[char]0x672C
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-wide-temp-'+$id)
$task=Join-Path ([IO.Path]::GetPathRoot([Environment]::SystemDirectory)) ('roo-industries-wide-temp-task-'+$id)
$registryRoot='Software\RooIndustriesWideTempFixture-'+$id
$taskName='RooIndustriesWideTempFixture-'+$id
$work=Join-Path $OutDir 'runner'
$result=Join-Path $OutDir 'helper.json'
$shared=$null;$sharedRoot=$null;$claimed=$false;$account=$null;$password=$null;$profilePath=$null
$claimedFile=Join-Path $Journal 'claimed'
$accountName='RooIndustries'+$id.Substring(0,7)
$cases=@(@{name='wide';root=(Join-Path $fixture ($wideName+'\RooIndustriesOptimizationSuite'));temp='temp'},@{name='plain';root=(Join-Path $fixture 'plain\RooIndustriesOptimizationSuite');temp='temp'},@{name='plain without a temp folder';root=(Join-Path $fixture 'bare\RooIndustriesOptimizationSuite');temp='none'})
function Invoke-Helper($Case){
    if(Test-Path -LiteralPath $result){Remove-Item -LiteralPath $result -Force}
    New-Item -ItemType Directory -Force -Path (Split-Path $Case.root)|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$Case.root
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$registryRoot
    Assert-RooIndustriesValidationScript (Join-Path $work 'bin\WideDataFolderTemp.dll')
    try{$text=& $DotNetPath (Join-Path $work 'bin\WideDataFolderTemp.dll') (Join-Path $Source 'backend\scripts\Get-BugReportDiskKind.ps1') $result $Case.temp 2>&1|Out-String}
    finally{$env:ROO_INDUSTRIES_TEST_DATA_ROOT=$null;$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$null}
    if(Test-Path -LiteralPath $result){return [IO.File]::ReadAllText($result,[Text.Encoding]::UTF8)|ConvertFrom-Json}
    return [pscustomobject]@{crash=$text}
}
function New-Level([string]$Path,[string]$Sddl){$security=[Security.AccessControl.DirectorySecurity]::new();$security.SetSecurityDescriptorSddlForm($Sddl);$null=[IO.Directory]::CreateDirectory($Path,$security)}
function Test-SameFolder([string]$A,[string]$B){$fso=New-Object -ComObject Scripting.FileSystemObject;try{$fso.GetFolder($A).ShortPath -eq $fso.GetFolder($B).ShortPath}catch{$false}}
function Set-Owner([string]$Path,[string]$Sid){$null=icacls $Path /setowner ('*'+$Sid);if($LASTEXITCODE -ne 0){throw 'icacls could not give '+$Path+' to '+$Sid}}
function Clear-Shared{
    foreach($path in $shared,$sharedRoot){
        $item=Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        if(-not$item){continue}
        if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){[IO.Directory]::Delete($path)}elseif($item.PSIsContainer -and $path -eq $shared){Remove-Item -LiteralPath $path -Recurse -Force}elseif($item.PSIsContainer){[IO.Directory]::Delete($path)}else{Remove-Item -LiteralPath $path -Force}
    }
}
function Verdict($Run){if($Run.refused -ceq $refusal){'refused'}elseif($Run.exit -eq 0 -and $Run.temp -eq $shared){'accepted'}else{'neither'}}
function Remove-Run{
    # shortcut: a task descendant whose parent exited before this snapshot is not found; give the task's processes a run-id marker if one ever survives.
    try{
        $tree=@(Get-CimInstance Win32_Process|Where-Object ProcessId -ne $PID)
        $doomed=@($tree|Where-Object {$_.CommandLine -and $_.CommandLine.Contains($task)})
        for($n=0;$n -lt $doomed.Count;$n++){$parent=$doomed[$n];$doomed+=@($tree|Where-Object {$_.ParentProcessId -eq $parent.ProcessId -and $_.CreationDate -ge $parent.CreationDate -and $doomed.ProcessId -notcontains $_.ProcessId})}
    }catch{$doomed=@();Check $false 'The check listed its scheduled task''s processes' $_.Exception.Message}
    try{Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue;Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue}catch{Check $false 'The check removed its scheduled task' $_.Exception.Message}
    try{$doomed|ForEach-Object {$d=$_;Get-CimInstance Win32_Process -Filter ('ProcessId='+$d.ProcessId)|Where-Object CreationDate -eq $d.CreationDate|ForEach-Object {Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue}}}catch{Check $false 'The check ended its scheduled task''s processes' $_.Exception.Message}
    $taskLeft={@(Get-CimInstance Win32_Process|Where-Object {$p=$_;$p.ProcessId -ne $PID -and (($p.CommandLine -and $p.CommandLine.Contains($task)) -or @($doomed|Where-Object {$_.ProcessId -eq $p.ProcessId -and $_.CreationDate -eq $p.CreationDate}).Count)})}
    if($password){$password.Dispose()}
    if($account){
        $filter="SID='"+$account.SID.Value+"'"
        $owned={@(Get-CimInstance Win32_Process|Where-Object {$_.CreationDate -ge $made -and (Invoke-CimMethod -InputObject $_ -MethodName GetOwnerSid -ErrorAction SilentlyContinue).Sid -eq $account.SID.Value})}
        try{& $owned|ForEach-Object {Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue}}catch{Check $false 'The check ended its standard account''s processes' $_.Exception.Message}
        try{
            $profilePath=@(Get-CimInstance Win32_UserProfile -Filter $filter|ForEach-Object LocalPath)[0]
            $clock=[Diagnostics.Stopwatch]::StartNew()
            while(@(Get-CimInstance Win32_UserProfile -Filter $filter|Where-Object Loaded).Count -and $clock.Elapsed.TotalSeconds -lt 90){Start-Sleep -Milliseconds 500}
            Get-CimInstance Win32_UserProfile -Filter $filter|Remove-CimInstance
        }catch{Check $false 'The check removed its standard account''s profile' $_.Exception.Message}
        try{
            if(@(Get-CimInstance Win32_UserProfile -Filter $filter).Count){Check $false 'The check removed its standard account' 'its profile is still there, so the account was kept for the next start to remove'}
            else{Remove-LocalUser -SID $account.SID}
        }catch{Check $false 'The check removed its standard account' $_.Exception.Message}
    }
    try{[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($registryRoot,$false)}catch{Check $false 'The check removed its registry key' $_.Exception.Message}
    try{if($claimed){Clear-Shared;[IO.File]::Delete($claimedFile)}}catch{Check $false 'The check removed its shared folder' $_.Exception.Message}
    try{if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}}catch{Check $false 'The check removed its data folder' $_.Exception.Message}
    try{if(Test-Path -LiteralPath $task){Remove-Item -LiteralPath $task -Recurse -Force}}catch{Check $false 'The check removed its task folder' $_.Exception.Message}
    try{
        $left=@($(if(Test-Path -LiteralPath ('HKLM:\'+$registryRoot)){'registry key'}),$(if(Test-Path -LiteralPath $fixture){'data folder'}),$(if(Test-Path -LiteralPath $task){'task folder'}),$(if($claimed -and (Test-Path -LiteralPath $sharedRoot)){'shared folder'}),$(if(Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue){'scheduled task'}),$(if($account -and (& $owned).Count){'processes of '+$account.Name}),$(if($account -and @(Get-LocalUser|Where-Object {$_.SID -eq $account.SID}).Count){'standard account '+$account.Name}),$(if($account -and @(Get-CimInstance Win32_UserProfile -Filter $filter).Count){'profile of '+$account.SID.Value}),$(if($profilePath -and (Test-Path -LiteralPath $profilePath)){'profile folder '+$profilePath}),$(if((& $taskLeft).Count){'processes of its scheduled task'}))|Where-Object {$_}
        Check (-not $left.Count) 'The check removed its data folder, registry key, scheduled task, shared folder and any standard account, its processes and its profile' ($left -join ', ')
        if($account){
            'Local accounts after cleanup: '+(@(Get-LocalUser|ForEach-Object Name) -join ', ')
            'User profiles after cleanup: '+(@(Get-CimInstance Win32_UserProfile|Where-Object {-not $_.Special}|ForEach-Object LocalPath) -join ', ')
        }
    }catch{Check $false 'The check listed what it left behind' $_.Exception.Message}
    $rows|ConvertTo-Json -Depth 4|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
}
if($Recover){
    if(Test-Path -LiteralPath $claimedFile){$shared=[IO.File]::ReadAllText($claimedFile);if($shared){$sharedRoot=Split-Path $shared;$claimed=$true}}
    $fixtureFile=Join-Path $Journal 'fixture'
    if(Test-Path -LiteralPath $fixtureFile){$fixture=[IO.File]::ReadAllText($fixtureFile);if(-not $fixture.EndsWith('\roo-industries-wide-temp-'+$Id,[StringComparison]::Ordinal)){throw ($fixtureFile+' does not name this run''s data folder, so the check changed nothing.')}}
    $account=@(Get-LocalUser|Where-Object Name -eq $accountName)[0];$made=[datetime]::MinValue
    Remove-Run
    if(@($rows|Where-Object {-not $_.passed}).Count){exit 1}
    exit 0
}
if([Text.Encoding]::Default.GetString([Text.Encoding]::Default.GetBytes($wideName)) -ceq $wideName){throw 'The language Windows uses for non-Unicode programs can spell the data folder name, so this PC cannot show the failure.'}
[IO.File]::WriteAllText((Join-Path $Journal 'fixture'),$fixture)
New-Item -ItemType Directory -Path $work,$fixture|Out-Null
[IO.File]::WriteAllText((Join-Path $fixture 'roo-industries-fixture.marker'),$id)
try{
    [IO.File]::WriteAllText((Join-Path $work 'WideDataFolderTemp.csproj'),'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net8.0-windows</TargetFramework><ImplicitUsings>enable</ImplicitUsings></PropertyGroup><ItemGroup><ProjectReference Include="'+(Join-Path $Source 'backend\native\Optimizer.Core\Optimizer.Core.csproj')+'" /></ItemGroup></Project>')
    [IO.File]::WriteAllText((Join-Path $work 'Program.cs'),@'
using System.Diagnostics;
using System.Security.AccessControl;
using System.Text.Json;
using RooIndustries.Optimizer;
object Launch()
{
    try
    {
        var start = RuntimeEnvironment.PowerShell(args[0], [("-Index", "0")]);
        using var process = Process.Start(start)!;
        var output = process.StandardOutput.ReadToEndAsync();
        var error = process.StandardError.ReadToEndAsync();
        process.WaitForExit();
        var made = new DirectoryInfo(start.Environment["TEMP"]!).GetAccessControl().GetSecurityDescriptorSddlForm(AccessControlSections.Owner | AccessControlSections.Access);
        return new { temp = start.Environment["TEMP"], made, exit = process.ExitCode, output = output.Result.Trim(), error = error.Result.Trim() };
    }
    catch (Exception error) { return new { refused = error.Message }; }
}
if (args[2] == "path") { File.WriteAllText(args[1], RuntimeEnvironment.SharedTempFolder); return; }
if (args[2] == "launch") { File.WriteAllText(args[1], JsonSerializer.Serialize(new { first = Launch() })); return; }
var root = DataFolder.Ensure();
if (args[2] == "temp") Directory.CreateDirectory(Path.Combine(root, "temp"));
var first = Launch();
var shared = RuntimeEnvironment.SharedTempFolder;
if (Directory.Exists(shared)) Directory.Delete(shared, true);
var squat = new DirectorySecurity();
squat.SetSecurityDescriptorSddlForm("O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;BU)");
new DirectoryInfo(shared).Create(squat);
File.WriteAllText(args[1], JsonSerializer.Serialize(new { root, first, second = Launch() }));
'@)
    Assert-RooIndustriesValidationScript (Join-Path $work 'WideDataFolderTemp.csproj')
    $build=& $DotNetPath build (Join-Path $work 'WideDataFolderTemp.csproj') -c Release -o (Join-Path $work 'bin') -p:GovernorTestHooks=true --nologo 2>&1|Out-String
    if($LASTEXITCODE -ne 0){[IO.File]::WriteAllText((Join-Path $OutDir 'build.log'),$build);throw 'The helper runner did not build; see build.log'}
    Assert-RooIndustriesValidationScript (Join-Path $work 'bin\WideDataFolderTemp.dll')
    $null=& $DotNetPath (Join-Path $work 'bin\WideDataFolderTemp.dll') '-' $result 'path'
    $shared=[IO.File]::ReadAllText($result);$sharedRoot=Split-Path $shared
    if(@(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue|Where-Object {$_.PSChildName -eq '{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1'}).Count){throw 'Roo Industries Optimization Suite is installed here and can create the shared helper folder while the check runs; run the check on a PC without it.'}
    if(Test-Path -LiteralPath $sharedRoot){throw 'The shared helper folder already exists; the check does not reuse it.'}
    [IO.File]::WriteAllText($claimedFile,$shared);$claimed=$true
    foreach($case in $cases){
        $run=Invoke-Helper $case
        $text=$run|ConvertTo-Json -Compress -Depth 4
        $made=[Security.AccessControl.DirectorySecurity]::new()
        if($run.first.made){$made.SetSecurityDescriptorSddlForm($run.first.made)}
        $others=@($made.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.IdentityReference.Value -notin 'S-1-5-18','S-1-5-32-544'})
        Check ($run.root -eq $case.root -and $run.first.exit -eq 0 -and $run.first.output -and -not $run.first.error) ('With the '+$case.name+' data folder, a helper the app starts compiles its C# and runs') $text
        Check ($run.first.temp -eq $shared -and $run.first.made -and $made.AreAccessRulesProtected -and $made.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' -and -not $others.Count) ('With the '+$case.name+' data folder, that helper gets the shared temp folder, owned by Administrators and open only to administrators and SYSTEM') $text
        Check ($run.second.refused -ceq ('Another account created or can change '+$shared+', so the app did not use it for its helpers'' temporary files. Delete that folder, then try again.')) ('With the '+$case.name+' data folder, once standard users can change the shared temp folder, the same app refuses its next helper with a plain message') $text
        Check ((Get-Acl -LiteralPath $shared).Sddl -match ';;;BU\)') ('With the '+$case.name+' data folder, the app leaves that folder as it found it')
        Remove-Item -LiteralPath $shared -Recurse -Force
    }
    New-Level $task 'O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)'
    Copy-Item -LiteralPath (Join-Path $work 'bin') -Destination (Join-Path $task 'bin') -Recurse
    Copy-Item -LiteralPath (Join-Path $Source 'backend\native\Storage\RooIndustriesPublication.cs') -Destination $task
    Copy-Item -LiteralPath (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1') -Destination $task
    [IO.File]::WriteAllText((Join-Path $task 'child.ps1'),'param($Out) [IO.File]::WriteAllText($Out,$env:TEMP)')
    [IO.File]::WriteAllText((Join-Path $task 'quiet.ps1'),'param($Index) exit 0')
    [IO.File]::WriteAllText((Join-Path $task 'launch.ps1'),@'
param($Common,$Out)
. $Common
try{
    $child=Join-Path $PSScriptRoot 'child.ps1'
    $start=Get-RooIndustriesPowerShellStart $child @($Out)
    foreach($name in $start.environment.Keys){[Environment]::SetEnvironmentVariable($name,$start.environment[$name])}
    $null=& $start.filePath @($start.arguments)
    @{exit=$LASTEXITCODE;temp=$(if(Test-Path -LiteralPath $Out){[IO.File]::ReadAllText($Out)})}|ConvertTo-Json -Compress
}catch{@{refused=$_.Exception.Message}|ConvertTo-Json -Compress}
'@)
    [IO.File]::WriteAllText((Join-Path $task 'both.ps1'),@'
param($DotNet,$Out)
$ps=& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'launch.ps1') (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1') ($Out+'.child') 2>&1|Out-String
$null=& $DotNet (Join-Path $PSScriptRoot 'bin\WideDataFolderTemp.dll') (Join-Path $PSScriptRoot 'quiet.ps1') ($Out+'.cs') 'launch' 2>&1
$cs=if(Test-Path -LiteralPath ($Out+'.cs')){([IO.File]::ReadAllText($Out+'.cs')|ConvertFrom-Json).first}
[IO.File]::WriteAllText($Out,(@{ps=$ps;cs=$cs;temp=$env:TEMP;user=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}|ConvertTo-Json -Compress -Depth 4))
'@)
    $parentTemp=Join-Path $fixture 'parent-temp'
    $linkTarget=Join-Path $fixture 'link-target'
    $decoy=Join-Path $fixture 'decoy-programdata'
    New-Item -ItemType Directory -Path $parentTemp,$linkTarget,$decoy|Out-Null
    $refusal='Another account created or can change '+$shared+', so the app did not use it for its helpers'' temporary files. Delete that folder, then try again.'
    $adminOnly='O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
    $trustedInstaller='S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    function Invoke-Launchers{
        $out=Join-Path $fixture ('child-'+[Guid]::NewGuid().ToString('N')+'.txt')
        $saved=$env:TEMP,$env:TMP,$env:ProgramData,$env:ALLUSERSPROFILE,$env:SystemDrive
        $env:TEMP=$parentTemp;$env:TMP=$parentTemp;$env:ProgramData=$decoy;$env:ALLUSERSPROFILE=$decoy;$env:SystemDrive=$decoy
        try{
            Assert-RooIndustriesValidationScript (Join-Path $task 'launch.ps1')
            $ps=& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $task 'launch.ps1') (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1') $out 2>&1|Out-String
            $cs=Invoke-Helper @{root=(Join-Path $fixture 'launch\RooIndustriesOptimizationSuite');temp='launch'}
        }finally{$env:TEMP,$env:TMP,$env:ProgramData,$env:ALLUSERSPROFILE,$env:SystemDrive=$saved}
        try{$ps=$ps|ConvertFrom-Json}catch{$ps=[pscustomobject]@{crash=$ps}}
        return @{ps=$ps;cs=$cs.first;text=(@{ps=$ps;cs=$cs}|ConvertTo-Json -Compress -Depth 4)}
    }
    function Get-TaskProcesses($Out,$Tree){
        Import-RooIndustriesProcessStop
        $all=@(Get-CimInstance Win32_Process)
        $live=@{};foreach($row in $all){$live[$row.ProcessId]=$row.CreationDate}
        $add={param($row)$key=[string]$row.ProcessId+'|'+$row.CreationDate.Ticks;if(-not$Tree.Contains($key)){
            $pin=$null;$code=0
            $null=[RooIndustries.Optimization.ProcessOutput.ProcessStop]::Open([int]$row.ProcessId,(ConvertTo-RooIndustriesFileTime $row.CreationDate),10,[string]$row.ExecutablePath,[ref]$pin,[ref]$code)
            $Tree[$key]=[pscustomobject]@{processId=$row.ProcessId;created=$row.CreationDate;precision=10;image=$row.ExecutablePath;pin=$pin;ended=$false}}}
        foreach($row in $all){if($row.CommandLine -and $row.CommandLine.Contains($Out)){& $add $row}}
        for($i=0;$i -lt $Tree.Count;$i++){
            $parent=$Tree[$i]
            if($live[$parent.processId] -ne $parent.created){$parent.ended=$true}
            if($parent.ended -and -not$parent.pin){continue}
            foreach($row in $all){if($row.ParentProcessId -eq $parent.processId -and $row.CreationDate -gt $parent.created){& $add $row}}
        }
        @($Tree.Values|Where-Object {-not$_.ended})
    }
    function Stop-TaskProcesses($Out,$Tree){
        $until=[DateTime]::UtcNow.AddSeconds(60)
        try{
            do{
                $targets=@(Get-TaskProcesses $Out $Tree)
                if($targets.Count -and [DateTime]::UtcNow -gt $until){throw 'Processes the task started kept appearing for 60 s of teardown: '+(@($targets|ForEach-Object {[string]$_.processId+' '+$_.image}) -join ', ')}
                $outcomes=@(Stop-RooIndustriesProcesses $targets 15000)
                $left=@($outcomes|Where-Object {$_.result -notin 'Stopped','Gone'})
                if($left.Count){throw 'Process '+$left[0].target.processId+' the task started did not stop: '+$left[0].result+' '+$left[0].code}
                foreach($outcome in $outcomes){$outcome.target.ended=$true}
            }while($targets.Count)
        }finally{foreach($entry in @($Tree.Values)){if($entry.pin){$entry.pin.Dispose()}}}
    }
    function Invoke-AsTask($Principal,[string]$Folder,[string]$Account,[Security.SecureString]$Password){
        $out=Join-Path $Folder ('task-'+[Guid]::NewGuid().ToString('N')+'.json')
        foreach($launched in 'both.ps1','bin\WideDataFolderTemp.dll'){Assert-RooIndustriesValidationScript (Join-Path $task $launched)}
        $arguments='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" "{1}" "{2}"' -f (Join-Path $task 'both.ps1'),$DotNetPath,$out
        if(-not$Account){Register-ScheduledTask -TaskName $taskName -Action (New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $arguments) -Principal $Principal -Force|Out-Null}
        $tree=[ordered]@{};$process=$null
        try{
            if($Account){
                $start=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'),$arguments)
                $start.UseShellExecute=$false;$start.LoadUserProfile=$true;$start.UserName=$Account;$start.Domain=$env:COMPUTERNAME;$start.Password=$Password;$start.WorkingDirectory=$task
                $process=[Diagnostics.Process]::Start($start)
            }else{Start-ScheduledTask -TaskName $taskName}
            $until=[DateTime]::UtcNow.AddSeconds(180)
            while(-not(Test-Path -LiteralPath $out) -and [DateTime]::UtcNow -lt $until){$null=Get-TaskProcesses $out $tree;Start-Sleep -Milliseconds 500}
        }finally{
            if($Account){try{Stop-TaskProcesses $out $tree}finally{if($process){$process.Dispose()}}}
            else{try{try{Stop-ScheduledTask -TaskName $taskName}finally{Stop-TaskProcesses $out $tree}}finally{Unregister-ScheduledTask -TaskName $taskName -Confirm:$false}}
        }
        if(-not(Test-Path -LiteralPath $out)){return @{ps=$null;cs=$null;temp=$null;user=$null;text='the task wrote no result in 180 s'}}
        $run=[IO.File]::ReadAllText($out)|ConvertFrom-Json
        try{$ps=$run.ps|ConvertFrom-Json}catch{$ps=[pscustomobject]@{crash=$run.ps}}
        return @{ps=$ps;cs=$run.cs;temp=$run.temp;user=$run.user;text=([IO.File]::ReadAllText($out))}
    }
    $levels=@(
        @{expect='accepted';name='no shared temp folder yet, with ProgramData, ALLUSERSPROFILE and SystemDrive in the environment pointing elsewhere';prepare={}}
        @{expect='refused';name='a shared temp folder standard users can change';prepare={New-Level $shared ($adminOnly+'(A;OICI;0x1301bf;;;BU)')}}
        @{expect='refused';name='a regular file where the shared temp folder goes';prepare={New-Level $sharedRoot $adminOnly;[IO.File]::WriteAllText($shared,$id)};after={[IO.File]::ReadAllText($shared) -ceq $id}}
        @{expect='refused';name='a linked RooIndustriesOptimizationSuite folder';prepare={$null=cmd /c mklink /J $sharedRoot $linkTarget};after={-not @(Get-ChildItem -LiteralPath $linkTarget -Force).Count}}
        @{expect='refused';name='a linked shared temp folder';prepare={New-Level $sharedRoot $adminOnly;$null=cmd /c mklink /J $shared $linkTarget};after={-not @(Get-ChildItem -LiteralPath $linkTarget -Force).Count}}
        @{expect='refused';name='a regular file named RooIndustriesOptimizationSuite';prepare={[IO.File]::WriteAllText($sharedRoot,$id)};after={[IO.File]::ReadAllText($sharedRoot) -ceq $id}}
        @{expect='accepted';name='a shared temp folder owned by TrustedInstaller and open only to administrators, SYSTEM and TrustedInstaller';prepare={New-Level $shared ($adminOnly+'(A;OICI;FA;;;'+$trustedInstaller+')');Set-Owner $shared $trustedInstaller}}
        @{expect='refused';name='a shared temp folder owned by the Users group';prepare={New-Level $shared $adminOnly;Set-Owner $shared 'S-1-5-32-545'}}
        @{expect='refused';name='a RooIndustriesOptimizationSuite folder owned by the Users group';prepare={New-Level $shared $adminOnly;Set-Owner $sharedRoot 'S-1-5-32-545'}}
        @{expect='refused';name='a RooIndustriesOptimizationSuite folder standard users can delete';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1200a9;;;BU)(A;;SD;;;BU)');New-Level $shared $adminOnly}}
        @{expect='refused';name='a RooIndustriesOptimizationSuite folder whose children standard users can delete';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1200e9;;;BU)');New-Level $shared $adminOnly}}
        @{expect='refused';name='a RooIndustriesOptimizationSuite folder whose permissions standard users can change';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1200a9;;;BU)(A;;WD;;;BU)');New-Level $shared $adminOnly}}
        @{expect='refused';name='a RooIndustriesOptimizationSuite folder standard users can take ownership of';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1200a9;;;BU)(A;;WO;;;BU)');New-Level $shared $adminOnly}}
        @{expect='refused';name='a RooIndustriesOptimizationSuite folder standard users fully control';prepare={New-Level $sharedRoot ($adminOnly+'(A;;GA;;;BU)');New-Level $shared $adminOnly}}
        @{expect='refused';name='an empty RooIndustriesOptimizationSuite folder standard users can add files to';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1200ab;;;BU)')};after={-not(Test-Path -LiteralPath $shared)}}
        @{expect='refused';name='an empty RooIndustriesOptimizationSuite folder standard users can add folders to';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1200ad;;;BU)')};after={-not(Test-Path -LiteralPath $shared)}}
        @{expect='refused';name='an empty RooIndustriesOptimizationSuite folder standard users can change the extended attributes of';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1200b9;;;BU)')};after={-not(Test-Path -LiteralPath $shared)}}
        @{expect='refused';name='an empty RooIndustriesOptimizationSuite folder standard users can delete the children of';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1200e9;;;BU)')};after={-not(Test-Path -LiteralPath $shared)}}
        @{expect='refused';name='an empty RooIndustriesOptimizationSuite folder standard users can change the attributes of';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1201a9;;;BU)')};after={-not(Test-Path -LiteralPath $shared)}}
        @{expect='refused';name='an empty RooIndustriesOptimizationSuite folder standard users can delete';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1300a9;;;BU)')};after={-not(Test-Path -LiteralPath $shared)}}
        @{expect='refused';name='an empty RooIndustriesOptimizationSuite folder standard users can change the permissions of';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1600a9;;;BU)')};after={-not(Test-Path -LiteralPath $shared)}}
        @{expect='refused';name='an empty RooIndustriesOptimizationSuite folder standard users can take ownership of';prepare={New-Level $sharedRoot ($adminOnly+'(A;;0x1a00a9;;;BU)')};after={-not(Test-Path -LiteralPath $shared)}}
        @{expect='refused';name='a shared temp folder whose new children standard users could change';prepare={New-Level $shared ($adminOnly+'(A;OICIIO;0x1301bf;;;BU)')}}
        @{expect='refused';name='a shared temp folder whose new children standard users would fully control, through a raw GenericAll ACE';prepare={New-Level $shared ($adminOnly+'(A;OICIIO;GA;;;BU)')};raw={(Get-Acl -LiteralPath $shared).Sddl -match '\(A;OICIIO;GA;;;BU\)'}}
        @{expect='refused';name='a shared temp folder whose new children standard users could write, through a raw GenericWrite ACE';prepare={New-Level $shared ($adminOnly+'(A;OICIIO;GW;;;BU)')};raw={(Get-Acl -LiteralPath $shared).Sddl -match '\(A;OICIIO;GW;;;BU\)'}}
        @{expect='accepted';name='a shared temp folder whose new children their creator controls, through a raw GenericAll ACE';prepare={New-Level $shared ($adminOnly+'(A;OICIIO;GA;;;CO)')};raw={(Get-Acl -LiteralPath $shared).Sddl -match '\(A;OICIIO;GA;;;CO\)'}}
        @{expect='refused';name='a shared temp folder standard users fully control';prepare={New-Level $shared ($adminOnly+'(A;;GA;;;BU)')}}
        @{expect='refused';name='a shared temp folder standard users can write to';prepare={New-Level $shared ($adminOnly+'(A;;GW;;;BU)')}}
    )
    foreach($level in $levels){
        Clear-Shared
        & $level.prepare
        $raw=if($level.raw){[bool](& $level.raw)}else{$true}
        $run=Invoke-Launchers
        $ps=Verdict $run.ps;$cs=Verdict $run.cs
        $kept=if($level.after){[bool](& $level.after)}else{$true}
        Check ($raw -and $ps -eq $level.expect -and $cs -eq $level.expect -and $kept) ('Both launchers have '+$level.expect+' '+$level.name+$(if($level.expect -eq 'refused'){', and leave it as it was'})) ('ps='+$ps+' cs='+$cs+' fixtureHeld='+$raw+' left='+$kept+' '+$run.text)
    }
    Clear-Shared
    $run=Invoke-Launchers
    Check ($run.ps.temp -eq $shared -and $run.cs.temp -eq $shared -and -not @(Get-ChildItem -LiteralPath $decoy -Force).Count) 'Both launchers resolve the shared temp folder to the same path, from ProgramData in the profile list rather than the environment, and leave the environment''s ProgramData empty' $run.text
    Clear-Shared
    $me=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $policy=Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction SilentlyContinue
    $limited='A helper either launcher starts without elevation keeps the user''s TEMP and creates no shared folder'
    $who=$me;$guard=$null
    if($policy.EnableLUA -eq 0 -or ($me.EndsWith('-500') -and $policy.FilterAdministratorToken -ne 1)){
        $guard=try{Assert-RooIndustriesDisposableMachine;$null}catch{$_.Exception.Message}
        if($guard){Check $false $limited ('Windows gives '+$me+' no non-elevated token here (UAC is off, or it is the built-in Administrator without Admin Approval Mode), and the check creates a temporary standard account to stand in for it only on a disposable machine. '+$guard)}
        else{
            $random=[byte[]]::new(32)
            $rng=[Security.Cryptography.RandomNumberGenerator]::Create()
            try{$rng.GetBytes($random)}finally{$rng.Dispose()}
            $password=ConvertTo-SecureString ('Wt!3'+[Convert]::ToBase64String($random)) -AsPlainText -Force
            [Array]::Clear($random,0,$random.Length)
            $made=Get-Date
            $account=New-LocalUser -Name $accountName -Password $password
            $users=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
            if(-not(Get-LocalGroupMember -SID $users|Where-Object {$_.SID -eq $account.SID})){Add-LocalGroupMember -SID $users -Member $account}
            $who=$account.SID.Value
            $limited+=' (shown with the temporary standard account '+$accountName+', because Windows gives '+$me+' no non-elevated token here)'
        }
    }
    if(-not$guard){
        if($account){
            $userOut=Join-Path $task 'standard-account'
            New-Level $userOut ('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;'+$who+')')
            $run=Invoke-AsTask $null $userOut $accountName $password
            $ownTemp=Join-Path ([string]@(Get-CimInstance Win32_UserProfile -Filter ("SID='"+$who+"'")|ForEach-Object LocalPath)[0]) 'AppData\Local\Temp'
            $own=Test-SameFolder $run.temp $ownTemp
            $run.text+=' profileTemp='+$ownTemp
        }else{$run=Invoke-AsTask (New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Limited) $fixture;$own=$true}
        Check ($run.user -eq $who -and $run.temp -and $own -and $run.ps.exit -eq 0 -and $run.ps.temp -eq $run.temp -and $run.cs.exit -eq 0 -and (Test-SameFolder $run.cs.temp $run.temp) -and -not $run.cs.refused -and -not(Test-Path -LiteralPath $sharedRoot)) $limited $run.text
    }
    Clear-Shared
    $run=Invoke-AsTask (New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest) $task
    Check ($run.user -eq 'S-1-5-18' -and (Verdict $run.ps) -eq 'accepted' -and $run.cs.refused -ceq 'The app could not use this Windows user''s AppData folder settings. Choose an existing local folder on a fixed drive outside Windows and the app''s install folder.') 'A helper the PowerShell launcher starts as SYSTEM gets the shared temp folder, and the C# launcher, which no SYSTEM process uses, refuses SYSTEM''s profile before it picks a temp folder' $run.text
    if($env:ROO_INDUSTRIES_WIDE_TEMP_HALT){[IO.File]::WriteAllText($env:ROO_INDUSTRIES_WIDE_TEMP_HALT+'.tmp',$id);[IO.File]::Move($env:ROO_INDUSTRIES_WIDE_TEMP_HALT+'.tmp',$env:ROO_INDUSTRIES_WIDE_TEMP_HALT);Start-Sleep -Seconds 3600;[Environment]::Exit(1)}
}catch{
    Check $false 'The check ran to the end' $_.Exception.Message
}finally{Remove-Run}
if(@($rows|Where-Object {-not $_.passed}).Count){exit 1}
