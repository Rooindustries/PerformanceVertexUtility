param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot,[Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,30}$')][string]$Label)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Join-Path $Source 'tools\validation\Update\Harness.Common.ps1')
$nonce=Initialize-HarnessInvocation ('ordinary-removal-'+$Label) $OutRoot
Assert-HarnessHostLease
Ensure-HarnessOutputDirectory $OutRoot
$directory=New-HarnessEvidenceDirectory $OutRoot ('ordinary-removal-'+$Label)
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$A=[Windows.Automation.AutomationElement];$TS=[Windows.Automation.TreeScope];$CT=[Windows.Automation.ControlType]
$evidence=[ordered]@{label=$Label;fixtureClaimRootSeen=@()}
function WaitFor([scriptblock]$Probe,[double]$Limit,[string]$What){$deadline=[DateTime]::UtcNow.AddSeconds($Limit);while([DateTime]::UtcNow -lt $deadline){try{$value=& $Probe}catch{$value=$null};if($value){return $value};Start-Sleep -Milliseconds 250};throw ('Timed out waiting for '+$What+'.')}
function ById($Root,[string]$Id){$Root.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,$Id))}
function Texts($Root){@($Root.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::Text))|ForEach-Object {$_.Current.Name})}
function Enabled([string]$Id){WaitFor {$b=ById $script:window $Id;if($b -and $b.Current.IsEnabled){$b}} 120 ($Id+' to be enabled')}
function WatchClaimArguments{foreach($process in @(Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%FixtureClaimRoot%'")){if($process.ProcessId -ne $PID){$evidence.fixtureClaimRootSeen+=@($process.Name)}}}
$dotnet=@((Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet\dotnet.exe'),(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'),(Join-Path $env:ProgramFiles 'dotnet\dotnet.exe')|Where-Object {Test-Path -LiteralPath $_ -PathType Leaf}|Where-Object {@(& $_ --list-sdks 2>$null|Where-Object {$_ -match '^8\.'}).Count})
if(-not$dotnet){throw 'No .NET SDK was found for the test build.'}
$dotnet=$dotnet[0]
$guard=$null;$fixture=$null;$seedTemp=$null;$app=$null;$status='fail';$script:window=$null;$failure=$null
function Clean([scriptblock]$Do){try{& $Do}catch{$evidence.cleanupError+=@($_.Exception.Message);throw}}
try{
 if(@(Get-Process -Name 'RooIndustries.OptimizationSuite.App' -ErrorAction SilentlyContinue).Count){throw 'The Suite is already open; this capture does not take over another window.'}
 Initialize-HarnessBuildFolders $Source
 Ensure-HarnessOutputDirectory (Join-Path $Source 'backend\bin')
 $env:MSBUILDDISABLENODEREUSE='1';$env:DOTNET_CLI_USE_MSBUILD_SERVER='0';$env:DOTNET_CLI_TELEMETRY_OPTOUT='1'
 $build=Join-Path $directory 'build.log'
 & $dotnet publish (Join-Path $Source 'backend\native\Optimizer.Host\Optimizer.Host.csproj') --configuration Debug --self-contained false -o (Join-Path $Source 'backend\bin\optimizer') --disable-build-servers -p:RooIndustriesTestHooks=true -p:GovernorTestHooks=true -p:UseSharedCompilation=false *>> $build
 if($LASTEXITCODE -ne 0){throw 'The helper test build failed; see build.log.'}
 $project=Join-Path $Source 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\RooIndustries.OptimizationSuite.App.csproj'
 & $dotnet build $project --configuration Debug -p:Platform=x64 -p:WindowsAppSDKSelfContained=true --disable-build-servers -p:RooIndustriesTestHooks=true -p:GovernorTestHooks=true -p:UseSharedCompilation=false *>> $build
 if($LASTEXITCODE -ne 0){throw 'The app test build failed; see build.log.'}
 $exe=@(Get-ChildItem -LiteralPath (Join-Path $Source 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\bin\x64\Debug') -Recurse -Filter 'RooIndustries.OptimizationSuite.App.exe'|Sort-Object LastWriteTimeUtc -Descending)
 if(-not$exe.Count){throw 'The app test build produced no executable.'}
 $env:DOTNET_ROOT=Split-Path $dotnet -Parent;$env:ROO_INDUSTRIES_DOTNET_EXE=$dotnet;$env:ROO_INDUSTRIES_INITIAL_NAV='uninstall'
 $seedRoot=Join-Path $directory 'fixture'
 [IO.Directory]::CreateDirectory($seedRoot)|Out-Null
 $seedProject=Join-Path $seedRoot 'Fixture.csproj'
 $projectText=@"
<Project Sdk="Microsoft.NET.Sdk">
 <PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net8.0-windows</TargetFramework><AssemblyName>OptimizerCore</AssemblyName><ImplicitUsings>enable</ImplicitUsings><Nullable>enable</Nullable></PropertyGroup>
 <ItemGroup>
  <Compile Include="$Source\tools\validation\OptimizerCore\TestFixtures.cs" />
  <Reference Include="Optimizer.Core"><HintPath>$Source\backend\bin\optimizer\Optimizer.Core.dll</HintPath></Reference>
 </ItemGroup>
</Project>
"@
 [IO.File]::WriteAllText($seedProject,$projectText)
 $seedSource=@'
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;

if (!PolicyRootSecurity.Elevated() || TestStorage.DataRoot is not null || TestStorage.RegistryRoot is not null) throw new InvalidOperationException("An elevated, disposable guest without test storage settings is required.");
var real = BrandCompatibility.DataRoot(RuntimeEnvironment.LocalAppData);
var marker = PolicyRootSecurity.MarkerName(real);
var markerKey = PolicyRootSecurity.MarkerKey;
var parts = markerKey.Split('\\');
var markerChain = Enumerable.Range(1, parts.Length).Select(count => string.Join('\\', parts.Take(count))).ToArray();
bool Exists(string path) { using var key = Registry.LocalMachine.OpenSubKey(path); return key is not null; }
string[] MarkerValues() { using var key = Registry.LocalMachine.OpenSubKey(markerKey); return key?.GetValueNames().Where(name => name == marker || name.StartsWith(marker + "|", StringComparison.Ordinal)).ToArray() ?? []; }
var keysBefore = markerChain.Where(Exists).ToHashSet();
var folderBefore = Directory.Exists(real);
var markerBefore = MarkerValues().Length > 0;
if (folderBefore != markerBefore) throw new InvalidOperationException("Only one of the data folder and its protection marker exists; this capture never repairs or replaces existing state.");
if (!folderBefore && new[] { Path.GetFileName(real), BrandCompatibility.LegacyDataFolder }.Any(name => Directory.EnumerateFileSystemEntries(Path.GetDirectoryName(real)!, name + "*").Any())) throw new InvalidOperationException("A recovery copy or earlier data folder sits next to the missing data folder; this capture never adopts or removes it.");
var created = !folderBefore;
string? fixture = null;
try
{
    if (created) PolicyRootSecurity.Secure(real, DataFolder.Kind);
    string? owner;
    using (var markers = Registry.LocalMachine.OpenSubKey(markerKey)) owner = markers?.GetValue(marker, null, RegistryValueOptions.DoNotExpandEnvironmentNames) as string;
    var problem = !Directory.Exists(real) ? "missing" : owner != WindowsIdentity.GetCurrent().User!.Value ? "not marked for this user" : PolicyRootSecurity.Problem(real, DataFolder.Kind, deep: false);
    if (problem is not null) throw new InvalidOperationException("The data folder is not protected (" + problem + ").");
    fixture = TestFixtures.InheritingRoot("ordinary-removal");
    File.WriteAllText(Path.Combine(fixture, "roo-industries-fixture.marker"), "");
    var key = @"Software\RooIndustriesCaptureFixture-" + Guid.NewGuid().ToString("N");
    using var owned = OwnedRegistryKey.Create(Registry.LocalMachine, key);
    var id = Guid.NewGuid().ToString("N");
    var entry = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\RooIndustriesProofFixture-" + id;
    using var ownedEntry = OwnedRegistryKey.Create(Registry.CurrentUser, entry);
    var name = "Ordinary removal fixture " + id[..8];
    using (var app = Registry.CurrentUser.OpenSubKey(entry, true)!)
    {
        app.SetValue("DisplayName", name);
        app.SetValue("UninstallString", "\"" + Path.Combine(Environment.SystemDirectory, "reg.exe") + "\" delete \"HKCU\\" + entry + "\" /f");
    }
    var root = Path.Combine(fixture, "data");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_DATA_ROOT", root);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT", key);
    if (TestStorage.DataTree != root || PolicyRootSecurity.MarkerKey != key || BrandCompatibility.LocalDataRoot != root) throw new InvalidOperationException("The disposable storage hooks are unavailable.");
    var operations = OperationsFolder.Ensure(Path.Combine(root, "operations"));
    File.WriteAllText(args[0] + ".tmp", JsonSerializer.Serialize(new { root, key, operations, entry, name, created }));
    File.Move(args[0] + ".tmp", args[0]);
    if (Console.ReadLine() != "finished") throw new InvalidOperationException("The owner ended early.");
}
finally
{
    if (fixture is not null) Directory.Delete(fixture, true);
    if (created)
    {
        if (Directory.Exists(real)) Directory.Delete(real, true);
        using (var key = Registry.LocalMachine.OpenSubKey(markerKey, true))
            foreach (var value in MarkerValues()) key!.DeleteValue(value);
        foreach (var path in markerChain.Reverse().Where(path => !keysBefore.Contains(path)))
        {
            using (var key = Registry.LocalMachine.OpenSubKey(path))
                if (key is not null && (key.SubKeyCount != 0 || key.ValueCount != 0)) break;
            Registry.LocalMachine.DeleteSubKey(path, false);
        }
    }
}
'@
 [IO.File]::WriteAllText((Join-Path $seedRoot 'Program.cs'),$seedSource)
 & $dotnet build $seedProject --configuration Release --disable-build-servers -p:UseSharedCompilation=false -o (Join-Path $seedRoot 'bin\proof') *>> $build
 if($LASTEXITCODE -ne 0){throw 'The disposable fixture build failed; see build.log.'}
 $ready=Join-Path $seedRoot 'ready.json'
 $seedTemp=(New-Item -ItemType Directory -Path (Join-Path $env:SystemDrive ('roo-industries-ordinary-'+[guid]::NewGuid().ToString('N')))).FullName
 $start=[Diagnostics.ProcessStartInfo]::new($dotnet,('"'+(Join-Path $seedRoot 'bin\proof\OptimizerCore.dll')+'" "'+$ready+'"'))
 $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardInput=$true;$start.RedirectStandardError=$true;$start.RedirectStandardOutput=$true
 $start.EnvironmentVariables['TMP']=$seedTemp;$start.EnvironmentVariables['TEMP']=$seedTemp
 $start.EnvironmentVariables.Remove('ROO_INDUSTRIES_TEST_DATA_ROOT');$start.EnvironmentVariables.Remove('ROO_INDUSTRIES_TEST_REGISTRY_ROOT')
 $guard=Start-OwnedProcess -StartInfo $start -Purpose 'disposable-removal-fixture' -Lifetime invocation
 $errorRead=$guard.process.StandardError.ReadToEndAsync();$outRead=$guard.process.StandardOutput.ReadToEndAsync()
 WaitFor {([IO.File]::Exists($ready) -or $guard.process.HasExited)} 120 'the disposable removal fixture'|Out-Null
 if($guard.process.HasExited){throw ('The fixture exited during setup: '+$errorRead.GetAwaiter().GetResult()+$outRead.GetAwaiter().GetResult())}
 $fixture=[IO.File]::ReadAllText($ready)|ConvertFrom-Json
 $evidence.dataFolderCreated=[bool]$fixture.created
 $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$fixture.root
 $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$fixture.key
 $env:ROO_INDUSTRIES_BACKEND_ROOT=$Source

 $previousTmp=$env:TMP;$previousTemp=$env:TEMP
 try{
  $env:TMP=$seedTemp;$env:TEMP=$seedTemp
  $app=Start-OwnedProcess -FilePath $exe[0].FullName -WindowStyle Normal -Purpose 'suite-test-build' -Lifetime invocation
 }finally{$env:TMP=$previousTmp;$env:TEMP=$previousTemp}
 $script:window=WaitFor {$w=$A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,[int]$app.Identity.pid));if($w -and (ById $w 'RemovalTab')){$w}} 180 'the Remove apps page'
 (ById $script:window 'RemovalTab').GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
 (Enabled 'RemovalSearch').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($fixture.name)
 $item=WaitFor {
  $list=ById $script:window 'RemovalApps'
  if($list){foreach($row in $list.FindAll($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::ListItem))){if((Texts $row) -contains $fixture.name){return $row}}}
 } 120 'the fixture app in the installed apps list'
 $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).AddToSelection()
 (Enabled 'RemovalPreview').GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
 (Enabled 'RemovalApply').GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
 (WaitFor {$b=ById $script:window 'PrimaryButton';if($b -and $b.Current.IsEnabled){$b}} 30 'the removal confirmation').GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
 $state=WaitFor {
  WatchClaimArguments
  if((Texts $script:window) -match 'Removal needs checking'){return 'needs-checking'}
  if(-not (ById $script:window 'RemovalSearch').Current.IsEnabled -or (ById $script:window 'RemovalStatus').Current.Name -cne 'Apps removed.'){return}
  $journal=@(Get-ChildItem -LiteralPath $fixture.operations -Directory -Filter 'removal-*'|ForEach-Object {Join-Path $_.FullName 'journal.json'}|Where-Object {[IO.File]::Exists($_)})
  if($journal.Count -eq 1){$saved=[IO.File]::ReadAllText($journal[0])|ConvertFrom-Json;if($saved.status -ceq 'cleanup-review-required'){$saved}}
 } 300 'the removal to finish'
 if($state -ceq 'needs-checking'){throw 'The app showed Removal needs checking.'}
 WatchClaimArguments
 $entry=@($state.entries)
 $evidence.journalStatus=$state.status;$evidence.claimRoot=$state.claimRoot;$evidence.planFixtureRoot=$state.plan.fixtureRoot
 $evidence.entryState=$entry[0].state;$evidence.attemptCount=$entry[0].attemptCount;$evidence.invocation=$null -ne $entry[0].invocation
 $evidence.needsCheckingShown=[bool]((Texts $script:window) -match 'Removal needs checking')
 $evidence.registrationGone=-not (Test-Path -LiteralPath ('HKCU:\'+$fixture.entry))
 if($entry.Count -ne 1 -or $entry[0].attemptCount -ne 1 -or -not $evidence.invocation -or $entry[0].state -cne 'removed'){throw 'The fixture app did not reach its remover exactly once.'}
 if($state.claimRoot -cne '' -or $state.plan.fixtureRoot -cne ''){throw 'The ordinary removal used a fixture claim folder.'}
 if($evidence.fixtureClaimRootSeen.Count -or $evidence.needsCheckingShown -or -not $evidence.registrationGone){throw 'A fixture claim argument, a needs-checking note or the fixture registration remained.'}
 $status='pass'
}catch{$failure=$_;$evidence.error=$_.Exception.Message}
try{
 Invoke-HarnessFinish $failure @(
  {Clean {if($script:window){$script:window.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()}}},
  {Clean {if($app -and -not $app.process.WaitForExit(20000)){Stop-HarnessProcess $app}}},
  {Clean {if($guard){
    if(-not $guard.process.HasExited){$guard.process.StandardInput.WriteLine('finished');$guard.process.StandardInput.Close()}
    if(-not $guard.process.WaitForExit(30000)){Stop-HarnessProcess $guard;throw 'Fixture cleanup took too long.'}
    if($guard.process.ExitCode -ne 0){throw ('Fixture cleanup failed: '+$errorRead.GetAwaiter().GetResult())}
    if($fixture -and ([IO.Directory]::Exists((Split-Path -Parent $fixture.root)) -or (Test-Path -LiteralPath ('HKLM:\'+$fixture.key)) -or (Test-Path -LiteralPath ('HKCU:\'+$fixture.entry)))){throw 'A disposable fixture remained.'}
    $evidence.fixtureCleaned=$true
  }}},
  {Clean {if($seedTemp){[IO.Directory]::Delete($seedTemp,$true)}}},
  {param($f) $script:status=$(if($f){'fail'}else{'pass'});$evidence.status=$status;Write-HarnessResult $directory 'capture.json' $evidence})
}catch{$status='fail';throw}finally{Write-Output ('ROO_INDUSTRIES_ORDINARY_REMOVAL_CAPTURE '+$status+' '+$directory)}
if($status -ne 'pass'){exit 1}
