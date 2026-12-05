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
$sharedRootMade=-not (Test-Path -LiteralPath $sharedRoot)
if(Test-Path -LiteralPath $shared){throw 'The shared helper temp folder already exists; the check does not reuse it.'}
$id=[Guid]::NewGuid().ToString('N')
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-wide-temp-'+$id)
$dataRoot=Join-Path $fixture ($wideName+'\RooIndustriesOptimizationSuite')
$registryRoot='Software\RooIndustriesWideTempFixture-'+$id
$work=Join-Path $OutDir 'runner'
$result=Join-Path $OutDir 'helper.json'
New-Item -ItemType Directory -Path $work,(Split-Path $dataRoot)|Out-Null
[IO.File]::WriteAllText((Join-Path $fixture 'roo-industries-fixture.marker'),$id)
function Invoke-Helper{
    if(Test-Path -LiteralPath $result){Remove-Item -LiteralPath $result -Force}
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$dataRoot
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$registryRoot
    try{$text=& $DotNetPath (Join-Path $work 'bin\WideDataFolderTemp.dll') (Join-Path $Source 'backend\scripts\Get-BugReportDiskKind.ps1') $result 2>&1|Out-String}
    finally{$env:ROO_INDUSTRIES_TEST_DATA_ROOT=$null;$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$null}
    if(Test-Path -LiteralPath $result){return [IO.File]::ReadAllText($result,[Text.Encoding]::UTF8)|ConvertFrom-Json}
    return [pscustomobject]@{crash=$text}
}
try{
    [IO.File]::WriteAllText((Join-Path $work 'WideDataFolderTemp.csproj'),'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net8.0-windows</TargetFramework><ImplicitUsings>enable</ImplicitUsings></PropertyGroup><ItemGroup><ProjectReference Include="'+(Join-Path $Source 'backend\native\Optimizer.Core\Optimizer.Core.csproj')+'" /></ItemGroup></Project>')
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
    $build=& $DotNetPath build (Join-Path $work 'WideDataFolderTemp.csproj') -c Release -o (Join-Path $work 'bin') -p:GovernorTestHooks=true --nologo 2>&1|Out-String
    if($LASTEXITCODE -ne 0){[IO.File]::WriteAllText((Join-Path $OutDir 'build.log'),$build);throw 'The helper runner did not build; see build.log'}
    $first=Invoke-Helper
    $text=$first|ConvertTo-Json -Compress
    Check ($first.root -eq $dataRoot) 'The app''s data folder has characters outside the system code page' $text
    Check ($first.exit -eq 0 -and $first.output -and -not $first.error) 'A helper the app starts compiles its C# and runs' $text
    $acl=if(Test-Path -LiteralPath $shared){Get-Acl -LiteralPath $shared}
    $others=if($acl){@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.IdentityReference.Value -notin 'S-1-5-18','S-1-5-32-544'})}
    Check ($first.temp -eq $shared -and $acl -and $acl.AreAccessRulesProtected -and $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' -and -not $others.Count) 'That helper gets the shared temp folder, owned by Administrators and open only to administrators and SYSTEM' ($text+' '+$(if($acl){$acl.Sddl}))
    if(Test-Path -LiteralPath $shared){Remove-Item -LiteralPath $shared -Recurse -Force}
    $squat=[Security.AccessControl.DirectorySecurity]::new()
    $squat.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;BU)')
    [IO.Directory]::CreateDirectory($shared,$squat)|Out-Null
    $second=Invoke-Helper
    Check ($second.refused -ceq ('Another account created or can change '+$shared+', so the app did not use it for its helpers'' temporary files. Delete that folder, then try again.')) 'A shared temp folder that standard users can change is refused with a plain message, and no helper runs' ($second|ConvertTo-Json -Compress)
    Check ((Get-Acl -LiteralPath $shared).Sddl -match ';;;BU\)') 'The app leaves that folder as it found it'
}catch{
    Check $false 'The check ran to the end' $_.Exception.Message
}finally{
    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($registryRoot,$false)
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
    if(Test-Path -LiteralPath $shared){Remove-Item -LiteralPath $shared -Recurse -Force}
    if($sharedRootMade -and (Test-Path -LiteralPath $sharedRoot) -and -not @(Get-ChildItem -LiteralPath $sharedRoot -Force).Count){Remove-Item -LiteralPath $sharedRoot -Force}
    $left=@($(if(Test-Path -LiteralPath ('HKLM:\'+$registryRoot)){'registry key'}),$(if(Test-Path -LiteralPath $fixture){'data folder'}),$(if(Test-Path -LiteralPath $shared){'shared temp'}))|Where-Object {$_}
    Check (-not $left.Count) 'The check removed its data folder, registry key and shared temp folder' ($left -join ', ')
    $rows|ConvertTo-Json -Depth 4|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
}
if(@($rows|Where-Object {-not $_.passed}).Count){exit 1}
