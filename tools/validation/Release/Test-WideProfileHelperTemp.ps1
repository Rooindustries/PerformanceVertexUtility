param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir,[string]$DotNetPath=(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'))
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$rows=[Collections.Generic.List[object]]::new()
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){$rows.Add(@{passed=$Passed;check=$Name;detail=$Detail});$(if($Passed){'PASS '}else{'FAIL '})+$Name+$(if(-not$Passed -and $Detail){' :: '+$Detail})}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Run the check as an administrator.'}
$account='roowide'+[Guid]::NewGuid().ToString('N').Substring(0,8)+[char]0x65E5+[char]0x672C
if([Text.Encoding]::Default.GetString([Text.Encoding]::Default.GetBytes($account)) -ceq $account){throw 'The language Windows uses for non-Unicode programs can spell the test account name, so this PC cannot show the failure.'}
$shared=Join-Path $env:ProgramData 'RooIndustriesOptimizationSuite\temp'
$sharedRoot=Split-Path $shared
$sharedRootMade=-not (Test-Path -LiteralPath $sharedRoot)
if(Test-Path -LiteralPath $shared){throw 'The shared helper temp folder already exists; the check does not reuse it.'}
$markerKey='SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
$markerKeyMade=$null -eq (Get-Item -LiteralPath ('HKLM:\'+$markerKey) -ErrorAction SilentlyContinue)
$task='RooIndustriesWideProfileTemp-'+[Guid]::NewGuid().ToString('N')
$work=Join-Path $OutDir 'runner'
$result=Join-Path $OutDir 'helper.json'
$sid=$null
New-Item -ItemType Directory -Path $work|Out-Null
function Invoke-AsAccount{
    if(Test-Path -LiteralPath $result){Remove-Item -LiteralPath $result -Force}
    Start-ScheduledTask -TaskName $task
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do{Start-Sleep -Milliseconds 500}while(((Get-ScheduledTask -TaskName $task).State -eq 'Running' -or -not (Test-Path -LiteralPath $result)) -and $clock.Elapsed.TotalSeconds -lt 300)
    if(Test-Path -LiteralPath $result){return [IO.File]::ReadAllText($result,[Text.Encoding]::UTF8)|ConvertFrom-Json}
    return $null
}
try{
    [IO.File]::WriteAllText((Join-Path $work 'WideProfileTemp.csproj'),'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net8.0-windows</TargetFramework><ImplicitUsings>enable</ImplicitUsings></PropertyGroup><ItemGroup><ProjectReference Include="'+(Join-Path $Source 'backend\native\Optimizer.Core\Optimizer.Core.csproj')+'" /></ItemGroup></Project>')
    [IO.File]::WriteAllText((Join-Path $work 'Program.cs'),@'
using System.Diagnostics;
using System.Text.Json;
using RooIndustries.Optimizer;
object result;
try
{
    var root = DataFolder.Ensure();
    Directory.CreateDirectory(Path.Combine(root, "temp"));
    var start = RuntimeEnvironment.PowerShell(args[0], [("-Index", "0")]);
    using var process = Process.Start(start)!;
    var output = process.StandardOutput.ReadToEndAsync();
    var error = process.StandardError.ReadToEndAsync();
    process.WaitForExit();
    result = new { root, temp = start.Environment["TEMP"], exit = process.ExitCode, output = output.Result.Trim(), error = error.Result.Trim() };
}
catch (Exception error) { result = new { refused = error.Message }; }
File.WriteAllText(args[1], JsonSerializer.Serialize(result));
'@)
    $build=& $DotNetPath build (Join-Path $work 'WideProfileTemp.csproj') -c Release -o (Join-Path $work 'bin') --nologo 2>&1|Out-String
    if($LASTEXITCODE -ne 0){[IO.File]::WriteAllText((Join-Path $OutDir 'build.log'),$build);throw 'The helper runner did not build; see build.log'}
    $bytes=New-Object byte[] 24
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $password='Rw9!'+[Convert]::ToBase64String($bytes)
    $user=New-LocalUser -Name $account -Password (ConvertTo-SecureString $password -AsPlainText -Force) -AccountNeverExpires -PasswordNeverExpires
    $sid=$user.SID.Value
    Add-LocalGroupMember -SID 'S-1-5-32-544' -Member $user
    $action=New-ScheduledTaskAction -Execute $DotNetPath -Argument ('"'+(Join-Path $work 'bin\WideProfileTemp.dll')+'" "'+(Join-Path $Source 'backend\scripts\Get-BugReportDiskKind.ps1')+'" "'+$result+'"')
    Register-ScheduledTask -TaskName $task -Action $action -User ($env:COMPUTERNAME+'\'+$account) -Password $password -RunLevel Highest|Out-Null
    $password=$null
    $first=Invoke-AsAccount
    $text=$first|ConvertTo-Json -Compress
    Check ($first -and [string]$first.root -like ('*\'+$account+'\*')) 'The account''s own data folder has characters outside the system code page' $text
    Check ($first -and $first.exit -eq 0 -and $first.output -and -not $first.error) 'A helper the app starts compiles its C# and runs for that account' $text
    $acl=if(Test-Path -LiteralPath $shared){Get-Acl -LiteralPath $shared}
    $others=if($acl){@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.IdentityReference.Value -notin 'S-1-5-18','S-1-5-32-544'})}
    Check ($first -and $first.temp -eq $shared -and $acl -and $acl.AreAccessRulesProtected -and $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' -and -not $others.Count) 'That helper gets the shared temp folder, owned by Administrators and open only to administrators and SYSTEM' ($text+' '+$(if($acl){$acl.Sddl}))
    if(Test-Path -LiteralPath $shared){Remove-Item -LiteralPath $shared -Recurse -Force}
    $squat=[Security.AccessControl.DirectorySecurity]::new()
    $squat.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;BU)')
    [IO.Directory]::CreateDirectory($shared,$squat)|Out-Null
    $second=Invoke-AsAccount
    Check ($second -and $second.refused -ceq ('Another account created or can change '+$shared+', so the app did not use it for its helpers'' temporary files. Delete that folder, then try again.')) 'A shared temp folder that standard users can change is refused with a plain message, and no helper runs' ($second|ConvertTo-Json -Compress)
    Check ((Get-Acl -LiteralPath $shared).Sddl -match ';;;BU\)') 'The app leaves that folder as it found it'
}catch{
    Check $false 'The check ran to the end' $_.Exception.Message
}finally{
    if(Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue){Unregister-ScheduledTask -TaskName $task -Confirm:$false}
    if($sid){
        $markers=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($markerKey,$true)
        if($markers){
            try{foreach($name in @($markers.GetValueNames()|Where-Object {[string]$markers.GetValue($_) -ceq $sid})){$markers.DeleteValue($name);$markers.DeleteValue($name+'|protected-at',$false)}}
            finally{$markers.Dispose()}
        }
        if(Get-LocalUser -SID $sid -ErrorAction SilentlyContinue){Remove-LocalUser -SID $sid}
        for($try=0;$try -lt 60;$try++){
            $userProfile=Get-CimInstance Win32_UserProfile -Filter ("SID='"+$sid+"'")
            if(-not $userProfile){break}
            if(-not $userProfile.Loaded){try{Remove-CimInstance -InputObject $userProfile -ErrorAction Stop;continue}catch{}}
            Start-Sleep -Seconds 2
        }
    }
    if($markerKeyMade){
        $markers=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($markerKey)
        $empty=$markers -and -not $markers.ValueCount -and -not $markers.SubKeyCount
        if($markers){$markers.Dispose()}
        if($empty){[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKey($markerKey)}
    }
    if(Test-Path -LiteralPath $shared){Remove-Item -LiteralPath $shared -Recurse -Force}
    if($sharedRootMade -and (Test-Path -LiteralPath $sharedRoot) -and -not @(Get-ChildItem -LiteralPath $sharedRoot -Force).Count){Remove-Item -LiteralPath $sharedRoot -Force}
    $left=@($(if($sid -and (Get-LocalUser -SID $sid -ErrorAction SilentlyContinue)){'account'}),$(if($sid -and (Get-CimInstance Win32_UserProfile -Filter ("SID='"+$sid+"'"))){'profile'}),$(if(Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue){'task'}),$(if(Test-Path -LiteralPath $shared){'shared temp'}))|Where-Object {$_}
    Check (-not $left.Count) 'The check removed its account, profile, task, data folder markers and shared temp folder' ($left -join ', ')
    $rows|ConvertTo-Json -Depth 4|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
}
if(@($rows|Where-Object {-not $_.passed}).Count){exit 1}
