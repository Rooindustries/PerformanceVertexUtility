param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir,[string]$DotNetPath=(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'))
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$rows=[Collections.Generic.List[object]]::new()
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){$rows.Add(@{passed=$Passed;check=$Name;detail=$Detail});$(if($Passed){'PASS '}else{'FAIL '})+$Name+$(if(-not$Passed -and $Detail){' :: '+$Detail})}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Run the check as an administrator.'}
$wideName='jp '+[char]0x65E5+[char]0x672C
if([Text.Encoding]::Default.GetString([Text.Encoding]::Default.GetBytes($wideName)) -ceq $wideName){throw 'The language Windows uses for non-Unicode programs can spell the data folder name, so this PC cannot show the failure.'}
$shared=Join-Path $env:ProgramData 'RooIndustriesOptimizationSuite\temp'
$sharedRoot=Split-Path $shared
if(Test-Path -LiteralPath $sharedRoot){throw 'The shared helper folder already exists; the check does not reuse it.'}
$id=[Guid]::NewGuid().ToString('N')
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-wide-temp-'+$id)
$registryRoot='Software\RooIndustriesWideTempFixture-'+$id
$work=Join-Path $OutDir 'runner'
$result=Join-Path $OutDir 'helper.json'
$cases=@(@{name='wide';root=(Join-Path $fixture ($wideName+'\RooIndustriesOptimizationSuite'));temp='temp'},@{name='plain';root=(Join-Path $fixture 'plain\RooIndustriesOptimizationSuite');temp='temp'},@{name='plain without a temp folder';root=(Join-Path $fixture 'bare\RooIndustriesOptimizationSuite');temp='none'})
New-Item -ItemType Directory -Path $work,$fixture|Out-Null
[IO.File]::WriteAllText((Join-Path $fixture 'roo-industries-fixture.marker'),$id)
function Invoke-Helper($Case){
    if(Test-Path -LiteralPath $result){Remove-Item -LiteralPath $result -Force}
    New-Item -ItemType Directory -Force -Path (Split-Path $Case.root)|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$Case.root
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$registryRoot
    try{$text=& $DotNetPath (Join-Path $work 'bin\WideDataFolderTemp.dll') (Join-Path $Source 'backend\scripts\Get-BugReportDiskKind.ps1') $result $Case.temp 2>&1|Out-String}
    finally{$env:ROO_INDUSTRIES_TEST_DATA_ROOT=$null;$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$null}
    if(Test-Path -LiteralPath $result){return [IO.File]::ReadAllText($result,[Text.Encoding]::UTF8)|ConvertFrom-Json}
    return [pscustomobject]@{crash=$text}
}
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
    $build=& $DotNetPath build (Join-Path $work 'WideDataFolderTemp.csproj') -c Release -o (Join-Path $work 'bin') -p:GovernorTestHooks=true --nologo 2>&1|Out-String
    if($LASTEXITCODE -ne 0){[IO.File]::WriteAllText((Join-Path $OutDir 'build.log'),$build);throw 'The helper runner did not build; see build.log'}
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
    [IO.File]::WriteAllText((Join-Path $work 'child.ps1'),'param($Out) [IO.File]::WriteAllText($Out,$env:TEMP)')
    [IO.File]::WriteAllText((Join-Path $work 'launch.ps1'),@'
param($Source,$Child,$Out)
. (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')
try{
    $start=Get-RooIndustriesPowerShellStart $Child @($Out)
    foreach($name in $start.environment.Keys){[Environment]::SetEnvironmentVariable($name,$start.environment[$name])}
    $null=& $start.filePath @($start.arguments)
    @{exit=$LASTEXITCODE;temp=$(if(Test-Path -LiteralPath $Out){[IO.File]::ReadAllText($Out)})}|ConvertTo-Json -Compress
}catch{@{refused=$_.Exception.Message}|ConvertTo-Json -Compress}
'@)
    $parentTemp=Join-Path $fixture 'parent-temp'
    $linkTarget=Join-Path $fixture 'link-target'
    New-Item -ItemType Directory -Path $parentTemp,$linkTarget|Out-Null
    $refusal='Another account created or can change '+$shared+', so the app did not use it for its helpers'' temporary files. Delete that folder, then try again.'
    function New-Level([string]$Path,[string]$Sddl){$security=[Security.AccessControl.DirectorySecurity]::new();$security.SetSecurityDescriptorSddlForm($Sddl);$null=[IO.Directory]::CreateDirectory($Path,$security)}
    function Invoke-Launchers{
        $out=Join-Path $fixture ('child-'+[Guid]::NewGuid().ToString('N')+'.txt')
        $savedTemp=$env:TEMP,$env:TMP
        $env:TEMP=$parentTemp;$env:TMP=$parentTemp
        try{$ps=& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $work 'launch.ps1') $Source (Join-Path $work 'child.ps1') $out 2>&1|Out-String}
        finally{$env:TEMP,$env:TMP=$savedTemp}
        $cs=Invoke-Helper @{root=(Join-Path $fixture 'launch\RooIndustriesOptimizationSuite');temp='launch'}
        try{$ps=$ps|ConvertFrom-Json}catch{$ps=[pscustomobject]@{crash=$ps}}
        return @{ps=$ps;cs=$cs.first;text=(@{ps=$ps;cs=$cs}|ConvertTo-Json -Compress -Depth 4)}
    }
    $adminOnly='O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
    $run=Invoke-Launchers
    $made=Get-Acl -LiteralPath $shared
    Check ($run.ps.exit -eq 0 -and $run.ps.temp -eq $shared -and $made.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' -and $made.AreAccessRulesProtected) 'An elevated helper the PowerShell launcher starts gets the shared temp folder, not the TEMP its parent had' $run.text
    Remove-Item -LiteralPath $shared -Recurse -Force
    New-Level $shared ($adminOnly+'(A;OICI;0x1301bf;;;BU)')
    $run=Invoke-Launchers
    Check ($run.ps.refused -ceq $refusal -and $run.cs.refused -ceq $refusal -and (Get-Acl -LiteralPath $shared).Sddl -match ';;;BU\)') 'Both launchers refuse a shared temp folder standard users can change, and leave it as it was' $run.text
    Remove-Item -LiteralPath $shared -Recurse -Force
    [IO.File]::WriteAllText($shared,$id)
    $run=Invoke-Launchers
    Check ($run.ps.refused -ceq $refusal -and $run.cs.refused -ceq $refusal -and [IO.File]::ReadAllText($shared) -ceq $id) 'Both launchers refuse a regular file where the shared temp folder goes, and leave it as it was' $run.text
    Remove-Item -LiteralPath $shared -Force
    Remove-Item -LiteralPath $sharedRoot -Force
    $null=cmd /c mklink /J $sharedRoot $linkTarget
    $run=Invoke-Launchers
    $inside=@(Get-ChildItem -LiteralPath $linkTarget -Force)
    Check ((Get-Item -LiteralPath $sharedRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint -and $run.ps.refused -ceq $refusal -and $run.cs.refused -ceq $refusal -and -not $inside.Count) 'Both launchers refuse a linked RooIndustriesOptimizationSuite folder and create nothing where it points' ($run.text+' inside='+($inside.Name -join ','))
    [IO.Directory]::Delete($sharedRoot)
    New-Level $sharedRoot $adminOnly
    New-Level $shared ($adminOnly+'(A;OICI;FA;;;S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464)')
    $null=icacls $shared /setowner 'NT SERVICE\TrustedInstaller'
    $run=Invoke-Launchers
    Check ((Get-Acl -LiteralPath $shared).GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464' -and $run.ps.exit -eq 0 -and $run.ps.temp -eq $shared -and $run.cs.exit -eq 0 -and $run.cs.temp -eq $shared) 'Both launchers accept a shared temp folder owned by TrustedInstaller and open only to administrators, SYSTEM and TrustedInstaller' $run.text
}catch{
    Check $false 'The check ran to the end' $_.Exception.Message
}finally{
    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($registryRoot,$false)
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
    if(Test-Path -LiteralPath $shared){Remove-Item -LiteralPath $shared -Recurse -Force}
    if(Test-Path -LiteralPath $sharedRoot){if((Get-Item -LiteralPath $sharedRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){[IO.Directory]::Delete($sharedRoot)}elseif(-not @(Get-ChildItem -LiteralPath $sharedRoot -Force).Count){Remove-Item -LiteralPath $sharedRoot -Force}}
    $left=@($(if(Test-Path -LiteralPath ('HKLM:\'+$registryRoot)){'registry key'}),$(if(Test-Path -LiteralPath $fixture){'data folder'}),$(if(Test-Path -LiteralPath $sharedRoot){'shared folder'}))|Where-Object {$_}
    Check (-not $left.Count) 'The check removed its data folder, registry key and shared folder' ($left -join ', ')
    $rows|ConvertTo-Json -Depth 4|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
}
if(@($rows|Where-Object {-not $_.passed}).Count){exit 1}
