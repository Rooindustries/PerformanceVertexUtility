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
$shared=$null;$sharedRoot=$null;$claimed=$false;$password=$null;$profilePath=$null
$claimedFile=Join-Path $Journal 'claimed'
$accountName='RooIndustries'+$id.Substring(0,7)
function Save-Entry([string]$Name,[string[]]$Lines){Save-RooIndustriesFile (Join-Path $Journal $Name) ($Lines -join "`n")}
function Read-Entry([string]$Name){$file=Join-Path $Journal $Name;$final=if(Test-Path -LiteralPath $file){[IO.File]::ReadAllText($file)};$next=if(Test-Path -LiteralPath ($file+'.next') -PathType Leaf){[IO.File]::ReadAllText($file+'.next')};if($null -ne $next -and ($null -eq $final -or $next.StartsWith($final,[StringComparison]::Ordinal))){$next -split "`n"}elseif($null -ne $final){$final -split "`n"}}
function Test-PlainShared{(Get-RooIndustriesItemIdentity $sharedRoot) -and ([IO.File]::GetAttributes($sharedRoot) -band [IO.FileAttributes]'Directory,ReparsePoint') -eq [IO.FileAttributes]::Directory}
function Test-Claimable([string]$Path,[string]$Saved){
    $now=Get-RooIndustriesItemIdentity $Path
    if($Saved -and $Saved -cne $now){return $false}
    if($now -and $now -cin @(Read-Entry 'made')){return $true}
    if(-not $Recover){return $false}
    $absent=@(Read-Entry 'absent')
    $absent[0] -ceq $sharedRoot -and $absent[1] -ceq $Id -and $absent[2] -and ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]'Directory,ReparsePoint') -eq [IO.FileAttributes]::Directory -and [RooIndustriesOwnedItem]::Owner($Path) -in 'S-1-5-32-544','S-1-5-18' -and ($made=[IO.Directory]::GetCreationTimeUtc($Path)) -ge [DateTime]::Parse($absent[2],[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind) -and ($opened=@(Read-Entry 'opened')[0]) -and $made -le [DateTime]::Parse($opened,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).AddMinutes(10) -and (Test-Path -LiteralPath ($proof=Join-Path $Path ('wide-temp-check-'+$Id+'.made')) -PathType Leaf) -and [IO.File]::ReadAllText($proof) -ceq $Id
}
function Save-Claimed([switch]$Open){
    $entry=@(Read-Entry 'claimed');$stepOpen=$entry[2] -ceq 'started'
    $now=Get-RooIndustriesItemIdentity $sharedRoot;$kept=$entry[1]
    if(-not $now -or (($stepOpen -or $Recover) -and (Test-Claimable $sharedRoot $entry[1]))){$kept=$now}
    $nowTemp=if(Test-PlainShared){Get-RooIndustriesItemIdentity $shared}else{''};$keptTemp=$entry[3]
    if(-not $nowTemp -or (($stepOpen -or $Recover) -and (Test-Claimable $shared $entry[3]))){$keptTemp=$nowTemp}
    if($Open -and -not $stepOpen){Save-Entry 'opened' ([DateTime]::UtcNow.ToString('o'))}
    Save-Entry 'claimed' $shared,$kept,$(if($Open -or ($Recover -and $stepOpen)){'started'}else{''}),$keptTemp
}
$cases=@(@{name='wide';root=(Join-Path $fixture ($wideName+'\RooIndustriesOptimizationSuite'));temp='temp'},@{name='plain';root=(Join-Path $fixture 'plain\RooIndustriesOptimizationSuite');temp='temp'},@{name='plain without a temp folder';root=(Join-Path $fixture 'bare\RooIndustriesOptimizationSuite');temp='none'})
function Invoke-Helper($Case,[string]$Run=$id){
    if(Test-Path -LiteralPath $result){Remove-Item -LiteralPath $result -Force}
    New-Item -ItemType Directory -Force -Path (Split-Path $Case.root)|Out-Null
    Assert-RooIndustriesValidationScript (Join-Path $work 'bin\WideDataFolderTemp.dll')
    Save-Claimed -Open
    New-Proven $Run
    try{$env:ROO_INDUSTRIES_TEST_DATA_ROOT=$Case.root;$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$registryRoot;$env:ROO_INDUSTRIES_WIDE_TEMP_ID=$Run;$text=& $DotNetPath (Join-Path $work 'bin\WideDataFolderTemp.dll') (Join-Path $Source 'backend\scripts\Get-BugReportDiskKind.ps1') $result $Case.temp 2>&1|Out-String}
    finally{$env:ROO_INDUSTRIES_TEST_DATA_ROOT=$null;$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$null;$env:ROO_INDUSTRIES_WIDE_TEMP_ID=$null;Save-Claimed -Open;if($env:ROO_INDUSTRIES_WIDE_TEMP_HALT_AT -ceq 'helper'){[IO.File]::WriteAllText($env:ROO_INDUSTRIES_WIDE_TEMP_HALT+'.tmp',$id);[IO.File]::Move($env:ROO_INDUSTRIES_WIDE_TEMP_HALT+'.tmp',$env:ROO_INDUSTRIES_WIDE_TEMP_HALT);Start-Sleep -Seconds 3600;[Environment]::Exit(1)};Save-Claimed}
    if(Test-Path -LiteralPath $result){return [IO.File]::ReadAllText($result,[Text.Encoding]::UTF8)|ConvertFrom-Json}
    return [pscustomobject]@{crash=$text}
}
function Save-Made([string]$Made){Save-Entry 'made' (@(Read-Entry 'made')+$Made)}
function New-Level([string]$Path,[string]$Sddl){if(Get-RooIndustriesItemIdentity $Path){throw ($Path+' already exists, so the check did not adopt it.')};if(-not(Get-RooIndustriesItemIdentity (Split-Path $Path))){New-Level (Split-Path $Path) $Sddl};$security=[Security.AccessControl.DirectorySecurity]::new();$security.SetSecurityDescriptorSddlForm($Sddl);Save-Made ([RooIndustriesOwnedItem]::Create($Path,$security.GetSecurityDescriptorBinaryForm()))}
function New-File([string]$Path){$file=[IO.File]::Open($Path,'CreateNew');try{$file.Write([Text.Encoding]::ASCII.GetBytes($id),0,$id.Length)}finally{$file.Dispose()};Save-Made (Get-RooIndustriesItemIdentity $Path)}
function New-Junction([string]$Path,[string]$Target){$null=cmd /c mklink /J $Path $Target;if($LASTEXITCODE -ne 0){throw ('mklink could not link '+$Path+' to '+$Target)};Save-Made (Get-RooIndustriesItemIdentity $Path)}
function New-Proven([string]$Run){foreach($folder in $sharedRoot,$shared){try{Save-Made (New-RooIndustriesOwnedFolder $folder 'O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')}catch{if($_.Exception.GetBaseException().NativeErrorCode -ne 183){throw};return};[IO.File]::WriteAllText((Join-Path $folder ('wide-temp-check-'+$Run+'.made')),$Run)}}
function Test-SameFolder([string]$A,[string]$B){$fso=New-Object -ComObject Scripting.FileSystemObject;try{$fso.GetFolder($A).ShortPath -eq $fso.GetFolder($B).ShortPath}catch{$false}}
function Set-Owner([string]$Path,[string]$Sid){$null=icacls $Path /setowner ('*'+$Sid);if($LASTEXITCODE -ne 0){throw 'icacls could not give '+$Path+' to '+$Sid}}
function Remove-Unfollowed([string]$Path){
    $attributes=[IO.File]::GetAttributes($Path)
    if(($attributes -band [IO.FileAttributes]'ReadOnly,ReparsePoint') -eq [IO.FileAttributes]::ReadOnly){[IO.File]::SetAttributes($Path,$attributes -bxor [IO.FileAttributes]::ReadOnly)}
    if(-not($attributes -band [IO.FileAttributes]::Directory)){[IO.File]::Delete($Path);return}
    if(-not($attributes -band [IO.FileAttributes]::ReparsePoint)){foreach($child in [IO.Directory]::GetFileSystemEntries($Path)){Remove-Unfollowed $child}}
    [IO.Directory]::Delete($Path)
}
function Clear-Shared{
    Save-Claimed
    $entry=@(Read-Entry 'claimed');$now=Get-RooIndustriesItemIdentity $sharedRoot
    if($now -cne $entry[1] -or ($Recover -and $now -and -not(Test-Claimable $sharedRoot $entry[1]))){throw ($sharedRoot+' is not a folder this run recorded or made, so the check kept it and '+$claimedFile+'. Delete it if nothing else uses it, then try again.')}
    if($now -and (Test-PlainShared)){
        $proof='wide-temp-check-'+$Id+'.made'
        $other=@(Get-ChildItem -LiteralPath $sharedRoot -Force|Where-Object {$_.Name -ne (Split-Path $shared -Leaf) -and -not($_.Name -ceq $proof -and -not $_.PSIsContainer -and $Id.StartsWith([IO.File]::ReadAllText($_.FullName),[StringComparison]::Ordinal))}|ForEach-Object Name)
        if($other.Count){throw ($sharedRoot+' holds '+($other -join ', ')+', which this run did not make, so the check kept it and '+$claimedFile+'. Move those items out, then try again.')}
        $temp=Get-RooIndustriesItemIdentity $shared
        if($temp -and ($temp -cne $entry[3] -or ($Recover -and -not(Test-Claimable $shared $entry[3])))){throw ($shared+' is not a folder this run recorded or made, so the check kept it and '+$claimedFile+'. Delete it if nothing else uses it, then try again.')}
        if($temp){Remove-Unfollowed $shared}
        [IO.File]::Delete((Join-Path $sharedRoot $proof))
        [IO.Directory]::Delete($sharedRoot)
    }elseif($now){Remove-Unfollowed $sharedRoot}
    Save-Claimed
}
function Remove-Owned([string]$Name,[string]$Path,[string]$Label){
    $entry=@(Read-Entry $Name)
    $now=Get-RooIndustriesItemIdentity $Path
    if(-not $now){return}
    if($entry[0] -cne $Path -or $(if($entry[1]){$now -cne $entry[1]}else{-not(Test-RooIndustriesTrustedOwner $Path) -or @(Get-ChildItem -LiteralPath $Path -Force).Count})){Check $false ('The check removed its '+$Label) ($Path+' is not the folder this run made, so the check kept it and '+(Join-Path $Journal $Name)+'. Delete it if nothing else made it, then try again.');return}
    Remove-Unfollowed $Path
}
function Get-AccountProcesses([string]$Sid){
    foreach($process in @(Get-CimInstance Win32_Process|Where-Object ProcessId -gt 4)){
        try{$owner=Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid}
        catch{if(@(Get-CimInstance Win32_Process -Filter ('ProcessId='+$process.ProcessId)|Where-Object CreationDate -eq $process.CreationDate).Count){throw};continue}
        if($owner.ReturnValue -eq 0 -and $owner.Sid -eq $Sid){$process}
    }
}
function Verdict($Run){if($Run.refused -ceq $refusal){'refused'}elseif($Run.exit -eq 0 -and $Run.temp -eq $shared){'accepted'}else{'neither'}}
function Remove-Run{
    $runs={@(Get-CimInstance Win32_Process|Where-Object {$_.ProcessId -ne $PID -and $_.CommandLine -and ($_.CommandLine.Contains($task) -or $_.CommandLine.Contains($work))})}
    try{
        foreach($scheduled in @(Get-ScheduledTask -ErrorAction Stop|Where-Object TaskName -eq $taskName)){
            if(@($scheduled.Actions|Where-Object {-not($_.Arguments -and $_.Arguments.Contains((Join-Path $task 'both.ps1')))}).Count){Check $false 'The check removed its scheduled task' ($taskName+' does not run '+(Join-Path $task 'both.ps1')+', so the check kept it')}
            else{Stop-ScheduledTask -InputObject $scheduled;Unregister-ScheduledTask -InputObject $scheduled -Confirm:$false}
        }
    }catch{Check $false 'The check removed its scheduled task' ('it could not confirm no leftover scheduled task: '+$_.Exception.Message)}
    if($password){$password.Dispose()}
    $entry=@(Read-Entry 'account');$sid=$null;$user=$null
    try{
        if($entry.Count){
            if($entry[1] -cnotmatch '^S-1-5-21(-\d+){4}$'){$entry=@($entry[0])+@(Get-LocalUser|Where-Object {$_.Name -ceq $entry[0] -and $_.Description -ceq $Id}|ForEach-Object {$_.SID.Value})}
            if($entry[1] -cmatch '^S-1-5-21(-\d+){4}$'){$sid=$entry[1];$user=@(Get-LocalUser|Where-Object {$_.SID.Value -eq $sid})[0]}
            $foreign=@(Get-LocalUser|Where-Object {$_.Name -eq $entry[0] -and $_.SID.Value -ne $sid})
            if($foreign.Count){Check $false 'The check removed its standard account' ($entry[0]+' is the account '+$foreign[0].SID.Value+', not one this run created'+$(if($sid){' ('+$sid+')'})+', so the check left it alone')}
        }
    }catch{Check $false 'The check found its standard account' $_.Exception.Message}
    $stopped=$false
    try{
        $until=[DateTime]::UtcNow.AddSeconds(30)
        do{
            $found=@(& $runs)+@(if($sid){Get-AccountProcesses $sid})
            foreach($process in $found){Get-CimInstance Win32_Process -Filter ('ProcessId='+$process.ProcessId)|Where-Object CreationDate -eq $process.CreationDate|ForEach-Object {Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue}}
            if($found.Count){Start-Sleep -Milliseconds 500}
        }while($found.Count -and [DateTime]::UtcNow -lt $until)
        $stopped=-not(@(& $runs).Count -or ($sid -and @(Get-AccountProcesses $sid).Count))
    }catch{Check $false 'The check ended its processes' $_.Exception.Message}
    if($sid){
        $filter="SID='"+$sid+"'"
        try{
            $profilePath=[string]@(Get-CimInstance Win32_UserProfile -Filter $filter|ForEach-Object LocalPath)[0]
            if(-not $profilePath){$profilePath=$entry[2]}
            $clock=[Diagnostics.Stopwatch]::StartNew()
            while(@(Get-CimInstance Win32_UserProfile -Filter $filter|Where-Object Loaded).Count -and $clock.Elapsed.TotalSeconds -lt 90){Start-Sleep -Milliseconds 500}
            Get-CimInstance Win32_UserProfile -Filter $filter|Remove-CimInstance
        }catch{Check $false 'The check removed its standard account''s profile' $_.Exception.Message}
        try{
            if(@(Get-CimInstance Win32_UserProfile -Filter $filter).Count){Check $false 'The check removed its standard account' 'its profile is still there, so the account was kept for the next start to remove'}
            elseif($user){Remove-LocalUser -SID $user.SID}
        }catch{Check $false 'The check removed its standard account' $_.Exception.Message}
    }
    if($stopped){try{
        $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($registryRoot)
        if($key){
            try{$mark=$key.GetValue('RooIndustriesFixtureRun')}finally{$key.Dispose()}
            if($mark -ceq $id){[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($registryRoot,$false)}
            else{Check $false 'The check removed its registry key' ('HKLM\'+$registryRoot+' does not carry this run''s mark, so the check kept it')}
        }
    }catch{Check $false 'The check removed its registry key' $_.Exception.Message}}
    if(-not $stopped){Check $false 'The check removed its registry key, shared folder, data folder and task folder' ('processes it started are still running, so the check kept those folders, the registry key and '+$Journal+'.')}
    else{
        try{if($claimed){Clear-Shared;[IO.File]::Delete($claimedFile)}}catch{Check $false 'The check removed its shared folder' $_.Exception.Message}
        try{Remove-Owned 'fixture' $fixture 'data folder'}catch{Check $false 'The check removed its data folder' $_.Exception.Message}
        try{Remove-Owned 'task' $task 'task folder'}catch{Check $false 'The check removed its task folder' $_.Exception.Message}
    }
    try{
        $left=@($(if(Test-Path -LiteralPath ('HKLM:\'+$registryRoot)){'registry key'}),$(if(Test-Path -LiteralPath $fixture){'data folder'}),$(if(Test-Path -LiteralPath $task){'task folder'}),$(if($claimed -and (Get-RooIndustriesItemIdentity $sharedRoot)){'shared folder'}),$(try{if(@(Get-ScheduledTask -ErrorAction Stop|Where-Object TaskName -eq $taskName).Count){'scheduled task'}}catch{'a scheduled task it could not rule out: '+$_.Exception.Message}),$(if($sid -and @(Get-AccountProcesses $sid).Count){'processes of '+$sid}),$(if($sid -and @(Get-LocalUser|Where-Object {$_.SID.Value -eq $sid}).Count){'standard account '+$sid}),$(if($sid -and @(Get-CimInstance Win32_UserProfile -Filter $filter).Count){'profile of '+$sid}),$(if($profilePath -and (Test-Path -LiteralPath $profilePath)){'profile folder '+$profilePath}),$(if((& $runs).Count){'processes of its scheduled task'}))|Where-Object {$_}
        Check (-not $left.Count) 'The check removed its data folder, registry key, scheduled task, shared folder and any standard account, its processes and its profile' ($left -join ', ')
        if($entry.Count){
            'Local accounts after cleanup: '+(@(Get-LocalUser|ForEach-Object Name) -join ', ')
            'User profiles after cleanup: '+(@(Get-CimInstance Win32_UserProfile|Where-Object {-not $_.Special}|ForEach-Object LocalPath) -join ', ')
        }
    }catch{Check $false 'The check listed what it left behind' $_.Exception.Message}
    Save-RooIndustriesFile (Join-Path $OutDir 'result.json') ($rows|ConvertTo-Json -Depth 4)
}
if($Recover){
    $entry=@(Read-Entry 'claimed');if($entry.Count -and $entry[0]){$shared=$entry[0];$sharedRoot=Split-Path $shared;$claimed=$true}
    $entry=@(Read-Entry 'fixture')
    if($entry.Count){$fixture=$entry[0];if(-not $fixture.EndsWith('\roo-industries-wide-temp-'+$Id,[StringComparison]::Ordinal)){throw ((Join-Path $Journal 'fixture')+' does not name this run''s data folder, so the check changed nothing.')}}
    $entry=@(if(Test-Path -LiteralPath (Join-Path $Journal 'runner') -PathType Leaf){[IO.File]::ReadAllText((Join-Path $Journal 'runner')) -split "`n"})
    if($entry.Count){if($entry.Count -ne 2 -or -not $entry[0] -or $entry[1] -cne $Id){throw ((Join-Path $Journal 'runner')+' does not name this run''s runner folder, so the check changed nothing.')};$work=$entry[0]}
    Remove-Run
    if(@($rows|Where-Object {-not $_.passed}).Count){exit 1}
    exit 0
}
$started=$false;$refused=$false
try{
    if(Get-ChildItem -LiteralPath $Journal -Force|Where-Object {$_.Name -notin 'out','id','sddl','aside'}){$refused=$true;throw ($Journal+' holds an earlier run''s entries, so the check changed nothing. Run backend\scripts\Test-WideDataFolderTemp.ps1 to put back what that run changed.')}
    if([Text.Encoding]::Default.GetString([Text.Encoding]::Default.GetBytes($wideName)) -ceq $wideName){throw 'The language Windows uses for non-Unicode programs can spell the data folder name, so this PC cannot show the failure.'}
    if(@('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'|Where-Object {Test-Path -LiteralPath (Join-Path $_ '{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1')}).Count){throw 'Roo Industries Optimization Suite is installed here and can create the shared helper folder while the check runs; run the check on a PC without it.'}
    $standIn=Test-RooIndustriesStandInAccount
    if(Test-Path -LiteralPath ('HKLM:\'+$registryRoot)){throw ('HKLM\'+$registryRoot+' already exists, so the check did not adopt it.')}
    New-Item -ItemType Directory -Path $work|Out-Null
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
if (first.GetType().GetProperty("refused") is not null) { File.WriteAllText(args[1], JsonSerializer.Serialize(new { root, first })); return; }
var shared = RuntimeEnvironment.SharedTempFolder;
var tag = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_WIDE_TEMP_ID")!;
if (!File.Exists(Path.Combine(shared, "wide-temp-check-" + tag + ".made"))) { File.WriteAllText(args[1], JsonSerializer.Serialize(new { root, first })); return; }
var squat = new DirectorySecurity();
squat.SetSecurityDescriptorSddlForm("O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;BU)");
new DirectoryInfo(shared).SetAccessControl(squat);
File.WriteAllText(args[1], JsonSerializer.Serialize(new { root, first, second = Launch() }));
'@)
    Assert-RooIndustriesValidationScript (Join-Path $work 'WideDataFolderTemp.csproj')
    Save-Entry 'runner' $work,$Id
    $build=& $DotNetPath build (Join-Path $work 'WideDataFolderTemp.csproj') -c Release -o (Join-Path $work 'bin') -p:GovernorTestHooks=true --nologo 2>&1|Out-String
    if($LASTEXITCODE -ne 0){[IO.File]::WriteAllText((Join-Path $OutDir 'build.log'),$build);throw 'The helper runner did not build; see build.log'}
    Assert-RooIndustriesValidationScript (Join-Path $work 'bin\WideDataFolderTemp.dll')
    $null=& $DotNetPath (Join-Path $work 'bin\WideDataFolderTemp.dll') '-' $result 'path'
    $shared=[IO.File]::ReadAllText($result);$sharedRoot=Split-Path $shared
    if(Get-RooIndustriesItemIdentity $sharedRoot){throw ('The shared helper folder '+$sharedRoot+' already exists, and the check does not reuse it. Move it away, then try again.')}
    $started=$true
    Save-Entry 'absent' $sharedRoot,$Id,([DateTime]::UtcNow.ToString('o'))
    if(Get-RooIndustriesItemIdentity $fixture){throw ($fixture+' already exists, and the check does not reuse it. Move it away, then try again.')}
    Save-Entry 'fixture' $fixture
    New-Item -ItemType Directory -Path $fixture|Out-Null
    Save-Entry 'fixture' $fixture,(Get-RooIndustriesItemIdentity $fixture)
    [IO.File]::WriteAllText((Join-Path $fixture 'roo-industries-fixture.marker'),$id)
    Save-Entry 'claimed' $shared,'';$claimed=$true
    $key=[Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($registryRoot);try{$key.SetValue('RooIndustriesFixtureRun',$id)}finally{$key.Dispose()}
    foreach($case in $cases){
        $run=Invoke-Helper $case
        $text=$run|ConvertTo-Json -Compress -Depth 4
        $madeSd=[Security.AccessControl.DirectorySecurity]::new()
        if($run.first.made){$madeSd.SetSecurityDescriptorSddlForm($run.first.made)}
        $others=@($madeSd.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.IdentityReference.Value -notin 'S-1-5-18','S-1-5-32-544'})
        Check ($run.root -eq $case.root -and $run.first.exit -eq 0 -and $run.first.output -and -not $run.first.error) ('With the '+$case.name+' data folder, a helper the app starts compiles its C# and runs') $text
        Check ($run.first.temp -eq $shared -and $run.first.made -and $madeSd.AreAccessRulesProtected -and $madeSd.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' -and -not $others.Count) ('With the '+$case.name+' data folder, that helper gets the shared temp folder, owned by Administrators and open only to administrators and SYSTEM') $text
        Check ($run.second.refused -ceq ('Another account created or can change '+$shared+', so the app did not use it for its helpers'' temporary files. Delete that folder, then try again.')) ('With the '+$case.name+' data folder, once standard users can change the shared temp folder, the same app refuses its next helper with a plain message') $text
        Check ((Get-Acl -LiteralPath $shared).Sddl -match ';;;BU\)') ('With the '+$case.name+' data folder, the app leaves that folder as it found it')
        $claimedNow=@(Read-Entry 'claimed')
        Check ($claimedNow[1] -and $claimedNow[1] -ceq (Get-RooIndustriesItemIdentity $sharedRoot) -and $claimedNow[3] -ceq (Get-RooIndustriesItemIdentity $shared)) ('With the '+$case.name+' data folder, the check records the shared folders the app made, so it can remove them')
        Clear-Shared
    }
    if(Get-RooIndustriesItemIdentity $task){throw ($task+' already exists, and the check does not reuse it. Move it away, then try again.')}
    Save-Entry 'task' $task
    Save-Entry 'task' $task,(New-RooIndustriesOwnedFolder $task 'O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)')
    $null=Get-RooIndustriesLimitedHelper $task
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
Add-Type -Path (Join-Path $PSScriptRoot 'limited-helper.dll')
[RooIndustriesJobChild]::ContainSelf()
$ps=& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'launch.ps1') (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1') ($Out+'.child') 2>&1|Out-String
$null=& $DotNet (Join-Path $PSScriptRoot 'bin\WideDataFolderTemp.dll') (Join-Path $PSScriptRoot 'quiet.ps1') ($Out+'.cs') 'launch' 2>&1
$cs=if(Test-Path -LiteralPath ($Out+'.cs')){([IO.File]::ReadAllText($Out+'.cs')|ConvertFrom-Json).first}
[IO.File]::WriteAllText($Out+'.tmp',(@{ps=$ps;cs=$cs;temp=$env:TEMP;user=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}|ConvertTo-Json -Compress -Depth 4));[IO.File]::Move($Out+'.tmp',$Out)
'@)
    $parentTemp=Join-Path $fixture 'parent-temp'
    $linkTarget=Join-Path $fixture 'link-target'
    $decoy=Join-Path $fixture 'decoy-programdata'
    New-Item -ItemType Directory -Path $parentTemp,$linkTarget,$decoy|Out-Null
    $refusal='Another account created or can change '+$shared+', so the app did not use it for its helpers'' temporary files. Delete that folder, then try again.'
    $adminOnly='O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
    $trustedInstaller='S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    function Invoke-Launchers([string]$Run=$id){
        $out=Join-Path $fixture ('child-'+[Guid]::NewGuid().ToString('N')+'.txt')
        $saved=$env:TEMP,$env:TMP,$env:ProgramData,$env:ALLUSERSPROFILE,$env:SystemDrive
        try{
            $env:TEMP=$parentTemp;$env:TMP=$parentTemp;$env:ProgramData=$decoy;$env:ALLUSERSPROFILE=$decoy;$env:SystemDrive=$decoy
            Save-Claimed -Open
            New-Proven $Run
            Assert-RooIndustriesValidationScript (Join-Path $task 'launch.ps1')
            $ps=& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $task 'launch.ps1') (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1') $out 2>&1|Out-String
            $cs=Invoke-Helper @{root=(Join-Path $fixture 'launch\RooIndustriesOptimizationSuite');temp='launch'} $Run
        }finally{$env:TEMP,$env:TMP,$env:ProgramData,$env:ALLUSERSPROFILE,$env:SystemDrive=$saved;Save-Claimed}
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
        foreach($entry in @($Tree.Values)){if($live[$entry.processId] -ne $entry.created){$entry.ended=$true}}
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
    function Invoke-AsTask($Principal,[string]$Folder,[string]$Account,[Security.SecureString]$Password,[switch]$Halt){
        $out=Join-Path $Folder ('task-'+[Guid]::NewGuid().ToString('N')+'.json')
        foreach($launched in 'both.ps1','bin\WideDataFolderTemp.dll','limited-helper.dll'){Assert-RooIndustriesValidationScript (Join-Path $task $launched)}
        $arguments='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" "{1}" "{2}"' -f (Join-Path $task 'both.ps1'),$DotNetPath,$out
        if(-not$Account){Register-ScheduledTask -TaskName $taskName -Action (New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $arguments) -Principal $Principal|Out-Null}
        $tree=[ordered]@{};$process=$null
        Save-Claimed -Open
        try{
            if($Principal.UserId -ceq 'SYSTEM'){New-Proven $id}
            if($Account){
                $start=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'),$arguments)
                $start.UseShellExecute=$false;$start.LoadUserProfile=$true;$start.UserName=$Account;$start.Domain=$env:COMPUTERNAME;$start.Password=$Password;$start.WorkingDirectory=$task
                $process=[Diagnostics.Process]::Start($start)
            }else{Start-ScheduledTask -TaskName $taskName}
            $until=[DateTime]::UtcNow.AddSeconds(180)
            while(-not(Test-Path -LiteralPath $out) -and [DateTime]::UtcNow -lt $until){$null=Get-TaskProcesses $out $tree;Start-Sleep -Milliseconds 500}
        }finally{
            try{
                if($Account){try{Stop-TaskProcesses $out $tree}finally{if($process){$process.Dispose()}}}
                else{try{try{Stop-ScheduledTask -TaskName $taskName}finally{Stop-TaskProcesses $out $tree}}finally{Unregister-ScheduledTask -TaskName $taskName -Confirm:$false}}
                if($Halt){Save-Claimed -Open;[IO.File]::WriteAllText($env:ROO_INDUSTRIES_WIDE_TEMP_HALT+'.tmp',$id);[IO.File]::Move($env:ROO_INDUSTRIES_WIDE_TEMP_HALT+'.tmp',$env:ROO_INDUSTRIES_WIDE_TEMP_HALT);Start-Sleep -Seconds 3600;[Environment]::Exit(1)}
            }finally{Save-Claimed}
        }
        if(-not(Test-Path -LiteralPath $out)){return @{ps=$null;cs=$null;temp=$null;user=$null;text='the task wrote no result in 180 s'}}
        $run=[IO.File]::ReadAllText($out)|ConvertFrom-Json
        try{$ps=$run.ps|ConvertFrom-Json}catch{$ps=[pscustomobject]@{crash=$run.ps}}
        return @{ps=$ps;cs=$run.cs;temp=$run.temp;user=$run.user;text=([IO.File]::ReadAllText($out))}
    }
    $levels=@(
        @{expect='accepted';name='an administrator-only shared temp folder the check made, with ProgramData, ALLUSERSPROFILE and SystemDrive in the environment pointing elsewhere';prepare={}}
        @{expect='refused';name='a shared temp folder standard users can change';prepare={New-Level $shared ($adminOnly+'(A;OICI;0x1301bf;;;BU)')}}
        @{expect='refused';name='a regular file where the shared temp folder goes';prepare={New-Level $sharedRoot $adminOnly;New-File $shared};after={[IO.File]::ReadAllText($shared) -ceq $id}}
        @{expect='refused';name='a linked RooIndustriesOptimizationSuite folder';prepare={New-Junction $sharedRoot $linkTarget};after={-not @(Get-ChildItem -LiteralPath $linkTarget -Force).Count}}
        @{expect='refused';name='a linked shared temp folder';prepare={New-Level $sharedRoot $adminOnly;New-Junction $shared $linkTarget};after={-not @(Get-ChildItem -LiteralPath $linkTarget -Force).Count}}
        @{expect='refused';name='a regular file named RooIndustriesOptimizationSuite';prepare={New-File $sharedRoot};after={[IO.File]::ReadAllText($sharedRoot) -ceq $id}}
        @{expect='accepted';name='a shared temp folder owned by TrustedInstaller and open only to administrators, SYSTEM and TrustedInstaller';prepare={New-Level $shared ($adminOnly+'(A;OICI;FA;;;'+$trustedInstaller+')');Set-Owner $shared $trustedInstaller}}
        @{expect='refused';name='a shared temp folder owned by the Users group';prepare={New-Level $shared $adminOnly;Save-Claimed;Set-Owner $shared 'S-1-5-32-545'}}
        @{expect='refused';name='a RooIndustriesOptimizationSuite folder owned by the Users group';prepare={New-Level $shared $adminOnly;Save-Claimed;Set-Owner $sharedRoot 'S-1-5-32-545'}}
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
        Save-Claimed -Open
        try{& $level.prepare}finally{Save-Claimed}
        $raw=if($level.raw){[bool](& $level.raw)}else{$true}
        $run=Invoke-Launchers
        $proven=-not @(@((Get-RooIndustriesItemIdentity $sharedRoot),$(if(Test-PlainShared){Get-RooIndustriesItemIdentity $shared}))|Where-Object {$_ -and $_ -cnotin @(Read-Entry 'made')}).Count
        $ps=Verdict $run.ps;$cs=Verdict $run.cs
        $kept=if($level.after){[bool](& $level.after)}else{$true}
        Check ($proven -and $raw -and $ps -eq $level.expect -and $cs -eq $level.expect -and $kept) ('Both launchers have '+$level.expect+' '+$level.name+$(if($level.expect -eq 'refused'){', and leave it as it was'})+', and the check records that it made that fixture, so recovery can remove it') ('ps='+$ps+' cs='+$cs+' fixtureHeld='+$raw+' left='+$kept+' madeRecorded='+$proven+' '+$run.text)
    }
    Clear-Shared
    $run=Invoke-Launchers
    Check ($run.ps.temp -eq $shared -and $run.cs.temp -eq $shared -and -not @(Get-ChildItem -LiteralPath $decoy -Force).Count) 'Both launchers resolve the shared temp folder to the same path, from ProgramData in the profile list rather than the environment, and leave the environment''s ProgramData empty' $run.text
    Clear-Shared
    $canary=Join-Path $fixture 'canary'
    New-Item -ItemType Directory -Path $canary|Out-Null
    [IO.File]::WriteAllText((Join-Path $canary 'kept'),$id)
    Save-Claimed -Open
    try{New-Level $shared $adminOnly;$null=cmd /c mklink /J (Join-Path $shared 'link') $canary;$linked=$LASTEXITCODE -eq 0}finally{Save-Claimed}
    Clear-Shared
    Check ($linked -and (Test-Path -LiteralPath (Join-Path $canary 'kept')) -and -not(Test-Path -LiteralPath $sharedRoot)) 'The check deletes a junction inside the shared temp folder without following it'
    $swaps=foreach($swap in $shared,$sharedRoot){
        Clear-Shared
        $copy=$swap+'.copy';$copyTemp=$(if($swap -ceq $sharedRoot){Join-Path $copy (Split-Path $shared -Leaf)}else{$copy});$copyId=$null
        try{
            Save-Claimed -Open
            try{New-Level $sharedRoot $adminOnly;New-Level $shared $adminOnly;Save-Claimed -Open;New-Level $copy $adminOnly;$copyId=Get-RooIndustriesItemIdentity $copy;if($copyTemp -cne $copy){New-Level $copyTemp $adminOnly};[IO.File]::WriteAllText((Join-Path $copyTemp 'keep.txt'),$id);Remove-Unfollowed $swap;[IO.Directory]::Move($copy,$swap)}finally{Save-Claimed}
            $text=try{Clear-Shared;'it removed '+$swap}catch{$_.Exception.Message}
            @{text=$text;held=$text.Contains($swap+' is not a folder this run recorded or made') -and (Get-RooIndustriesItemIdentity $swap) -ceq $copyId -and (Test-Path -LiteralPath (Join-Path $shared 'keep.txt') -PathType Leaf) -and [IO.File]::ReadAllText((Join-Path $shared 'keep.txt')) -ceq $id}
        }finally{foreach($left in $copy,$swap){if($copyId -and (Get-RooIndustriesItemIdentity $left) -ceq $copyId){Remove-Unfollowed $left}};Clear-Shared}
    }
    Check (@($swaps).Count -eq 2 -and -not @($swaps|Where-Object {-not $_.held}).Count) 'The check keeps and names a shared temp folder, or a RooIndustriesOptimizationSuite folder, that an administrator swapped in during an open step after the run recorded it' (@($swaps|ForEach-Object {$_.text}) -join ' ')
    Clear-Shared
    Save-Claimed -Open
    try{$null=New-RooIndustriesOwnedFolder $sharedRoot $adminOnly;$null=New-RooIndustriesOwnedFolder $shared $adminOnly;[IO.File]::WriteAllText((Join-Path $shared 'keep.txt'),$id)}finally{Save-Claimed}
    $text=try{Clear-Shared;'it removed '+$shared}catch{$_.Exception.Message}
    Check ($text.Contains($sharedRoot+' is not a folder this run recorded or made') -and (Test-Path -LiteralPath (Join-Path $shared 'keep.txt') -PathType Leaf)) 'The check keeps and names shared folders an administrator made while its step was open, though their owner is trusted' $text
    foreach($folder in $sharedRoot,$shared){Save-Made (Get-RooIndustriesItemIdentity $folder)}
    Save-Claimed -Open;Save-Claimed;Clear-Shared
    function Invoke-Recovery([string]$When){
        $base=Join-Path $fixture ('recover-'+$When)
        $madeRoot=Join-Path $base 'RooIndustriesOptimizationSuite';$madeTemp=Join-Path $madeRoot 'temp';$madeJournal=Join-Path $base 'journal'
        New-Item -ItemType Directory -Path $madeJournal|Out-Null
        New-Level $madeRoot $adminOnly;New-Level $madeTemp $adminOnly;if($When -cin 'owner','made'){Set-Owner $madeRoot 'S-1-5-32-545'}elseif($When -ceq 'extra'){[IO.File]::WriteAllText((Join-Path $madeRoot 'extra.txt'),'x')}
        $at=[IO.Directory]::GetCreationTimeUtc($madeRoot);[IO.Directory]::SetCreationTimeUtc($madeTemp,$at)
        $madeId=[Guid]::NewGuid().ToString('N')
        if($When -ceq 'made'){Save-RooIndustriesFile (Join-Path $madeJournal 'made') ((Get-RooIndustriesItemIdentity $madeRoot)+"`n"+(Get-RooIndustriesItemIdentity $madeTemp))}
        if($When -cnotin 'unproven','recorded','made'){foreach($proven in $(if($When -ceq 'replacedTemp'){$madeRoot}else{$madeRoot,$madeTemp})){[IO.File]::WriteAllText((Join-Path $proven ('wide-temp-check-'+$madeId+'.made')),$(if($When -ceq 'foreign'){[Guid]::NewGuid().ToString('N')}elseif($When -ceq 'partial'){$madeId.Substring(0,16)}else{$madeId}))}}
        Save-RooIndustriesFile (Join-Path $madeJournal 'claimed') ($madeTemp+"`n"+$(if($When -cin 'recorded','foreign','closed','replacedTemp','copiedTemp','made'){(Get-RooIndustriesItemIdentity $madeRoot)+"`n`n"+(Get-RooIndustriesItemIdentity $madeTemp)}else{"`nstarted`n"}))
        if($When -ceq 'copiedTemp'){$copy=$madeTemp+'.copy';New-Level $copy $adminOnly;foreach($name in ('wide-temp-check-'+$madeId+'.made'),'keep.txt'){[IO.File]::WriteAllText((Join-Path $copy $name),$madeId)};Remove-Unfollowed $madeTemp;[IO.Directory]::Move($copy,$madeTemp);[IO.Directory]::SetCreationTimeUtc($madeTemp,$at)}
        if($When -ceq 'late'){$opened=$at.AddMinutes(-10).AddTicks(-1);$at=$at.AddMinutes(-11)}else{$opened=$at}
        Save-RooIndustriesFile (Join-Path $madeJournal 'opened') ($opened.ToString('o'))
        if($When -cne 'unrecorded'){Save-RooIndustriesFile (Join-Path $madeJournal 'absent') ($madeRoot+"`n"+$madeId+"`n"+$(if($When -ceq 'before'){$at.AddTicks(1)}else{$at}).ToString('o'))}
        if($When -ceq 'pending'){[IO.File]::WriteAllText((Join-Path $madeJournal 'runner.next'),'')}
        $identities=(Get-RooIndustriesItemIdentity $madeRoot)+(Get-RooIndustriesItemIdentity $madeTemp)
        $helper=if($When -ceq 'after'){$runner=Join-Path $base 'runner';Save-RooIndustriesFile (Join-Path $madeJournal 'runner') ($runner+"`n"+$madeId);Start-Process (Join-Path $PSHOME 'powershell.exe') ('-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 300 #'+$runner+'"') -WindowStyle Hidden -PassThru}
        try{
            $alive=$helper -and -not $helper.HasExited
            $exits=[Collections.Generic.List[int]]::new();$text=-join(1..$(if($When -ceq 'late'){2}else{1})|ForEach-Object {& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -Source $Source -OutDir $madeJournal -Id $madeId -Journal $madeJournal -Recover 2>&1|Out-String;$exits.Add($LASTEXITCODE)})
            $stopped=$alive -and $helper.HasExited
        }finally{if($helper){if(-not $helper.HasExited){$helper.Kill()};$helper.Dispose()}}
        @{exit=($exits|Measure-Object -Minimum).Minimum;text=$text;stopped=$stopped;gone=-not(Test-Path -LiteralPath $madeRoot) -and -not(Test-Path -LiteralPath (Join-Path $madeJournal 'claimed'));kept=$identities -ceq (Get-RooIndustriesItemIdentity $madeRoot)+(Get-RooIndustriesItemIdentity $madeTemp) -and (Test-Path -LiteralPath (Join-Path $madeJournal 'claimed')) -and $text.Contains($(if($When -ceq 'extra'){$madeRoot+' holds extra.txt, which this run did not make'}else{$(if($When -cin 'replacedTemp','copiedTemp'){$madeTemp}else{$madeRoot})+' is not a folder this run recorded or made'}))}
    }
    $adopted=@((Invoke-Recovery 'after'),(Invoke-Recovery 'closed'),(Invoke-Recovery 'made'),(Invoke-Recovery 'pending'))
    Check (-not @($adopted|Where-Object {$_.exit -ne 0 -or -not $_.gone}).Count) 'Recovery removes the shared folders a run stopped inside the app''s helper left unrecorded, when the run recorded that folder absent, the folders were made after it started and they hold the proof the run wrote when it made them, also when the run recorded them and stopped after its step closed, and removes fixtures the run recorded making, though standard users own them and they hold no proof, and is not blocked by a runner record the stopped run never finished writing' (@($adopted|ForEach-Object {$_.text}) -join ' ')
    Check $adopted[0].stopped 'Recovery stops a helper still running from the runner folder the stopped run recorded, though recovery writes its results elsewhere' $adopted[0].text
    $keptRuns=@((Invoke-Recovery 'before'),(Invoke-Recovery 'late'),(Invoke-Recovery 'unrecorded'),(Invoke-Recovery 'unproven'),(Invoke-Recovery 'replacedTemp'),(Invoke-Recovery 'copiedTemp'),(Invoke-Recovery 'foreign'),(Invoke-Recovery 'partial'),(Invoke-Recovery 'owner'),(Invoke-Recovery 'extra'),(Invoke-Recovery 'recorded'))
    Check (-not @($keptRuns|Where-Object {$_.exit -eq 0 -or -not $_.kept}).Count) 'Recovery keeps and names an unrecorded shared folder made before the run started, more than 10 minutes after its helper step opened (on two passes), one the run never recorded absent, one made in time with no proof from the run, with that proof missing from its temp folder, one whose recorded temp folder was swapped for a copy holding that proof, or with a proof naming another run or only part of its id, one standard users own, one holding an item the run did not make, and one a closed step recorded without that proof' (@($keptRuns|ForEach-Object {$_.text}) -join ' ')
    Clear-Shared
    $madeId=[Guid]::NewGuid().ToString('N');$madeJournal=Join-Path $fixture 'recover-existing'
    New-Item -ItemType Directory -Path $madeJournal|Out-Null
    foreach($entry in @{name='absent';text=$sharedRoot+"`n"+$madeId+"`n"+[DateTime]::UtcNow.ToString('o')},@{name='opened';text=[DateTime]::UtcNow.ToString('o')},@{name='claimed';text=$shared+"`n`nstarted`n"}){Save-RooIndustriesFile (Join-Path $madeJournal $entry.name) $entry.text}
    Save-Claimed -Open
    try{New-Level $sharedRoot $adminOnly;New-Level $shared $adminOnly;[IO.File]::WriteAllText((Join-Path $shared 'keep.txt'),$madeId)}finally{Save-Claimed}
    $identities=(Get-RooIndustriesItemIdentity $sharedRoot)+(Get-RooIndustriesItemIdentity $shared)
    $run=Invoke-Launchers $madeId
    $text=& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -Source $Source -OutDir $madeJournal -Id $madeId -Journal $madeJournal -Recover 2>&1|Out-String;$exit=$LASTEXITCODE
    Check ($exit -ne 0 -and (Verdict $run.ps) -eq 'accepted' -and (Verdict $run.cs) -eq 'accepted' -and $identities -ceq (Get-RooIndustriesItemIdentity $sharedRoot)+(Get-RooIndustriesItemIdentity $shared) -and (Test-Path -LiteralPath (Join-Path $shared 'keep.txt') -PathType Leaf) -and [IO.File]::ReadAllText((Join-Path $shared 'keep.txt')) -ceq $madeId -and $text.Contains($sharedRoot+' is not a folder this run recorded or made')) 'Recovery keeps and names administrator-only shared folders that already existed when both launchers of the stopped run used them' ('exit='+$exit+' '+$run.text+' '+$text)
    Clear-Shared
    $me=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $limited='A helper either launcher starts without elevation keeps the user''s TEMP and creates no shared folder'
    $who=$me
    if($standIn){
        $random=[byte[]]::new(32)
        $rng=[Security.Cryptography.RandomNumberGenerator]::Create()
        try{$rng.GetBytes($random)}finally{$rng.Dispose()}
        $password=ConvertTo-SecureString ('Wt!3'+[Convert]::ToBase64String($random)) -AsPlainText -Force
        [Array]::Clear($random,0,$random.Length)
        if(@(Get-LocalUser|Where-Object Name -eq $accountName).Count){throw ($accountName+' already exists, so the check did not create its standard account.')}
        Save-Entry 'account' $accountName
        $account=New-LocalUser -Name $accountName -Password $password -Description $Id
        Save-Entry 'account' $accountName,$account.SID.Value
        $users=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
        if(-not(Get-LocalGroupMember -SID $users|Where-Object {$_.SID -eq $account.SID})){Add-LocalGroupMember -SID $users -Member $account}
        $who=$account.SID.Value
        $limited+=' (shown with the temporary standard account '+$accountName+', because Windows gives '+$me+' no non-elevated token here)'
        $userOut=Join-Path $task 'standard-account'
        New-Level $userOut ('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;'+$who+')')
        $run=Invoke-AsTask $null $userOut $accountName $password
        $userProfile=[string]@(Get-CimInstance Win32_UserProfile -Filter ("SID='"+$who+"'")|ForEach-Object LocalPath)[0]
        Save-Entry 'account' $accountName,$who,$userProfile
        $ownTemp=Join-Path $userProfile 'AppData\Local\Temp'
        $own=Test-SameFolder $run.temp $ownTemp
        $run.text+=' profileTemp='+$ownTemp
    }else{$run=Invoke-AsTask (New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Limited) $fixture;$own=$true}
    Check ($run.user -eq $who -and $run.temp -and $own -and $run.ps.exit -eq 0 -and $run.ps.temp -eq $run.temp -and $run.cs.exit -eq 0 -and (Test-SameFolder $run.cs.temp $run.temp) -and -not $run.cs.refused -and -not(Test-Path -LiteralPath $sharedRoot)) $limited $run.text
    Clear-Shared
    $run=Invoke-AsTask (New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest) $task -Halt:($env:ROO_INDUSTRIES_WIDE_TEMP_HALT_AT -ceq 'task')
    Check ($run.user -eq 'S-1-5-18' -and (Verdict $run.ps) -eq 'accepted' -and $run.cs.refused -ceq 'The app could not use this Windows user''s AppData folder settings. Choose an existing local folder on a fixed drive outside Windows and the app''s install folder.') 'A helper the PowerShell launcher starts as SYSTEM gets the shared temp folder, and the C# launcher, which no SYSTEM process uses, refuses SYSTEM''s profile before it picks a temp folder' $run.text
}catch{
    Check $false 'The check ran to the end' $_.Exception.Message
}finally{if($started){Remove-Run}elseif(-not $refused){Save-RooIndustriesFile (Join-Path $OutDir 'result.json') ($rows|ConvertTo-Json -Depth 4)}}
if(@($rows|Where-Object {-not $_.passed}).Count){exit 1}
