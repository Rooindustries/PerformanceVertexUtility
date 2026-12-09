param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir,[string]$DotNetPath=(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'))
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')
. (Join-Path $Source 'tools\scripts\Release.Checks.ps1')
$rows=[Collections.Generic.List[object]]::new()
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){$rows.Add(@{passed=$Passed;check=$Name;detail=$Detail});$(if($Passed){'PASS '}else{'FAIL '})+$Name+$(if(-not$Passed -and $Detail){' :: '+$Detail})}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Run the check as an administrator.'}
$id=[Guid]::NewGuid().ToString('N')
$base=Join-Path ([IO.Path]::GetPathRoot([Environment]::SystemDirectory)) ('roo-industries-parity-'+$id)
$control=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-file-controls-'+$id+'\timer')
$taskName='RooIndustriesTweakProbe_ec3d917cb672498785218eb3d0aa790f'
$adminOnly='O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
$readable=$adminOnly+'(A;OICI;0x1200a9;;;BU)'
$install=Join-Path $base 'install'
$work=Join-Path $base 'work'
$local=Join-Path $base 'local'
$opened=$false
$tempScript=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-parity-'+$id+'.ps1')
$links=@()
New-Item -ItemType Directory -Path $OutDir -Force|Out-Null
function New-Level([string]$Path,[string]$Sddl){$security=[Security.AccessControl.DirectorySecurity]::new();$security.SetSecurityDescriptorSddlForm($Sddl);$null=[IO.Directory]::CreateDirectory($Path,$security)}
function Set-Level([string]$Path,[string]$Sddl){$security=[Security.AccessControl.DirectorySecurity]::new();$security.SetSecurityDescriptorSddlForm($Sddl,'Access');[IO.Directory]::SetAccessControl($Path,$security)}
function Open-Base{Set-Level $base ($readable+'(A;;0x1301bf;;;BU)');$script:opened=$true}
function Close-Base{Set-Level $base $readable;$script:opened=$false}
function Set-Owner([string]$Path,[string]$Sid){$null=icacls $Path /setowner ('*'+$Sid) /T /C;if($LASTEXITCODE -ne 0){throw 'icacls could not give '+$Path+' to '+$Sid}}
function New-Script([string]$Folder,[string]$Sddl){New-Level $Folder $Sddl;$file=Join-Path $Folder 'run.ps1';[IO.File]::WriteAllText($file,'exit 0');Set-Owner $file 'S-1-5-32-544';$file}
function Invoke-Host([string]$Folder,[string[]]$Arguments){
    $output=& (Join-Path $Folder 'backend\bin\optimizer\Optimizer.Host.exe') @Arguments 2>&1|ForEach-Object {[string]$_}
    [pscustomobject]@{exit=$LASTEXITCODE;output=@($output)}
}
function Get-ProbeXml{$service=New-Object -ComObject Schedule.Service;$service.Connect();try{$service.GetFolder('\').GetTask($taskName).Xml}finally{[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($service)}}
function Test-Probe{$service=New-Object -ComObject Schedule.Service;$service.Connect();try{$service.GetFolder('\').GetTask($taskName)|Out-Null;$true}catch{if($_.Exception.HResult -eq -2147024894 -or $_.Exception.InnerException.HResult -eq -2147024894){$false}else{throw}}finally{[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($service)}}
function Invoke-Preview([string]$Scripts,[string]$AppId,[string]$Name){
    $out=Join-Path $OutDir ($Name+'.json')
    $null=& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $Scripts 'New-BulkUninstallPlan.ps1') -AppId $AppId -OutputPath $out 2>&1
    if(Test-Path -LiteralPath $out){[IO.File]::ReadAllText($out)|ConvertFrom-Json}else{[pscustomobject]@{status='missing'}}
}
try{
    if(Test-Probe){throw 'The fixture timer task already exists; the check does not reuse it.'}
    New-Level $base $readable
    New-Item -ItemType Directory -Path $work,$local|Out-Null
    [IO.File]::WriteAllText((Join-Path $work 'fixture-owner.txt'),$id)
    $fixtureProgram=Join-Path $OutDir 'FixtureProgram.cs'
    [IO.File]::WriteAllText($fixtureProgram,@'
using System.Reflection;
using RooIndustries.Optimizer;
if (args[0] == "decide")
{
    var decide = typeof(RuntimeEnvironment).GetMethod("RequireProtectedScript", BindingFlags.NonPublic | BindingFlags.Static)!;
    foreach (var path in File.ReadAllLines(args[1]))
    {
        try { decide.Invoke(null, [path]); Console.WriteLine("accepted"); }
        catch (TargetInvocationException error) when (error.InnerException is UnauthorizedAccessException) { Console.WriteLine("refused"); }
    }
    return 0;
}
var address = new ControlAddress("timer-startup", "fixture:" + args[1], "enabled");
var store = new WindowsControlStore();
try
{
    if (args[0] == "refresh") Console.WriteLine(typeof(TimerStartupControl).GetMethod("Refresh", BindingFlags.NonPublic | BindingFlags.Static)!.Invoke(null, [address]));
    else { store.Write(store.Read(address), ControlValues.From(args[0] == "on")); Console.WriteLine("written"); }
    return 0;
}
catch (Exception error) when ((error is TargetInvocationException { InnerException: { } inner } ? inner : error) is UnauthorizedAccessException refused) { Console.WriteLine(refused.Message); return 1; }
'@,[Text.UTF8Encoding]::new($false))
    $build=& $DotNetPath publish (Join-Path $Source 'tools\validation\Release\ReleaseHostFixture\ReleaseHostFixture.csproj') -c Release -r win-x64 --self-contained true -p:RooIndustriesRelease=true -p:EnableWindowsTargeting=true ('-p:FixtureProgram='+$fixtureProgram) -o (Join-Path $install 'backend\bin\optimizer') 2>&1|Out-String
    if($LASTEXITCODE -ne 0){[IO.File]::WriteAllText((Join-Path $OutDir 'build.log'),$build);throw 'The release host fixture did not build; see build.log'}
    [IO.File]::WriteAllText((Join-Path $install 'backend\bin\optimizer\release-host-fixture.json'),(@{work=$work;local=$local}|ConvertTo-Json),[Text.UTF8Encoding]::new($false))
    Copy-ReleaseScripts $Source $install
    Copy-ReleaseData $Source $install
    Set-Owner $install 'S-1-5-32-544'
    $staged=[IO.File]::ReadAllText((Join-Path $install 'backend\scripts\BrandCompatibility.Common.ps1'))
    Check ($staged.Contains('$script:RooIndustriesRelease = $true') -and [IO.File]::ReadAllText((Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')).Contains('$script:RooIndustriesRelease = $false')) 'Staging stamps release mode into the shipped common script and the source checkout stays in dev mode'

    $cases=[ordered]@{}
    $cases['an administrator-only folder below the drive root, whose root lets users add folders']=@{path=(New-Script (Join-Path $base 'protected') $adminOnly);expect='accepted'}
    $cases['the same file through an upper-case path']=@{path=$cases[0].path.ToUpperInvariant();expect='accepted'}
    $cases['a script standard users can change']=@{path=(New-Script (Join-Path $base 'file') $adminOnly);expect='refused'}
    $null=icacls $cases[2].path /grant '*S-1-5-32-545:(M)'
    New-Level (Join-Path $base 'ancestor') ($readable+'(A;;0x1301bf;;;BU)')
    $cases['a folder standard users can change, above an administrator-only folder']=@{path=(New-Script (Join-Path $base 'ancestor\inner') $adminOnly);expect='refused'}
    New-Level (Join-Path $base 'append') ($readable+'(A;;0x1200ad;;;BU)')
    $cases['a folder below the drive root that lets users add folders']=@{path=(New-Script (Join-Path $base 'append\inner') $adminOnly);expect='refused'}
    New-Level (Join-Path $base 'inherit') ($readable+'(A;OICIIO;0x1301bf;;;BU)')
    $cases['a folder whose new children standard users could change']=@{path=(New-Script (Join-Path $base 'inherit\inner') $adminOnly);expect='refused'}
    New-Level (Join-Path $base 'creator') ($readable+'(A;OICIIO;GA;;;CO)')
    $cases['a folder whose new children their creator controls']=@{path=(New-Script (Join-Path $base 'creator\inner') $adminOnly);expect='accepted'}
    New-Level (Join-Path $base 'users-owned') $readable;Set-Owner (Join-Path $base 'users-owned') 'S-1-5-32-545'
    $cases['a folder owned by the Users group']=@{path=(New-Script (Join-Path $base 'users-owned\inner') $adminOnly);expect='refused'}
    $link=Join-Path $base 'linked';$null=cmd /c mklink /J $link (Join-Path $base 'protected');$links+=$link
    $cases['a script reached through a junction to the protected folder']=@{path=(Join-Path $link 'run.ps1');expect='refused'}
    New-Level (Join-Path $base 'protected\folder.ps1') $adminOnly
    $cases['a folder where the script should be']=@{path=(Join-Path $base 'protected\folder.ps1');expect='refused'}
    $cases['a script that is missing']=@{path=(Join-Path $base 'protected\missing.ps1');expect='refused'}
    [IO.File]::WriteAllText($tempScript,'exit 0')
    $cases['a script in the user''s temp folder']=@{path=$tempScript;expect='refused'}
    $cases['the shipped startup script of an administrator-only install']=@{path=(Join-Path $install 'backend\scripts\Start-RooIndustriesTimer.ps1');expect='accepted'}
    $list=Join-Path $OutDir 'paths.txt'
    [IO.File]::WriteAllLines($list,[string[]]@($cases.Values|ForEach-Object {$_.path}))
    $native=Invoke-Host $install @('decide',$list)
    $index=0
    foreach($name in $cases.Keys){
        $case=$cases[$name];$cs=[string]$native.output[$index];$index++
        $script:RooIndustriesRelease=$true
        $ps=if(Test-RooIndustriesProtectedScript $case.path){'accepted'}else{'refused'}
        Check ($ps -eq $case.expect -and $cs -eq $case.expect) ('Both deciders have '+$case.expect+' '+$name) ('ps='+$ps+' cs='+$cs+' path='+$case.path)
    }
    $script:RooIndustriesRelease=$false
    Check (Test-RooIndustriesProtectedScript $tempScript) 'A source checkout leaves any folder to the developer'

    $inventory=& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $Source 'backend\scripts\Get-InstalledAppInventory.ps1')|Out-String|ConvertFrom-Json
    $appx=$null
    foreach($candidate in @($inventory.apps|Where-Object {$_.sourceIdentity.kind -eq 'appx'}|Select-Object -First 5)){
        $sourcePlan=Invoke-Preview (Join-Path $Source 'backend\scripts') $candidate.appId 'source-preview'
        if($sourcePlan.status -eq 'preview'){$appx=$candidate;break}
    }
    Check ($null -ne $appx -and @($sourcePlan.data.entries).Count -eq 1) 'A Store app removal preview from a writable source checkout still creates a plan' ($sourcePlan|ConvertTo-Json -Compress -Depth 4)
    if(-not $appx){throw 'No Store app on this PC could be previewed from the source checkout.'}
    $scripts=Join-Path $install 'backend\scripts'
    $plan=Invoke-Preview $scripts $appx.appId 'installed-preview'
    Check ($plan.status -eq 'preview' -and @($plan.data.entries).Count -eq 1) 'The installed Store app removal preview creates a plan from an administrator-only install' ($plan|ConvertTo-Json -Compress -Depth 4)
    $remover=Join-Path $scripts 'Remove-RooIndustriesAppx.ps1'
    $null=icacls $remover /grant '*S-1-5-32-545:(M)'
    $plan=Invoke-Preview $scripts $appx.appId 'writable-remover-preview'
    Check ($plan.status -eq 'failed' -and $null -eq $plan.data -and $plan.errors[0].message -ceq ('The app''s PowerShell helper '+$remover+' is not in an administrator-only folder, so it was not run. Install the app again.')) 'With only its nested removal script writable, the installed preview refuses before a plan is created' ($plan|ConvertTo-Json -Compress -Depth 4)

    $timerScript=Join-Path $install 'backend\scripts\Start-RooIndustriesTimer.ps1'
    $refusal='The app''s PowerShell helper '+$timerScript+' is not in an administrator-only folder, so it was not run. Install the app again.'
    $receiptPath=Join-Path $control 'startup.json'
    Open-Base
    try{$refused=Invoke-Host $install @('on',$control)}finally{Close-Base}
    Check ($refused.exit -eq 1 -and ($refused.output -join "`n") -ceq $refusal -and -not (Test-Probe) -and -not (Test-Path -LiteralPath $control)) 'Turning the sign-in timer on from an install below a folder standard users can change refuses before any task, receipt or folder is made' ($refused.output -join ' | ')
    $made=Invoke-Host $install @('on',$control)
    Check ($made.exit -eq 0 -and (Test-Probe) -and (Test-Path -LiteralPath $receiptPath)) 'The same install, administrator-only again, registers its task and receipt' ($made.output -join ' | ')
    $keptXml=Get-ProbeXml
    $kept=[IO.File]::ReadAllText($receiptPath)
    Open-Base
    try{
        $refused=Invoke-Host $install @('on',$control)
        Check ($refused.exit -eq 1 -and ($refused.output -join "`n") -ceq $refusal -and (Get-ProbeXml) -ceq $keptXml -and [IO.File]::ReadAllText($receiptPath) -ceq $kept) 'Once a folder above the registered install lets standard users change it, on from that install refuses and leaves the task and receipt as they were' ($refused.output -join ' | ')
        $repair=Invoke-Host $install @('refresh',$control)
        Check ($repair.exit -eq 0 -and ($repair.output -join "`n") -ceq 'timer startup needs repair: The timer''s sign-in files in the app''s install folder are missing or not protected. Install the app again to repair it.' -and (Get-ProbeXml) -ceq $keptXml -and [IO.File]::ReadAllText($receiptPath) -ceq $kept) 'Once a folder above the registered install lets standard users change it, refresh from that install reports it needs repair and leaves the task and receipt as they were' ($repair.output -join ' | ')
    }finally{Close-Base}
    $off=Invoke-Host $install @('off',$control)
    Check ($off.exit -eq 0 -and -not (Test-Probe) -and -not (Test-Path -LiteralPath (Join-Path $control 'startup.json'))) 'Turning it off removes the task and receipt' ($off.output -join ' | ')
}catch{
    Check $false 'The check ran to the end' $_.Exception.Message
}finally{
    if($opened){try{Close-Base}catch{Check $false 'The check restored its folder permissions' $_.Exception.Message}}
    try{if(Test-Probe){$null=Invoke-Host $install @('off',$control)}}catch{Check $false 'The check removed its timer task' $_.Exception.Message}
    foreach($link in $links){try{if(Test-Path -LiteralPath $link){[IO.Directory]::Delete($link)}}catch{Check $false 'The check removed its junction' $_.Exception.Message}}
    try{if(Test-Path -LiteralPath $tempScript){Remove-Item -LiteralPath $tempScript -Force}}catch{Check $false 'The check removed its temp script' $_.Exception.Message}
    $taskLeft=$true;try{$taskLeft=Test-Probe}catch{Check $false 'The check asked Task Scheduler for its timer task' $_.Exception.Message}
    if($taskLeft){Check $false 'The check kept its receipt and fixture install because its timer task may remain' ((Split-Path $control)+' | '+$base)}
    else{foreach($folder in $base,(Split-Path $control)){try{if(Test-Path -LiteralPath $folder){Remove-Item -LiteralPath $folder -Recurse -Force}}catch{Check $false ('The check removed '+$folder) $_.Exception.Message}}}
    $left=@($(if(Test-Path -LiteralPath $base){'fixture folder'}),$(if(Test-Path -LiteralPath (Split-Path $control)){'timer folder'}),$(if($taskLeft){'timer task'}))|Where-Object {$_}
    Check (-not $left.Count) 'The check removed its folders and timer task' ($left -join ', ')
    $rows|ConvertTo-Json -Depth 4|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
}
if(@($rows|Where-Object {-not $_.passed}).Count){exit 1}
