param([Parameter(Mandatory=$true)][string]$Runner,[Parameter(Mandatory=$true)][string]$OutDir,[Alias('Before')][switch]$LegacyBefore,[string[]]$Only=@(),[string]$LauncherCommon,[Parameter(Mandatory)][string]$ExpectedMachine)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '..\Shared\FixtureTree.ps1')
if(-not $LauncherCommon){$LauncherCommon=Join-Path $PSScriptRoot 'LauncherChecks.Common.ps1'}
$Only=@($Only|ForEach-Object {$_ -split ','})
if($env:COMPUTERNAME -ine $ExpectedMachine){throw 'Wrong fixture computer'}
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
if(-not([Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))){throw 'Fixture requires elevation'}
$OutDir=[IO.Path]::GetFullPath($OutDir)
$parent=Split-Path $OutDir -Parent
$standalone=$parent -ieq 'C:\Windows\Temp\roo-industries-percent-folders'
$integration=(Split-Path $parent -Leaf) -match '^roo-industries-final-run-[a-f0-9]{32}$'
if(-not ($standalone -or $integration) -or (Split-Path $OutDir -Leaf) -notmatch '^recovery-epochs-[a-z0-9-]+$'){
    throw 'Wrong fixture frame'
}
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($Runner,[ref]$tokens,[ref]$errors)
if($errors.Count){throw ($errors|Out-String)}
foreach($f in $ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)){. ([scriptblock]::Create($f.Extent.Text))}
$backup=$OutDir
Assert-RecoveryEvidenceParent
New-SealedDirectory $OutDir
$compile=Join-Path $OutDir 'compilation'
$oldTempRoot=$env:TEMP
$oldTmpRoot=$env:TMP
try {
New-SealedDirectory $compile
$env:TEMP=$compile
$env:TMP=$compile
$nativeInvoker=${function:Invoke-Native}
if(-not(Test-Path -LiteralPath $LauncherCommon)){$LauncherCommon=Join-Path $PSScriptRoot '..\LoadTimes\LauncherChecks.Common.ps1'}
if(Test-Path -LiteralPath $LauncherCommon){$ct=$null;$ce=$null;$ca=[Management.Automation.Language.Parser]::ParseFile($LauncherCommon,[ref]$ct,[ref]$ce);if($ce.Count){throw 'Launcher common parser failed'};foreach($f in $ca.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Process-Row','Stop-ProcessRow'},$false)){. ([scriptblock]::Create($f.Extent.Text))}}
$ownershipCommon=Join-Path $PSScriptRoot 'CleanupOwnership.Common.ps1';if(-not(Test-Path -LiteralPath $ownershipCommon)){$ownershipCommon=Join-Path $PSScriptRoot '..\LoadTimes\CleanupOwnership.Common.ps1'};. $ownershipCommon
$results=[Collections.Generic.List[object]]::new()
function Assert([bool]$Ok,[string]$Label){if(-not$Ok){throw $Label}}
function Log([string]$s){Add-Content -LiteralPath (Join-Path $OutDir 'runner.log') -Value $s}
function Check([bool]$Ok,[string]$Name,[string]$Detail=''){
    if($reportReceipts){
        $results.Add(@{name=$Name;passed=$Ok;error=$Detail})
    } else {Assert $Ok ($Name+' '+$Detail)}
}
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
namespace RooIndustriesRecoveryFixture {
    public static class Native {
        [DllImport("advapi32.dll", EntryPoint="SetFileSecurityW", CharSet=CharSet.Unicode, SetLastError=true)]
        public static extern bool Set(string p, uint i, byte[] d);
    }
    public sealed class OwnedRegistryKey : IDisposable {
        [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
        static extern int RegCreateKeyEx(SafeRegistryHandle key, string path, int reserved, string name,
            int options, int access, IntPtr security, out SafeRegistryHandle handle, out int disposition);

        public readonly string Path = @"Software\RooIndustriesRecoverySafety-" + Guid.NewGuid().ToString("N");

        public OwnedRegistryKey() {
            SafeRegistryHandle handle;
            int disposition;
            int status = RegCreateKeyEx(Registry.CurrentUser.Handle, Path, 0, null, 0, 0x20019,
                IntPtr.Zero, out handle, out disposition);
            if (status != 0) throw new System.ComponentModel.Win32Exception(status);
            handle.Dispose();
            if (disposition != 1) throw new InvalidOperationException("Registry fixture already exists");
        }

        public void Dispose() {
            Registry.CurrentUser.DeleteSubKeyTree(Path);
        }
    }
}
'@
function Fixture([string]$CaseName,[switch]$Present,[switch]$InheritedAce,[switch]$AdminGroup,[switch]$Epoch,[switch]$EmptyRegistry,[scriptblock]$Seed={}){
 $script:epochDir=$null;$script:PreparedRecoveryPlan=$null
 $script:case=Join-Path $frame $CaseName
 New-SealedDirectory $case
 $script:local=Join-Path $case 'local';[IO.Directory]::CreateDirectory($local)|Out-Null
 $script:backup=Join-Path $case 'backup'
 $script:sid=$identity.User.Value
 $script:rooHklm='HKEY_CURRENT_USER\'+$registry.Path+'\'+$CaseName+'\RooIndustries'
 $script:stateKey=$rooHklm+'OptimizationSuite';$script:markerKey=$rooHklm+'\OptimizationSuite\GovernorRoots'
 if(-not$EmptyRegistry){[void](New-Item -Path ('Registry::'+$markerKey) -Force)
 [void](New-Item -Path ('Registry::'+$stateKey+'\Tweaks\'+$sid) -Force)
 Set-ItemProperty -LiteralPath ('Registry::'+$stateKey+'\Tweaks\'+$sid) -Name State -Value ([byte[]](1,2,3)) -Type Binary}
 $script:name='RooIndustriesOptimizationSuite';$script:path=Join-Path $local $name
 if($Present){[IO.Directory]::CreateDirectory($path)|Out-Null;[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'baseline');[IO.Directory]::CreateDirectory((Join-Path $path 'nested'))|Out-Null;[IO.File]::WriteAllText((Join-Path $path 'nested\nested.txt'),'nested-baseline');$aceFlags=if($InheritedAce){'OICIID'}else{'OICI'};$group=if($AdminGroup){'BA'}else{$sid -replace '-[0-9]+$','-513'};$raw=[Security.AccessControl.RawSecurityDescriptor]::new(('O:BAG:'+$group+'D:(A;'+$aceFlags+';FA;;;SY)(A;'+$aceFlags+';FA;;;BA)(A;'+$aceFlags+';FA;;;'+$sid+')'));$bytes=New-Object byte[] $raw.BinaryLength;$raw.GetBinaryForm($bytes,0);foreach($i in @(Get-Item -LiteralPath $path)+@(Get-ChildItem -LiteralPath $path -Recurse)){Assert ([RooIndustriesRecoveryFixture.Native]::Set($i.FullName,7,$bytes)) 'Native fixture ACL failed'};Assert ((Get-Acl -LiteralPath $path).Sddl -notmatch 'D:AI') 'Fixture is not raw D:'}
 $script:app=Join-Path $case 'installed'
 $script:Evidence=Join-Path $case 'evidence'
 [IO.Directory]::CreateDirectory($Evidence)|Out-Null
 if($Epoch -and -not $EmptyRegistry){
    $v=@{
        schemaVersion=1;revision='before';profiles=@();history=@();held=@();controls=@();createdKeys=@();notices=@()
        context=@{owner=@{userSid=$sid;machine=$env:COMPUTERNAME};storeId='fixture';windowsBuild=1;edition='fixture'}
    }
    $bytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $v -Depth 30 -Compress))
    Set-ItemProperty -LiteralPath ('Registry::'+$stateKey+'\Tweaks\'+$sid) -Name State -Value $bytes -Type Binary
 }
 $script:personalize='Registry::'+($rooHklm+'AuxPersonalize');$script:userEnvironment='Registry::'+($rooHklm+'AuxEnvironment');$script:plantedName='DOTNET_STARTUP_HOOKS';$script:plantedValue='C:\RooIndustriesNoSuchFolder\hook.dll';New-Item -Path $personalize,$userEnvironment -Force|Out-Null
 &$Seed
 $script:baseline=[pscustomobject]@{backupFormat=3;localSiblings=@(Get-ChildItem -LiteralPath $local -Directory|ForEach-Object Name);rooHklmFingerprint=(Get-RegistryFingerprint $rooHklm);tweakStateKey=(Get-RegistryFingerprint $stateKey)}
 if($LegacyBefore){[IO.Directory]::CreateDirectory($backup)|Out-Null;if($Present){$c=Invoke-Native robocopy.exe @($path,(Join-Path $backup $name),'/E','/COPYALL','/DCOPY:DAT','/R:0','/W:0');@(Get-TreeFingerprint $path)|Set-Content -LiteralPath (Join-Path $backup ($name+'.fingerprint.txt'))};$baseline|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $backup 'machine-state.json');Invoke-Native reg.exe @('export',$rooHklm,(Join-Path $backup 'hklm-roo-industries.reg'),'/y')|Out-Null;Invoke-Native reg.exe @('export',$stateKey,(Join-Path $backup 'tweak-state.reg'),'/y')|Out-Null}
 else {New-RecoveryScope $baseline}
}
function Seal-FixtureManifest([string]$Path){$acl=[Security.AccessControl.FileSecurity]::new();$acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)');Set-Acl -LiteralPath $Path -AclObject $acl}
function Expect-Refusal([scriptblock]$Action,[string]$Label){$refused=$false;try{&$Action}catch{$refused=$true;Log ($Label+': '+$_.Exception.Message)};Assert $refused ($Label+' did not refuse')}
function Owned-Tree([scriptblock]$Mutation){$b=@(Get-TreeFingerprint $path);&$Mutation;if(-not$LegacyBefore){Register-RecoveryMutation 'folder' $name $b @(Get-TreeFingerprint $path) 'fixture'}}
function OutsideRegistryGuard { $k=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software');try{ConvertTo-Json -InputObject @($k.GetValueNames()|Sort-Object|ForEach-Object {@{name=$_;kind=[string]$k.GetValueKind($_);value=$k.GetValue($_,$null,'DoNotExpandEnvironmentNames')}}) -Depth 30 -Compress}finally{$k.Dispose()} }
$outsideRegistryBefore=OutsideRegistryGuard
function Case([string]$Label,[scriptblock]$Body){
    if($Only.Count -and $Only -notcontains $Label){return}
    Set-Item Function:Invoke-Native $nativeInvoker
    $frame=Join-Path $OutDir ('f'+$results.Count)
    $first=$results.Count
    try {
        New-SealedDirectory $frame
        try {
            $registry=[RooIndustriesRecoveryFixture.OwnedRegistryKey]::new()
            try {& $Body} finally {$registry.Dispose()}
        } finally {Remove-RooIndustriesFixtureTree $frame}
        Assert ((OutsideRegistryGuard) -ceq $outsideRegistryBefore) 'A scenario wrote outside its registry fixture'
        $results.Add(@{name=$Label;passed=$true})
    } catch {
        Log ($_.InvocationInfo.PositionMessage+' '+$_.ScriptStackTrace)
        $results.Add(@{name=$Label;passed=$false;error=("step=$Label "+$_.Exception.Message)})
    }
    for($i=$first;$i -lt $results.Count;$i++){
        $result=$results[$i]
        if($result.passed){'PASS '+$result.name}else{'FAIL '+$result.name+' :: '+$result.error}
    }
}
Case 'raw-D-backup-and-restore' {Fixture 'raw-D' -Present;if($LegacyBefore){Assert (@(Compare-Object @(Get-TreeFingerprint $path) @(Get-TreeFingerprint (Join-Path $backup $name))).Count -eq 0) 'Raw D: changed during legacy backup'}else{Owned-Tree {[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'test-write')};Restore-AppData;Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'baseline') 'Baseline bytes not restored';Assert ((Get-Acl -LiteralPath $path).Sddl -notmatch 'D:AI') 'Raw D: lost';Assert (Test-Path -LiteralPath (Join-Path $backup 'restore-journal.json')) 'Recovery journal absent';Assert (@(Get-ChildItem -LiteralPath $backup -Directory|Where-Object Name -like 'asnow-*').Count -gt 0) 'As-now missing'}}
Case 'source-drift-during-copy' {Fixture 'source-drift';[IO.Directory]::CreateDirectory($path)|Out-Null;[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'baseline');$original=${function:Invoke-Native};$script:driftPath=$path;Set-Item Function:Invoke-Native {param($File,$Arguments,$Stdin);if($File -like '*robocopy*'){[IO.File]::WriteAllText((Join-Path $driftPath 'original.txt'),'outside-during-copy')};$r=&$nativeInvoker $File $Arguments $Stdin;$r};if($LegacyBefore){Expect-Refusal {$initial=@(Get-TreeFingerprint $path);$c=Invoke-Native robocopy.exe @($path,(Join-Path $case 'copy'),'/E','/COPYALL');$after=@(Get-TreeFingerprint $path);Assert (@(Compare-Object $after @(Get-TreeFingerprint (Join-Path $case 'copy'))).Count -eq 0) 'source drift'} 'source drift'}else{Expect-Refusal {Copy-VerifiedTree $path (Join-Path $case 'copy')} 'source drift'};Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'outside-during-copy') 'Source edited data lost'}
Case 'live-drift-after-capture' {Fixture 'live-drift' -Present;Owned-Tree {[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'owned')};$script:driftPath=$path;Set-Item Function:Invoke-Native {param($File,$Arguments,$Stdin);$r=&$nativeInvoker $File $Arguments $Stdin;if($File -like '*robocopy*'){[IO.File]::WriteAllText((Join-Path $driftPath 'original.txt'),'outside-after-capture')};$r};Expect-Refusal {Restore-AppData} 'live drift';Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'outside-after-capture') 'Live edit lost'}
Case 'clone-failure-keeps-live' {Fixture 'failed-clone' -Present;Owned-Tree {[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'owned')};Set-Item Function:Invoke-Native {param($File,$Arguments,$Stdin);if($File -like '*robocopy*'){return [pscustomobject]@{Exit=8;Text='fixture copy failure'}};&$nativeInvoker $File $Arguments $Stdin};Expect-Refusal {Restore-AppData} 'clone failure';Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'owned') 'Failed clone touched live'}
Case 'absent-baseline-owned-tree-quarantine' {Fixture 'absent';Owned-Tree {[IO.Directory]::CreateDirectory($path)|Out-Null;[IO.File]::WriteAllText((Join-Path $path 'test.txt'),'owned')};Restore-AppData;Assert (-not(Test-Path -LiteralPath $path)) 'Owned tree still live';Assert (@(Get-ChildItem -LiteralPath $backup -Directory|Where-Object Name -like 'quarantine-*').Count -eq 1) 'Owned tree not quarantined'}
Case 'unrelated-sibling-survives' {Fixture 'sibling';$other=Join-Path $local 'AnotherOptimizationSuiteProduct';[IO.Directory]::CreateDirectory($other)|Out-Null;[IO.File]::WriteAllText((Join-Path $other 'keep.txt'),'unrelated');try{Restore-AppData}catch{Log $_.Exception.Message};Assert ([IO.File]::ReadAllText((Join-Path $other 'keep.txt')) -ceq 'unrelated') 'Unrelated sibling lost'}
Case 'other-SID-marker-and-product-survive' {Fixture 'registry';$otherSid='S-1-5-21-111-222-333-444';Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name 'C:\OtherRoot' -Value $otherSid;Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name 'C:\OtherRoot|protected-at' -Value ([long]12345) -Type QWord;$otherKey=$rooHklm+'\OtherProduct';New-Item -Path ('Registry::'+$otherKey) -Force|Out-Null;Set-ItemProperty -LiteralPath ('Registry::'+$otherKey) -Name Keep -Value 'unrelated';try{Restore-AppData}catch{Log $_.Exception.Message};Assert ((Get-ItemPropertyValue -LiteralPath ('Registry::'+$markerKey) -Name 'C:\OtherRoot') -ceq $otherSid) 'Other SID marker lost';Assert ((Get-ItemPropertyValue -LiteralPath ('Registry::'+$otherKey) -Name Keep) -ceq 'unrelated') 'Other product lost'}
foreach($mode in 'missing','corrupt'){Case ('baseline-export-'+$mode+'-keeps-live') {Fixture ('export-'+$mode) -Present;Owned-Tree {[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'owned')};$export=Join-Path $backup 'tweak-state.reg';if($mode -eq 'missing'){Move-Item -LiteralPath $export -Destination ($export+'.retained')}else{[IO.File]::WriteAllText($export,'invalid export')};Expect-Refusal {Restore-AppData} $mode;Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'owned') 'Invalid export touched live'}}
Case 'unowned-new-product-tree-refuses' {Fixture 'unowned';[IO.Directory]::CreateDirectory($path)|Out-Null;[IO.File]::WriteAllText((Join-Path $path 'keep.txt'),'unowned');Expect-Refusal {Restore-AppData} 'unowned tree';Assert (Test-Path -LiteralPath (Join-Path $path 'keep.txt')) 'Unowned tree lost'}
Case 'journal-reuse-refuses' {Fixture 'reuse' -Present;if(-not$LegacyBefore){Restore-AppData;Expect-Refusal {Restore-AppData} 'reused journal'}else{Restore-AppData;Expect-Refusal {Restore-AppData} 'reused legacy cleanup'}}

Case 'cross-parent-actual-move-raw-root-ACL' {Fixture 'move-ACL';[IO.Directory]::CreateDirectory($path)|Out-Null;[IO.File]::WriteAllText((Join-Path $path 'inherited.txt'),'modern-inheritance');$b=@(Get-TreeFingerprint $path);$sealed=Join-Path $case 'sealed-parent';$a=[Security.AccessControl.DirectorySecurity]::new();$a.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)');[IO.Directory]::CreateDirectory($sealed)|Out-Null;Set-Acl -LiteralPath $sealed -AclObject $a;$dest=Join-Path $sealed 'moved';[IO.Directory]::Move($path,$dest);$moved=@(Get-TreeFingerprint $dest);Log ('Cross-parent move before='+($b -join ' ')+' after='+($moved -join ' '));if(-not$LegacyBefore){Restore-RecoveryDescriptors @($b|ForEach-Object {$_|ConvertFrom-Json}) $dest};Log ('Cross-parent repaired='+(@(Get-TreeFingerprint $dest) -join ' '));Assert (@(Compare-Object $b @(Get-TreeFingerprint $dest) -CaseSensitive).Count -eq 0) 'Actual move changed raw descriptor'}
Case 'owned-State-only-and-unrelated-registry' {Fixture 'owned-State';$key=$stateKey+'\Tweaks\'+$sid;$before=Get-RecoveryRegistryValue $key 'State';Set-ItemProperty -LiteralPath ('Registry::'+$key) -Name State -Value ([byte[]](4,5,6)) -Type Binary;if(-not$LegacyBefore){Register-RecoveryMutation 'registry' ([pscustomobject]@{key=$key;name='State'}) @($before) @(Get-RecoveryRegistryValue $key 'State') 'fixture'};$other=$rooHklm+'\OtherProduct';New-Item -Path ('Registry::'+$other) -Force|Out-Null;Set-ItemProperty -LiteralPath ('Registry::'+$other) -Name Keep -Value 'keep';Restore-AppData;Assert ((Get-RecoveryRegistryValue $key 'State') -ceq $before) 'Owned State not restored';Assert ((Get-ItemPropertyValue -LiteralPath ('Registry::'+$other) -Name Keep) -ceq 'keep') 'Unrelated value lost'}
Case 'owned-State-drift-before-mutation-refuses' {Fixture 'State-drift';$key=$stateKey+'\Tweaks\'+$sid;$before=Get-RecoveryRegistryValue $key 'State';Set-ItemProperty -LiteralPath ('Registry::'+$key) -Name State -Value ([byte[]](4,5,6)) -Type Binary;if(-not$LegacyBefore){Register-RecoveryMutation 'registry' ([pscustomobject]@{key=$key;name='State'}) @($before) @(Get-RecoveryRegistryValue $key 'State') 'fixture'};Set-ItemProperty -LiteralPath ('Registry::'+$key) -Name State -Value ([byte[]](7,8,9)) -Type Binary;Expect-Refusal {Restore-AppData} 'State drift';Assert (((Get-Item -LiteralPath ('Registry::'+$key)).GetValue('State') -join ',') -ceq '7,8,9') 'Outside State edit lost'}
Case 'ADS-refuses-without-loss' {Fixture 'ADS' -Present;Set-Content -LiteralPath (Join-Path $path 'original.txt') -Stream extra -Value 'stream' -NoNewline;Expect-Refusal {Copy-VerifiedTree $path (Join-Path $case 'copy')} 'ADS';Assert ((Get-Content -LiteralPath (Join-Path $path 'original.txt') -Stream extra -Raw) -ceq 'stream') 'ADS lost'}


Case 'missing-manifest-keeps-live' {Fixture 'missing-manifest' -Present;Owned-Tree {[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'owned')};$m=(Join-Path $backup $name)+'.manifest.json';Move-Item -LiteralPath $m -Destination ($m+'.retained');Expect-Refusal {Restore-AppData} 'missing manifest';Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'owned') 'Missing manifest touched live'}
Case 'incomplete-scope-keeps-live' {Fixture 'incomplete-scope' -Present;$f=Join-Path $backup 'recovery-scope.json';$v=Get-Content -LiteralPath $f -Raw|ConvertFrom-Json;$v.PSObject.Properties.Remove('exports');$v|ConvertTo-Json -Depth 30|Set-Content -LiteralPath $f;Expect-Refusal {Restore-AppData} 'incomplete scope';Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'baseline') 'Incomplete scope touched live'}
Case 'untrusted-recovery-evidence-refuses' {Fixture 'untrusted-evidence' -Present;$acl=Get-Acl -LiteralPath $backup;$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-32-545'),'Modify','ContainerInherit, ObjectInherit','None','Allow'));Set-Acl -LiteralPath $backup -AclObject $acl;Expect-Refusal {Restore-AppData} 'untrusted evidence';Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'baseline') 'Untrusted evidence touched live'}


Case 'raw-D-inherited-ACE-original-layout' {Fixture 'raw-D-inherited' -Present -InheritedAce;$b=@(Get-TreeFingerprint $path);if($LegacyBefore){Assert (@(Compare-Object $b @(Get-TreeFingerprint (Join-Path $backup $name)) -CaseSensitive).Count -eq 0) 'Original inherited D: descriptor changed during legacy backup'}else{Owned-Tree {[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'owned')};Restore-AppData;Assert (@(Compare-Object $b @(Get-TreeFingerprint $path) -CaseSensitive).Count -eq 0) 'Original inherited raw D: layout not restored'}}

Case 'raw-D-admin-group' {Fixture 'raw-D-admin' -Present -AdminGroup;$b=@(Get-TreeFingerprint $path);if($LegacyBefore){Assert (@(Compare-Object $b @(Get-TreeFingerprint (Join-Path $backup $name)) -CaseSensitive).Count -eq 0) 'Raw D: admin group changed during legacy backup'}else{Owned-Tree {[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'owned')};Restore-AppData;Assert (@(Compare-Object $b @(Get-TreeFingerprint $path) -CaseSensitive).Count -eq 0) 'Raw D: admin group not restored'}}


Case 'audit-ACL-refuses-without-loss' {Fixture 'audit-ACL' -Present;$acl=Get-Acl -LiteralPath $path -Audit;$acl.AddAuditRule([Security.AccessControl.FileSystemAuditRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-1-0'),'WriteData','Success'));Set-Acl -LiteralPath $path -AclObject $acl;$audit=(Get-Acl -LiteralPath $path -Audit).Sddl;Assert ($audit -match 'S:') 'Audit fixture was not installed';Expect-Refusal {Copy-VerifiedTree $path (Join-Path $case 'copy')} 'audit ACL';Assert ((Get-Acl -LiteralPath $path -Audit).Sddl -ceq $audit) 'Audit ACL changed'}
Case 'wrapped-fixture-refusal-fails-run' {
    $OutDir=$frame
    $Evidence=$frame
    $Phase='validators'
    $knownSkips=@{}
    $reportReceipts=$true
    $results=[Collections.Generic.List[object]]::new()
    $message='Cleanup: Delete failed for <root>: step=fixture-root-link Refusing a linked fixture root'
    Run 'wrapped-cleanup' {'PASS owner';$message}
    $expected='FAIL wrapped-cleanup :: '+$message
    $rows=Get-Content -LiteralPath (Join-Path $Evidence 'validators-wrapped-cleanup.txt') -Encoding UTF8
    Assert ($rows -ccontains $expected) 'The worker refusal did not reach the failed row'
    Assert ($results.Count -eq 1 -and !$results[0].passed) 'The wrapped refusal did not fail the run'
    Assert ($results[0].error -ceq $expected) 'The failed run lost the refusal text'
    $lines=Get-Content -LiteralPath (Join-Path $OutDir 'runner.log')
    Assert ($lines -ccontains $expected) 'The refusal was absent from the log'
}
Case 'reparse-refuses-without-traversal' {
    Fixture 'reparse' -Present
    $external=Join-Path $case 'external'
    [IO.Directory]::CreateDirectory($external)|Out-Null
    $keep=Join-Path $external 'keep.txt'
    [IO.File]::WriteAllText($keep,'outside')
    $link=Join-Path $path 'junction'
    $nested=Join-Path $external 'nested'
    $other=Join-Path $case 'other'
    [void][IO.Directory]::CreateDirectory($other)
    New-Item -ItemType Junction -Path $nested -Value $other|Out-Null
    New-Item -ItemType Junction -Path $link -Value $external|Out-Null
    $group=[Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid
    $admins=[Security.Principal.SecurityIdentifier]::new($group,$null)
    $acl=Get-Acl -LiteralPath $external
    $deny=[Security.AccessControl.FileSystemAccessRule]::new($admins,'DeleteSubdirectoriesAndFiles','Deny')
    $acl.AddAccessRule($deny)
    Set-Acl -LiteralPath $external -AclObject $acl
    $before=(Get-Acl -LiteralPath $external).Sddl
    function Assert-Sibling {
        Assert ((Get-Acl -LiteralPath $external).Sddl -ceq $before) 'Sibling permissions changed'
        Assert ([IO.File]::ReadAllText($keep) -ceq 'outside') 'Sibling contents changed'
        $flags=[IO.File]::GetAttributes($nested)
        Assert ([bool]($flags -band [IO.FileAttributes]::ReparsePoint)) 'Sibling junction changed'
    }
    Expect-Refusal {Copy-VerifiedTree $path (Join-Path $case 'copy')} 'reparse'
    Assert ([IO.File]::ReadAllText($keep) -ceq 'outside') 'Reparse target changed'
    foreach($kind in 'root','ancestor'){
        $target=if($kind -eq 'root'){$link}else{Join-Path $link 'keep.txt'}
        $failure=$null
        try {Remove-RooIndustriesFixtureTree $target -ResetDeny -IfPresent}
        catch {$failure=$_.Exception.Message}
        Assert ($failure -like "step=fixture-$kind-link *") "Missing linked $kind failure"
        Assert ([bool]([IO.File]::GetAttributes($link) -band [IO.FileAttributes]::ReparsePoint)) 'Root link lost'
        Assert-Sibling
    }
    Remove-RooIndustriesFixtureTree $path -ResetDeny
    Assert (-not [IO.Directory]::Exists($path)) 'The linked fixture was not removed'
    Assert-Sibling
}


Case 'exclusive-frame-race-keeps-existing-tree' {Fixture 'frame-race';$script:racePath=Join-Path $case 'unrelated-existing';[IO.Directory]::CreateDirectory($racePath)|Out-Null;[IO.File]::WriteAllText((Join-Path $racePath 'keep.txt'),'unrelated');$acl=(Get-Acl -LiteralPath $racePath).Sddl;Set-Item Function:Test-Path {param([string]$LiteralPath);if($LiteralPath -ceq $racePath){return $false};Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath};try{Expect-Refusal {New-SealedDirectory $racePath} 'exclusive existing frame'}finally{Remove-Item Function:Test-Path};Assert ((Get-Acl -LiteralPath $racePath).Sddl -ceq $acl) 'Existing frame ACL changed';Assert ([IO.File]::ReadAllText((Join-Path $racePath 'keep.txt')) -ceq 'unrelated') 'Existing frame data changed'}


Case 'registry-provider-aliases' {Fixture 'registry-alias';$alias=$stateKey.Replace('HKEY_CURRENT_USER\','HKCU\');Assert ((Get-RegistryFingerprint $alias) -ceq (Get-RegistryFingerprint $stateKey)) 'Provider alias lost an existing tree';Assert ((@(Get-RecoveryRegistry $alias)|ConvertTo-Json -Depth 10 -Compress) -ceq (@(Get-RecoveryRegistry $stateKey)|ConvertTo-Json -Depth 10 -Compress)) 'Alias snapshot disagrees';Assert ((Get-RecoveryRegistryValue ($alias+'\Tweaks\'+$sid) 'State') -ceq (Get-RecoveryRegistryValue ($stateKey+'\Tweaks\'+$sid) 'State')) 'Alias field read disagrees'}


Case 'owned-markers-only-preserve-other-SID' {Fixture 'owned-markers';$root=(Join-Path $local $name).ToUpperInvariant();$field=[pscustomobject]@{key=$markerKey;name=$root};$b=Get-RecoveryRegistryValue $markerKey $root;Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name $root -Value $sid;Register-RecoveryMutation 'registry' $field @($b) @(Get-RecoveryRegistryValue $markerKey $root) 'fixture';$protected=$root+'|protected-at';$field=[pscustomobject]@{key=$markerKey;name=$protected};$b=Get-RecoveryRegistryValue $markerKey $protected;Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name $protected -Value ([long]12345) -Type QWord;Register-RecoveryMutation 'registry' $field @($b) @(Get-RecoveryRegistryValue $markerKey $protected) 'fixture';Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name 'C:\OtherRoot' -Value 'S-1-5-21-111-222-333-444';Restore-AppData;Assert ((Get-RecoveryRegistryValue $markerKey $root) -ceq '<missing>') 'Owned root marker remains';Assert ((Get-RecoveryRegistryValue $markerKey $protected) -ceq '<missing>') 'Owned timestamp marker remains';Assert ((Get-ItemPropertyValue -LiteralPath ('Registry::'+$markerKey) -Name 'C:\OtherRoot') -ceq 'S-1-5-21-111-222-333-444') 'Other SID marker lost'}


Case 'exclusive-evidence-race-keeps-original' {Fixture 'evidence-race';$script:racePath=Join-Path $backup 'immutable.json';[IO.File]::WriteAllText($racePath,'original-evidence');$b=(Get-FileHash -LiteralPath $racePath).Hash;Set-Item Function:Test-Path {param([string]$LiteralPath);if($LiteralPath -ceq $racePath){return $false};Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath};try{Expect-Refusal {Save-RecoveryJson $racePath @{wrong=$true}} 'exclusive evidence'}finally{Remove-Item Function:Test-Path};Assert ((Get-FileHash -LiteralPath $racePath).Hash -ceq $b) 'Original evidence overwritten'}


Case 'cold-process-reuses-baseline-safely' {Fixture 'cold-process' -Present;$prior=$backup+'.native-temp';if(-not(Test-Path -LiteralPath $prior)){New-SealedDirectory $prior};$cold=Join-Path $case 'cold.ps1';$text='$ErrorActionPreference=''Stop''; $t=$null;$e=$null;$a=[Management.Automation.Language.Parser]::ParseFile('''+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Runner)+''',[ref]$t,[ref]$e);if($e.Count){throw ''parse''};foreach($f in $a.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)){. ([scriptblock]::Create($f.Extent.Text))};$backup='''+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($backup)+''';@(Get-TreeFingerprint '''+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($path)+''')|ConvertTo-Json|Set-Content -LiteralPath '''+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent((Join-Path $case 'cold-rows.json'))+''';exit 0';[IO.File]::WriteAllText($cold,$text);$child=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$cold) -Wait -PassThru -RedirectStandardOutput (Join-Path $case 'cold.out') -RedirectStandardError (Join-Path $case 'cold.err');Assert ($child.ExitCode -eq 0) 'Cold helper could not reuse baseline';$actual=Get-Content -LiteralPath (Join-Path $case 'cold-rows.json') -Raw|ConvertFrom-Json;Assert (@(Compare-Object @(Get-TreeFingerprint $path) @($actual) -CaseSensitive).Count -eq 0) 'Cold helper fingerprint differs'}


function Epoch-Write([string]$Text){[IO.Directory]::CreateDirectory($path)|Out-Null;[IO.File]::WriteAllText((Join-Path $path 'settings.json'),$Text)}
function Epoch-Restore([scriptblock]$Uninstall={}) { Invoke-EpochRecovery -Quiesce {} -Uninstall $Uninstall -AssertQuiescent {} }
Case 'epoch-two-sequence-uninstall-writes' {
 Fixture 'epoch-two' -Present -Epoch;$original=@(Get-TreeFingerprint $path)
 Open-RecoveryEpoch 'validators' -AssertIdle {};Epoch-Write 'validator';Epoch-Restore
 Assert (@(Compare-Object $original @(Get-TreeFingerprint $path) -CaseSensitive).Count -eq 0) 'Validator baseline not exact'
 Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Write 'before-uninstall';Epoch-Restore {Assert (Test-Path -LiteralPath (Join-Path $epochDir 'preuninstall-000000/RooIndustriesOptimizationSuite/settings.json')) 'Pre-uninstall settings evidence absent';[IO.File]::WriteAllText((Join-Path $path 'settings.json'),'uninstall-write')}
 Assert (@(Compare-Object $original @(Get-TreeFingerprint $path) -CaseSensitive).Count -eq 0) 'Installed baseline not exact'
 foreach($label in 'validators','installed'){$d=Join-Path $backup ('epoch-'+$label);foreach($f in 'lease.json','restore-journal.json','restore-complete.json','registry-asnow.json'){Assert (Test-Path -LiteralPath (Join-Path $d $f)) ('Epoch evidence missing '+$label+'/'+$f)}}
 Assert ([IO.File]::ReadAllText((Join-Path $backup 'epoch-installed/asnow-RooIndustriesOptimizationSuite/settings.json')) -ceq 'uninstall-write') 'Final as-now write missing'
}
Case 'epoch-between-baseline-drift-refuses' {Fixture 'epoch-between' -Present -Epoch;Open-RecoveryEpoch 'validators' -AssertIdle {};Epoch-Write 'owned';Epoch-Restore;[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'foreign-between');Set-ItemProperty -LiteralPath ('Registry::'+$stateKey+'\Tweaks\'+$sid) -Name State -Value ([byte[]](7,8,9)) -Type Binary;Expect-Refusal {Open-RecoveryEpoch 'installed' -AssertIdle {}} 'between epochs';Assert (-not(Test-Path -LiteralPath (Join-Path $backup 'epoch-installed'))) 'Drift opened epoch';Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'foreign-between') 'Between drift lost';Assert (((Get-Item -LiteralPath ('Registry::'+$stateKey+'\Tweaks\'+$sid)).GetValue('State') -join ',') -ceq '7,8,9') 'Registry drift between epochs lost'}
Case 'epoch-unknown-sibling-survives' {Fixture 'epoch-sibling' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Write 'owned';$other=Join-Path $local 'AnotherOptimizationSuiteProduct';[IO.Directory]::CreateDirectory($other)|Out-Null;[IO.File]::WriteAllText((Join-Path $other 'keep.txt'),'foreign');Epoch-Restore;Assert ([IO.File]::ReadAllText((Join-Path $other 'keep.txt')) -ceq 'foreign') 'Foreign sibling lost'}
Case 'epoch-unknown-root-file-refuses' {Fixture 'epoch-unknown' -Present -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};[IO.File]::WriteAllText((Join-Path $path 'unknown.txt'),'foreign');Expect-Refusal {Epoch-Restore} 'unknown root file';Assert ([IO.File]::ReadAllText((Join-Path $path 'unknown.txt')) -ceq 'foreign') 'Unknown data lost';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Unknown data journaled'}
Case 'epoch-original-nonproduct-delete-refuses' {Fixture 'epoch-delete' -Present -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};[IO.File]::Move((Join-Path $path 'original.txt'),(Join-Path $case 'retained-original.txt'));Expect-Refusal {Epoch-Restore} 'original deletion';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Original deletion journaled'}
foreach($field in 'profiles','history') {Case ('epoch-foreign-State-'+$field+'-refuses') {Fixture ('epoch-State-'+$field) -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$key=$stateKey+'\Tweaks\'+$sid;$v=[Text.Encoding]::UTF8.GetString((Get-Item -LiteralPath ('Registry::'+$key)).GetValue('State'))|ConvertFrom-Json;$v.$field=@(@{id='foreign-profile';profileId='foreign-profile';operationId='foreign-operation'});Set-ItemProperty -LiteralPath ('Registry::'+$key) -Name State -Value ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $v -Depth 30 -Compress))) -Type Binary;Expect-Refusal {Epoch-Restore} ('foreign State '+$field);Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Foreign State journaled'}}
Case 'epoch-other-SID-preserved' {Fixture 'epoch-other-SID' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Write 'owned';Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name 'C:\OtherRoot' -Value 'S-1-5-21-111-222-333-444';Epoch-Restore;Assert ((Get-ItemPropertyValue -LiteralPath ('Registry::'+$markerKey) -Name 'C:\OtherRoot') -ceq 'S-1-5-21-111-222-333-444') 'Other SID lost'}
Case 'epoch-Pending-present-refuses' {Fixture 'epoch-pending' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$key=$stateKey+'\Tweaks\'+$sid;Set-ItemProperty -LiteralPath ('Registry::'+$key) -Name Pending -Value ([byte[]](1,2,3)) -Type Binary;Expect-Refusal {Epoch-Restore} 'Pending present';Assert ((Get-Item -LiteralPath ('Registry::'+$key)).GetValueNames() -contains 'Pending') 'Pending discarded'}
Case 'epoch-failed-uninstall-retry' {Fixture 'epoch-retry' -Present -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Write 'before';Expect-Refusal {Epoch-Restore {[IO.File]::WriteAllText((Join-Path $path 'settings.json'),'failed-uninstall');throw 'fixture uninstall failure'}} 'failed uninstall';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Failure started activation';Epoch-Restore {[IO.File]::WriteAllText((Join-Path $path 'settings.json'),'success-uninstall')};Assert ([IO.File]::ReadAllText((Join-Path $epochDir 'preuninstall-000000/RooIndustriesOptimizationSuite/settings.json')) -ceq 'before') 'First attempt evidence lost';Assert (Test-Path -LiteralPath (Join-Path $epochDir 'restore-complete.json')) 'Retry incomplete';Expect-Refusal {Epoch-Restore} 'completed reuse'}
Case 'epoch-drift-after-close-refuses' {Fixture 'epoch-after-close' -Present -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Write 'owned';Prepare-RecoveryStage;Capture-RecoveryAsNow 'preuninstall';Close-RecoveryEpoch;$p=Prepare-RecoveryPlan;[IO.File]::WriteAllText((Join-Path $path 'settings.json'),'foreign-after-close');Expect-Refusal {Restore-AppData $p} 'after close';Assert ([IO.File]::ReadAllText((Join-Path $path 'settings.json')) -ceq 'foreign-after-close') 'Post-close drift lost'}


function Read-FixtureState { [Text.Encoding]::UTF8.GetString((Get-Item -LiteralPath ('Registry::'+$stateKey+'\Tweaks\'+$sid)).GetValue('State'))|ConvertFrom-Json }
function Write-FixtureState($Value){Set-ItemProperty -LiteralPath ('Registry::'+$stateKey+'\Tweaks\'+$sid) -Name State -Value ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 100 -Compress))) -Type Binary}
Case 'epoch-nested-markers-and-empty-keys' {Fixture 'epoch-nested' -Epoch -EmptyRegistry;$script:app=Join-Path $case 'installed';$script:Evidence=Join-Path $case 'evidence';Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Write 'owned';[void](New-Item -Path ('Registry::'+$markerKey) -Force);foreach($root in @($path,(Join-Path $path 'process-rules'),(Join-Path $path 'operations'))){Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name $root.ToUpperInvariant() -Value $sid;Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name ($root.ToUpperInvariant()+'|protected-at') -Value ([DateTime]::UtcNow.ToFileTimeUtc()) -Type QWord};[void](New-Item -Path ('Registry::'+$stateKey+'\BootMarker') -Force);Set-ItemProperty -LiteralPath ('Registry::'+$stateKey+'\BootMarker') -Name Id -Value ('a'*32);Epoch-Restore;Assert (-not(Test-Path -LiteralPath ('Registry::'+$rooHklm))) 'New own marker keys remain';Assert (-not(Test-Path -LiteralPath ('Registry::'+$stateKey))) 'New own State keys remain';Assert (-not(Test-Path -LiteralPath $path)) 'New root remains'}
Case 'epoch-approved-State-history-preserves-baseline' {Fixture 'epoch-approved' -Epoch -Seed {$v=Read-FixtureState;$v.profiles=@(@{id='baseline-user-profile';claims=@();controls=@()});$v.history=@(@{operationId='baseline-operation';profileId='baseline-user-profile';atUtc='2020-01-01T00:00:00Z'});Write-FixtureState $v};$before=Get-RecoveryRegistryValue ($stateKey+'\Tweaks\'+$sid) 'State';Open-RecoveryEpoch 'installed' -AssertIdle {};$v=Read-FixtureState;$v.profiles+=@(@{id='roo-industries-cache-check';claims=@();controls=@()});$v.history+=@(@{operationId='test-operation';profileId='roo-industries-cache-check';atUtc=[DateTime]::UtcNow.ToString('o')});$v.revision='changed';Write-FixtureState $v;Epoch-Restore;Assert ((Get-RecoveryRegistryValue ($stateKey+'\Tweaks\'+$sid) 'State') -ceq $before) 'Baseline State bytes differ'}
Case 'epoch-baseline-history-change-refuses' {Fixture 'epoch-old-history' -Epoch -Seed {$v=Read-FixtureState;$v.history=@(@{operationId='baseline-operation';profileId='baseline-user-profile';atUtc='2020-01-01T00:00:00Z'});Write-FixtureState $v};Open-RecoveryEpoch 'installed' -AssertIdle {};$v=Read-FixtureState;$v.history[0].atUtc='2020-02-01T00:00:00Z';Write-FixtureState $v;Expect-Refusal {Epoch-Restore} 'baseline history altered';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Old history alteration journaled'}
Case 'epoch-baseline-marker-and-wrong-SID-refuse' {Fixture 'epoch-wrong-marker' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name $path.ToUpperInvariant() -Value 'S-1-5-21-111-222-333-444';Expect-Refusal {Epoch-Restore} 'wrong marker SID';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Wrong marker journaled'}
Case 'epoch-migration-companion-exact-proof' {Fixture 'epoch-companion' -Present -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$legacy=$path+'.legacy-'+[Guid]::NewGuid().ToString('N');[IO.Directory]::CreateDirectory($legacy)|Out-Null;[IO.File]::WriteAllText((Join-Path $legacy 'kept.txt'),'retained legacy');$m=@{id=[Guid]::NewGuid().ToString('N');source=$path;legacy=$legacy;started=[DateTime]::UtcNow.ToString('o');files=1};[IO.File]::WriteAllText((Join-Path $path '.migrated'),(ConvertTo-Json -InputObject $m));Seal-FixtureManifest (Join-Path $path '.migrated');Epoch-Restore;Assert (-not(Test-Path -LiteralPath $legacy)) 'Proved legacy companion remains live';Assert ([IO.File]::ReadAllText((Join-Path $epochDir 'quarantine-companion-000000\kept.txt')) -ceq 'retained legacy') 'Proved companion data lost'}
Case 'epoch-migration-wrong-Source-refuses' {Fixture 'epoch-bad-companion' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Write 'owned';$other=Join-Path $local ('AnotherOptimizationSuiteProduct.legacy-'+[Guid]::NewGuid().ToString('N'));[IO.Directory]::CreateDirectory($other)|Out-Null;[IO.File]::WriteAllText((Join-Path $other 'keep.txt'),'foreign');[IO.File]::WriteAllText((Join-Path $path '.migrated'),(ConvertTo-Json -InputObject @{id=[Guid]::NewGuid().ToString('N');source=$other;legacy=$other;started=[DateTime]::UtcNow.ToString('o');files=1}));Expect-Refusal {Epoch-Restore} 'wrong migration Source';Assert ([IO.File]::ReadAllText((Join-Path $other 'keep.txt')) -ceq 'foreign') 'Wrong source companion lost'}
Case 'epoch-actual-phase-wiring' {$switch=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.SwitchStatementAst]},$false)|Where-Object {$_.Condition.Extent.Text -ceq '$Phase'})[0];Assert ([bool]$switch) 'Real phase switch absent';$clauses=@{};foreach($c in $switch.Clauses){$clauses[$c.Item1.Value]=$c.Item2.Extent.Text};foreach($label in 'validators','install-old','install-other','uninstall','cleanup'){Assert ($clauses[$label] -match ('Open-RecoveryEpoch|Invoke-RecoveryUninstall|Invoke-EpochRecovery')) ('Actual phase lacks epoch wiring '+$label)};Assert ($clauses.validators -match "Open-RecoveryEpoch 'validators';Protect-RealDataFolder") 'Validators lease starts too late';Assert ($clauses.cleanup -notmatch 'Prepare-RecoveryPlan|Stop-Process -Force|Unregister-ScheduledTask|Remove-Item.+governor-installed') 'Cleanup bypasses shared sequence';foreach($name in 'Invoke-EpochRecovery','Invoke-RecoveryUninstall'){$f=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)|Where-Object Name -CEQ $name)[0];Assert ($f.Body.Extent.Text -match 'Prepare-RecoveryUninstall') ('Separate pre-uninstall ordering '+$name)}}


Case 'epoch-real-schema-held-controls-createdKeys' {Fixture 'epoch-schema' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$v=Read-FixtureState;$read=@{nativeKey='\REGISTRY\USER\'+$sid+'\Software\Fixture';address=@{hive='CurrentUser';view='Registry64';keyPath='Software\Fixture';kind='value';valueName='Example'};keyExists=$false;value=$null;missingKeys=@('Software\Fixture')};$control=@{identity='timer-startup:fixture';binding=$sid;address=@{kind='timer-startup';target='fixture';property='enabled'};value=$false};$v.profiles=@(@{id='roo-industries-migration-timer';claims=@(@{target=$read});controls=@(@{target=$control})});$v.held=@(@{original=$read;applied=@{name='Example';type=4;bytes=@(1,0,0,0)}});$v.controls=@(@{original=$control;applied=$true});$v.createdKeys=@(@{address=@{hive='CurrentUser';keyPath='Software\Fixture';kind='key';valueName=$null};nativeKey=$read.nativeKey;metadataHash='fixture-hash'});$v.history=@(@{operationId='test-operation';profileId='roo-industries-migration-timer';atUtc=[DateTime]::UtcNow.ToString('o')});Write-FixtureState $v;Epoch-Restore;Assert (@((Read-FixtureState).held).Count -eq 0) 'Baseline held array not empty'}
Case 'epoch-unexplained-held-addition-refuses' {Fixture 'epoch-foreign-held' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$v=Read-FixtureState;$v.held=@(@{original=@{nativeKey='\REGISTRY\MACHINE\Software\Foreign';address=@{valueName='Foreign'}};applied='foreign'});Write-FixtureState $v;Expect-Refusal {Epoch-Restore} 'unexplained held';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Foreign held journaled'}
Case 'epoch-empty-keys-retain-foreign-neighbors' {Fixture 'epoch-key-neighbors' -Epoch -EmptyRegistry;Open-RecoveryEpoch 'installed' -AssertIdle {};[void](New-Item -Path ('Registry::'+$markerKey) -Force);Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name $path.ToUpperInvariant() -Value $sid;Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name ($path.ToUpperInvariant()+'|protected-at') -Value ([DateTime]::UtcNow.ToFileTimeUtc()) -Type QWord;Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name 'C:\OtherRoot' -Value 'S-1-5-21-111-222-333-444';[void](New-Item -Path ('Registry::'+$rooHklm+'\OtherProduct') -Force);Set-ItemProperty -LiteralPath ('Registry::'+$rooHklm+'\OtherProduct') -Name Keep -Value 'foreign';Epoch-Restore;Assert ((Get-ItemPropertyValue -LiteralPath ('Registry::'+$rooHklm+'\OtherProduct') -Name Keep) -ceq 'foreign') 'OtherProduct key lost';Assert ((Get-ItemPropertyValue -LiteralPath ('Registry::'+$markerKey) -Name 'C:\OtherRoot') -ceq 'S-1-5-21-111-222-333-444') 'Other SID key neighbor lost'}
Case 'epoch-unknown-root-directory-refuses' {Fixture 'epoch-unknown-dir' -Present -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};[IO.Directory]::CreateDirectory((Join-Path $path 'unknown'))|Out-Null;[IO.File]::WriteAllText((Join-Path $path 'unknown/keep.txt'),'foreign');Expect-Refusal {Epoch-Restore} 'unknown root directory';Assert ([IO.File]::ReadAllText((Join-Path $path 'unknown/keep.txt')) -ceq 'foreign') 'Unknown root directory lost'}
Case 'epoch-baseline-ACL-change-refuses' {Fixture 'epoch-reg-ACL' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$k=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($markerKey.Substring($markerKey.IndexOf([char]'\')+1),[Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,[Security.AccessControl.RegistryRights]'ReadKey, ChangePermissions');$acl=$k.GetAccessControl();$acl.AddAccessRule([Security.AccessControl.RegistryAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-32-545'),'ReadKey','Allow'));$k.SetAccessControl($acl);$k.Dispose();Expect-Refusal {Epoch-Restore} 'baseline registry ACL changed';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Changed baseline ACL journaled';Assert (@(Get-ChildItem -LiteralPath $epochDir -Filter 'owned-mutation-*.json').Count -eq 0) 'Changed baseline ACL receipted'}


Case 'epoch-task-ownership-refuses-otherSID-and-traversal' {Fixture 'epoch-task-identity' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$s=Read-RecoveryScope;$script:baseline|Add-Member -NotePropertyName tasks -NotePropertyValue @() -Force;$owned=[pscustomobject]@{TaskName='RooIndustries.fixture';TaskPath='\';Principal=[pscustomobject]@{UserId=$sid};Actions=@([pscustomobject]@{Execute=(Join-Path $app 'worker.exe');Arguments=''})};Assert (-not(Test-RecoveryTaskOwnership $owned $s '<task />' '')) 'Unknown installed action adopted';$owned.Principal.UserId='S-1-5-21-111-222-333-444';Assert (-not(Test-RecoveryTaskOwnership $owned $s '<task />' '')) 'Other SID task adopted';$owned.Principal.UserId=$sid;$owned.Actions[0].Execute=$app+'\..\other\worker.exe';Assert (-not(Test-RecoveryTaskOwnership $owned $s '<task />' '')) 'Traversing outside-app task adopted'}
Case 'epoch-original-unknown-bytes-change-refuses' {Fixture 'epoch-original-change' -Present -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};[IO.File]::WriteAllText((Join-Path $path 'original.txt'),'foreign');Expect-Refusal {Epoch-Restore} 'original nonproduct bytes changed';Assert ([IO.File]::ReadAllText((Join-Path $path 'original.txt')) -ceq 'foreign') 'Foreign original bytes lost'}
Case 'epoch-known-writer-paths-preserved' {Fixture 'epoch-known-paths' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Write 'owned';foreach($dir in 'logs','temp','settings','process-rules','operations','tools','tool-cache','firmware'){[IO.Directory]::CreateDirectory((Join-Path $path $dir))|Out-Null;[IO.File]::WriteAllText((Join-Path $path ($dir+'/written.txt')),'owned-'+$dir)};Epoch-Restore;foreach($dir in 'logs','temp','settings','process-rules','operations','tools','tool-cache','firmware'){Assert ([IO.File]::ReadAllText((Join-Path $epochDir ('preuninstall-000000/RooIndustriesOptimizationSuite/'+$dir+'/written.txt'))) -ceq ('owned-'+$dir)) ('Known writer pre-uninstall evidence absent '+$dir);Assert ([IO.File]::ReadAllText((Join-Path $epochDir ('asnow-RooIndustriesOptimizationSuite/'+$dir+'/written.txt'))) -ceq ('owned-'+$dir)) ('Known writer final evidence absent '+$dir)}}


Case 'epoch-unowned-identical-stage-refuses' {Fixture 'epoch-stage-unowned' -Present -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$stage=Get-RecoveryStagePath $name;$rows=@(Read-RecoveryJson ((Join-Path $backup $name)+'.manifest.json'));Copy-VerifiedTree (Join-Path $backup $name) $stage -OriginalRows $rows|Out-Null;Expect-Refusal {Prepare-RecoveryStage} 'Unowned identical stage';Assert (Test-Path -LiteralPath $stage) 'Unowned stage changed'}
Case 'epoch-duplicate-State-operation-refuses' {Fixture 'epoch-State-duplicate' -Epoch -Seed {$v=Read-FixtureState;$v.history=@(@{operationId='baseline-operation';profileId='baseline-user-profile';atUtc='2020-01-01T00:00:00Z'});Write-FixtureState $v};Open-RecoveryEpoch 'installed' -AssertIdle {};$v=Read-FixtureState;$v.history+=@(@{operationId='baseline-operation';profileId='roo-industries-cache-check';atUtc=[DateTime]::UtcNow.ToString('o')});Write-FixtureState $v;Expect-Refusal {Epoch-Restore} 'Duplicate State operation';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Duplicate history journaled'}
Case 'epoch-present-Pending-baseline-refuses' {Fixture 'epoch-baseline-Pending' -Epoch -Seed {Set-ItemProperty -LiteralPath ('Registry::'+$stateKey+'\Tweaks\'+$sid) -Name Pending -Value ([byte[]](1,2,3)) -Type Binary};Open-RecoveryEpoch 'installed' -AssertIdle {};Expect-Refusal {Epoch-Restore} 'Baseline Pending';Assert (((Get-Item -LiteralPath ('Registry::'+$stateKey+'\Tweaks\'+$sid)).GetValue('Pending') -join ',') -ceq '1,2,3') 'Baseline Pending changed'}


Case 'epoch-preflight-existing-remnants-refuse' {Fixture 'epoch-preflight-remnants' -Epoch;$temp=Join-Path $case 'temp';[IO.Directory]::CreateDirectory($temp)|Out-Null;[IO.File]::WriteAllText((Join-Path $temp 'roo-industries-migration-state.json'),'foreign');Expect-Refusal {Assert-RecoveryProbePreflight $temp @()} 'migration State remnant';[IO.File]::Move((Join-Path $temp 'roo-industries-migration-state.json'),(Join-Path $case 'retained-state.json'));[IO.Directory]::CreateDirectory((Join-Path $temp 'roo-industries-governor-installed'))|Out-Null;[IO.File]::WriteAllText((Join-Path $temp 'roo-industries-governor-installed/keep.txt'),'foreign');Expect-Refusal {Assert-RecoveryProbePreflight $temp @()} 'governor TEMP remnant';Assert ([IO.File]::ReadAllText((Join-Path $temp 'roo-industries-governor-installed/keep.txt')) -ceq 'foreign') 'Pre-existing remnant changed'}
function Close-FixtureProcess($Process){
    if(-not $Process){return}
    try {
        if(-not $Process.HasExited){$Process.Kill()}
        Assert ($Process.WaitForExit(5000)) 'Fixture process did not exit'
    } finally {$Process.Dispose()}
}
Case 'epoch-bystander-survives-recovery' {
    Fixture 'reader' -Epoch
    function Get-ScheduledTask {}
    Open-RecoveryEpoch 'installed' -AssertIdle {}
    [IO.Directory]::CreateDirectory($app)|Out-Null
    $readme=Join-Path $app 'README.md'
    [IO.File]::WriteAllText($readme,'fixture')
    $readerScript=Join-Path $case 'reader.ps1'
    [IO.File]::WriteAllText($readerScript,@'
param($Path)
$ErrorActionPreference='Stop'
$stream=[IO.File]::OpenRead($Path)
try {
    [IO.File]::WriteAllText($Path+'.ready','open')
    Start-Sleep -Seconds 300
} finally {$stream.Dispose()}
'@)
    $reader=$null
    $worker=$null
    $oldTemp=$env:TEMP
    try {
        $env:TEMP=$case
        $argsList='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$readerScript+'" "'+$readme+'"'
        $reader=Start-Process (Join-Path $PSHOME 'powershell.exe') -ArgumentList $argsList -WindowStyle Hidden -PassThru
        $deadline=[DateTime]::UtcNow.AddSeconds(20)
        while(-not [IO.File]::Exists($readme+'.ready')){
            Assert (-not $reader.HasExited -and [DateTime]::UtcNow -lt $deadline) 'Reader failed to open installed file'
            Start-Sleep -Milliseconds 100
        }
        $image=Join-Path $case 'RooIndustriesMigrationProbe.exe'
        $file=Copy-OwnedProbe (Join-Path ([Environment]::GetFolderPath('System')) 'PING.EXE') $image
        $file.Dispose()
        $started=[DateTime]::UtcNow
        $worker=Start-Process $image -ArgumentList '-t','127.0.0.1' -WindowStyle Hidden -PassThru
        $state=@{
            probeId=$worker.Id;probeIdentity=(New-OwnedProcess $worker).Identity
            probeFileIdentity=$file.Identity;probeStart=$worker.StartTime.ToUniversalTime().ToString('o')
        }
        $statePath=Join-Path $case 'roo-industries-migration-state.json'
        [IO.File]::WriteAllText($statePath,(ConvertTo-Json -InputObject $state -Depth 10))
        $reportReceipts=$true
        Register-RecoveryMigrationArtifacts $started
        Invoke-EpochRecovery
        $stops=Read-RecoveryJson (Join-Path $epochDir 'quiesce-000000.json')
        Assert (@($stops.processes).Count -eq 1 -and $stops.processes[0].pid -eq $worker.Id) 'Wrong stop set'
        Assert ($worker.HasExited) 'Recovery left the probe running'
        Assert (-not $reader.HasExited) 'Recovery stopped the reader'
        $locked=$false
        try {
            $exclusive=[IO.File]::Open($readme,'Open','ReadWrite','None')
            $exclusive.Dispose()
        } catch [IO.IOException] {
            if(($_.Exception.GetBaseException().HResult -band 65535) -ne 32){throw}
            $locked=$true
        }
        Assert ($locked -and -not $reader.HasExited) 'Reader released the installed file during recovery'
    } finally {
        $env:TEMP=$oldTemp
        try {Close-FixtureProcess $worker} finally {Close-FixtureProcess $reader}
    }
}
Case 'epoch-exact-process-handle-creation' {
    Fixture 'epoch-process' -Epoch
    Open-RecoveryEpoch 'installed' -AssertIdle {}
    [IO.Directory]::CreateDirectory($app)|Out-Null
    $exe=Join-Path $app 'owned-probe.exe'
    [IO.File]::Copy((Join-Path ([Environment]::GetFolderPath('System')) 'PING.EXE'),$exe)
    $p=Start-Process -FilePath $exe -ArgumentList '-n','30','127.0.0.1' -WindowStyle Hidden -PassThru
    try{
        $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$p.Id)
        Assert (-not (Test-RecoveryOwnedProcess $row (Read-RecoveryScope))) 'Installed path granted ownership'
        $wrong=[pscustomobject]@{
            ProcessId=$row.ProcessId;CreationDate=$row.CreationDate.AddSeconds(-1)
            ExecutablePath=$row.ExecutablePath;CommandLine=$row.CommandLine
        }
        Stop-ProcessRow $wrong
        Assert (-not$p.HasExited) 'Wrong creation process stopped'
        Save-RecoveryJson (Join-Path $epochDir 'fixture-process-identity.json') @{
            pid=$row.ProcessId;created=$row.CreationDate.ToUniversalTime().ToString('o')
            image=$row.ExecutablePath;sid=(Get-RecoveryProcessOwner $row)
        }
        Stop-ProcessRow $row
        Assert ($p.WaitForExit(5000)) 'Exact process handle was not stopped'
        Epoch-Restore
    } finally {
        Close-FixtureProcess $p
    }
}
Case 'epoch-owned-remnant-move-keeps-data' {Fixture 'epoch-remnant' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$file=Join-Path $case 'owned-remnant.json';[IO.File]::WriteAllText($file,'owned');$hash=(Get-FileHash -LiteralPath $file).Hash;Move-RecoveryOwnedFile $file $hash 'fixture.json';Assert (-not(Test-Path -LiteralPath $file)) 'Owned remnant stayed';Assert ([IO.File]::ReadAllText((Join-Path $epochDir 'remnant-fixture.json')) -ceq 'owned') 'Remnant evidence bytes differ';$file=Join-Path $case 'changed-remnant.json';[IO.File]::WriteAllText($file,'foreign');Expect-Refusal {Move-RecoveryOwnedFile $file $hash 'changed.json'} 'remnant hash drift';Assert ([IO.File]::ReadAllText($file) -ceq 'foreign') 'Changed remnant lost'}

Case 'epoch-cold-process-resume-and-next-epoch' {
 Fixture 'epoch-cold' -Present -Epoch;$original=@(Get-TreeFingerprint $path);Open-RecoveryEpoch 'validators' -AssertIdle {};Epoch-Write 'owned'
 $cold=Join-Path $case 'cold-epoch.ps1'
 $vars=ConvertTo-Json -InputObject @{backup=$backup;local=$local;rooHklm=$rooHklm;stateKey=$stateKey;markerKey=$markerKey;app=$app;Evidence=$Evidence;personalize=$personalize;userEnvironment=$userEnvironment;plantedName=$plantedName;plantedValue=$plantedValue;log=(Join-Path $case 'cold-runner.log')} -Compress
 $text='$ErrorActionPreference=''Stop'';$t=$null;$e=$null;$a=[Management.Automation.Language.Parser]::ParseFile('''+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Runner)+''',[ref]$t,[ref]$e);if($e.Count){throw ''parse''};foreach($f in $a.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)){. ([scriptblock]::Create($f.Extent.Text))};$vars='''+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($vars)+'''|ConvertFrom-Json;foreach($p in $vars.PSObject.Properties){Set-Variable -Name $p.Name -Value $p.Value};Require-RecoveryEpoch ''validators''|Out-Null;Invoke-EpochRecovery -Quiesce {} -AssertQuiescent {};exit 0'
 [IO.File]::WriteAllText($cold,$text)
 $child=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList '-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$cold -Wait -PassThru -RedirectStandardOutput (Join-Path $case 'cold.out') -RedirectStandardError (Join-Path $case 'cold.err')
 Assert ($child.ExitCode -eq 0) 'Cold epoch recovery failed';Assert (@(Compare-Object $original @(Get-TreeFingerprint $path) -CaseSensitive).Count -eq 0) 'Cold epoch baseline differs'
 Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Write 'second';Epoch-Restore;Assert (@(Compare-Object $original @(Get-TreeFingerprint $path) -CaseSensitive).Count -eq 0) 'Second epoch after cold restore differs'
}
Case 'epoch-other-SID-State-key-preserved' {Fixture 'epoch-other-State' -Epoch -EmptyRegistry;Open-RecoveryEpoch 'installed' -AssertIdle {};$other=$stateKey+'\Tweaks\S-1-5-21-111-222-333-444';[void](New-Item -Path ('Registry::'+$other) -Force);Set-ItemProperty -LiteralPath ('Registry::'+$other) -Name State -Value ([byte[]](7,8,9)) -Type Binary;Epoch-Restore;Assert (((Get-Item -LiteralPath ('Registry::'+$other)).GetValue('State') -join ',') -ceq '7,8,9') 'Other SID State key lost'}

Case 'epoch-manifest-proves-original-nonproduct-move' {Fixture 'epoch-original-move' -Present -Epoch;$original=@(Get-TreeFingerprint $path);Open-RecoveryEpoch 'installed' -AssertIdle {};$legacy=$path+'.legacy-'+[Guid]::NewGuid().ToString('N');[IO.Directory]::Move($path,$legacy);Epoch-Write 'owned';$manifest=Join-Path $path '.migrated';[IO.File]::WriteAllText($manifest,(ConvertTo-Json -InputObject @{id=[Guid]::NewGuid().ToString('N');source=$path;legacy=$legacy;started=[DateTime]::UtcNow.ToString('o');files=2}));Seal-FixtureManifest $manifest;Epoch-Restore;Assert (@(Compare-Object $original @(Get-TreeFingerprint $path) -CaseSensitive).Count -eq 0) 'Moved nonproduct baseline differs';Assert ([IO.File]::ReadAllText((Join-Path $epochDir 'quarantine-companion-000000/original.txt')) -ceq 'baseline') 'Moved original data lost'}
Case 'epoch-untrusted-migration-manifest-refuses' {Fixture 'epoch-untrusted-manifest' -Present -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$legacy=$path+'.legacy-'+[Guid]::NewGuid().ToString('N');[IO.Directory]::CreateDirectory($legacy)|Out-Null;[IO.File]::WriteAllText((Join-Path $legacy 'keep.txt'),'foreign');[IO.File]::WriteAllText((Join-Path $path '.migrated'),(ConvertTo-Json -InputObject @{id=[Guid]::NewGuid().ToString('N');source=$path;legacy=$legacy;started=[DateTime]::UtcNow.ToString('o');files=1}));Expect-Refusal {Epoch-Restore} 'Untrusted migration manifest';Assert ([IO.File]::ReadAllText((Join-Path $legacy 'keep.txt')) -ceq 'foreign') 'Untrusted manifest adopted foreign companion'}
Case 'epoch-deep-baseline-history-change-refuses' {Fixture 'epoch-deep-history' -Epoch -Seed {$v=Read-FixtureState;$nested=[pscustomobject]@{leaf='baseline'};for($i=0;$i -lt 40;$i++){$nested=[pscustomobject]@{child=$nested}};$v.history=@(@{operationId='baseline-operation';profileId='baseline-user-profile';atUtc='2020-01-01T00:00:00Z';controls=@(@{before=@{value=$nested}})});Write-FixtureState $v};Open-RecoveryEpoch 'installed' -AssertIdle {};$v=Read-FixtureState;$nested=$v.history[0].controls[0].before.value;for($i=0;$i -lt 40;$i++){$nested=$nested.child};$nested.leaf='foreign';Write-FixtureState $v;Expect-Refusal {Epoch-Restore} 'Deep baseline history changed';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Deep history journaled'}

Case 'epoch-incomplete-marker-pair-refuses' {Fixture 'epoch-marker-pair' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};Set-ItemProperty -LiteralPath ('Registry::'+$markerKey) -Name ($path.ToUpperInvariant()+'|protected-at') -Value ([DateTime]::UtcNow.ToFileTimeUtc()) -Type QWord;Expect-Refusal {Epoch-Restore} 'Missing marker SID after timestamp write';Assert (-not(Test-Path -LiteralPath (Join-Path $epochDir 'restore-journal.json'))) 'Incomplete marker pair journaled'}
Case 'epoch-registry-only-between-epochs-refuses' {Fixture 'epoch-registry-between' -Epoch;Open-RecoveryEpoch 'validators' -AssertIdle {};Epoch-Restore;Set-ItemProperty -LiteralPath ('Registry::'+$stateKey+'\Tweaks\'+$sid) -Name State -Value ([byte[]](7,8,9)) -Type Binary;Expect-Refusal {Open-RecoveryEpoch 'installed' -AssertIdle {}} 'Registry-only drift between epochs';Assert (-not(Test-Path -LiteralPath (Join-Path $backup 'epoch-installed'))) 'Registry drift opened installed epoch'}


function Fixture-Task {Add-Type -AssemblyName System.Xml.Linq;$root=Join-Path $path 'process-rules';$exe=Join-Path $app 'backend\bin\optimizer\Optimizer.Host.exe';$system=Join-Path ([Environment]::GetFolderPath('Windows')) 'System32';[pscustomobject]@{TaskName=('RooIndustriesOptimizationSuite.ProcessRules.'+(Get-RecoveryTaskSuffix ($sid+'|'+$root.ToUpperInvariant()) 20));TaskPath='\';Description=('Roo Industries process rules | '+$sid+' | '+$root);Principal=[pscustomobject]@{UserId=$sid;RunLevel='Highest';LogonType='Interactive'};Actions=@([pscustomobject]@{Execute=(Join-Path $system 'conhost.exe');Arguments=('--headless "'+(Join-Path $system 'cmd.exe')+'" /d /e:on /v:off /c set "SystemRoot='+[Environment]::GetFolderPath('Windows')+'"&call "'+$app+'\backend\scripts\Start-RooIndustriesHelper.cmd" " ?'+$exe+'?policy-run?'+$root+'\worker-request.json"');WorkingDirectory=(Split-Path $exe -Parent)})}}
Case 'epoch-task-exact-generated-and-substring-refusals' {Fixture 'task-exact' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$script:baseline|Add-Member tasks @() -Force;$s=Read-RecoveryScope;$t=Fixture-Task;Assert (Test-RecoveryTaskOwnership $t $s '<task />' '') 'Exact generated action refused';$action=$t.Actions[0];foreach($bad in @(@{exe='C:\Windows\System32\notepad.exe';args=('"'+$app+'\README.md"')},@{exe='C:\Windows\System32\cmd.exe';args=('/c echo "'+$app+'\backend\bin\optimizer\Optimizer.Host.exe"')})){$t.Actions=@([pscustomobject]@{Execute=$bad.exe;Arguments=$bad.args;WorkingDirectory=$action.WorkingDirectory});Assert (-not(Test-RecoveryTaskOwnership $t $s '<task />' '')) 'Substring action adopted'};$t.Actions=@($action);$t.Description='Foreign task';Assert (-not(Test-RecoveryTaskOwnership $t $s '<task />' '')) 'Foreign description adopted';$t=Fixture-Task;$t.Principal.UserId='S-1-5-21-111-222-333-444';Assert (-not(Test-RecoveryTaskOwnership $t $s '<task />' '')) 'Other SID action adopted';$t=Fixture-Task;$t.TaskName='RooIndustriesOptimizationSuite.ProcessRules.'+('A'*20);Assert (-not(Test-RecoveryTaskOwnership $t $s '<task />' '')) 'Mismatched task suffix adopted';$t=Fixture-Task;$t.Principal.RunLevel='Limited';Assert (-not(Test-RecoveryTaskOwnership $t $s '<task />' '')) 'Wrong generated action run level adopted';$t=Fixture-Task;$t.Actions=@($action,$action);Assert (-not(Test-RecoveryTaskOwnership $t $s '<task />' '')) 'Extra action adopted'}
Case 'epoch-auxiliary-typed-original-and-external-drift' {Fixture 'aux-fields' -Epoch -Seed {Set-ItemProperty $personalize EnableTransparency -Value '%raw%' -Type ExpandString;Set-ItemProperty $userEnvironment DOTNET_STARTUP_HOOKS -Value ([byte[]](1,2,3)) -Type Binary};Open-RecoveryEpoch 'installed' -AssertIdle {};Register-RecoveryAuxiliaryIntent 'invalidation';Register-RecoveryAuxiliaryIntent 'launchers';Set-ItemProperty $personalize EnableTransparency -Value 0 -Type DWord;Set-ItemProperty $userEnvironment DOTNET_STARTUP_HOOKS -Value $plantedValue -Type String;Restore-RecoveryAuxiliaryFields;$s=Read-RecoveryScope;foreach($f in $s.auxiliary){Assert ((Get-RecoveryRegistryValue $f.key $f.name) -ceq $f.before) 'Raw auxiliary original differs'};Set-ItemProperty $personalize EnableTransparency -Value 0 -Type String;Expect-Refusal {Restore-RecoveryAuxiliaryFields} 'Equal text foreign kind';Assert ((Get-Item $personalize).GetValueKind('EnableTransparency') -eq 'String') 'Foreign kind overwritten';Set-ItemProperty $userEnvironment DOTNET_STARTUP_HOOKS -Value 'foreign' -Type String;Expect-Refusal {Restore-RecoveryAuxiliaryFields} 'External hook field';Assert ((Get-Item $userEnvironment).GetValue('DOTNET_STARTUP_HOOKS') -ceq 'foreign') 'Foreign hook overwritten'}
Case 'epoch-auxiliary-no-receipt-preserves-changes' {Fixture 'aux-unowned' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};Set-ItemProperty $personalize EnableTransparency -Value 0 -Type DWord;Expect-Refusal {Restore-RecoveryAuxiliaryFields} 'Missing exact intent';Assert ((Get-Item $personalize).GetValue('EnableTransparency') -eq 0) 'Unowned field lost'}

Case 'epoch-auxiliary-common-sequence-and-between-epoch-drift' {Fixture 'aux-sequence' -Epoch;Open-RecoveryEpoch 'validators' -AssertIdle {};Epoch-Restore;Set-ItemProperty $personalize EnableTransparency -Value 9 -Type DWord;Expect-Refusal {Open-RecoveryEpoch 'installed' -AssertIdle {}} 'Auxiliary drift between epochs';Remove-ItemProperty $personalize EnableTransparency;Open-RecoveryEpoch 'installed' -AssertIdle {};Register-RecoveryAuxiliaryIntent 'invalidation';Register-RecoveryAuxiliaryIntent 'launchers';Set-ItemProperty $personalize EnableTransparency -Value 0 -Type DWord;Set-ItemProperty $userEnvironment DOTNET_STARTUP_HOOKS -Value $plantedValue -Type String;Epoch-Restore;Assert ((Get-RecoveryRegistryValue (Get-Item $personalize).Name 'EnableTransparency') -ceq '<missing>') 'Absent original transparency not restored';Assert ((Get-RecoveryRegistryValue (Get-Item $userEnvironment).Name 'DOTNET_STARTUP_HOOKS') -ceq '<missing>') 'Absent original environment not restored'}

Case 'epoch-exact-timer-receipt-limited-principal' {Fixture 'task-timer' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$script:baseline|Add-Member tasks @() -Force;$control=Join-Path $path 'operations\windows-timer';[IO.Directory]::CreateDirectory($control)|Out-Null;$file=Join-Path $control 'startup.ps1';[IO.File]::WriteAllText($file,("& '"+$app+"\backend\bin\optimizer\Optimizer.Host.exe' timer-run"));$xml='<Task><Settings><Enabled>true</Enabled></Settings></Task>';$x=[System.Xml.Linq.XDocument]::Parse($xml);$x.Root.Element('Settings').Element('Enabled').Remove();$sha=[Security.Cryptography.SHA256]::Create();try{$hash=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($x.ToString([System.Xml.Linq.SaveOptions]::DisableFormatting)+"`n"))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()};$receipt=@{owner=@{userSid=$sid;machine=$env:COMPUTERNAME};taskName='RooIndustries.Timer.fixture';phase='created';scriptHash=(Get-FileHash $file).Hash.ToLowerInvariant();definitionHash=$hash};[IO.File]::WriteAllText((Join-Path $control 'startup.json'),(ConvertTo-Json -InputObject $receipt));$t=[pscustomobject]@{TaskName=$receipt.taskName;TaskPath='\';Description='Roo Industries timer request at Windows sign-in';Principal=[pscustomobject]@{UserId=$sid;RunLevel='Limited';LogonType='Interactive'};Actions=@([pscustomobject]@{Execute='C:\Windows\System32\conhost.exe';Arguments=('--headless "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$file+'"')})};Assert (Test-RecoveryTaskOwnership $t (Read-RecoveryScope) $xml '') 'Exact native timer receipt refused';Assert (-not(Test-RecoveryTaskOwnership $t (Read-RecoveryScope) '<Task><Settings><Enabled>true</Enabled><Hidden>true</Hidden></Settings></Task>' '')) 'Changed timer definition adopted';$acl=Get-Acl -LiteralPath (Join-Path $control 'startup.json');$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-32-545'),'Modify','Allow'));Set-Acl -LiteralPath (Join-Path $control 'startup.json') -AclObject $acl;Assert (-not(Test-RecoveryTaskOwnership $t (Read-RecoveryScope) $xml '')) 'Untrusted timer receipt adopted'}

Case 'epoch-unowned-task-writer-refuses-without-adoption' {Fixture 'task-writer' -Epoch;Open-RecoveryEpoch 'installed' -AssertIdle {};$t=Fixture-Task;$t.Description='Foreign task';Assert (-not(Test-RecoveryTaskOwnership $t (Read-RecoveryScope) '<task />' '')) 'Foreign action adopted';Assert (Test-RecoveryPotentialTaskWriter $t) 'Unowned writer not detectable';$t.Principal.UserId='S-1-5-21-111-222-333-444';Assert (-not(Test-RecoveryTaskOwnership $t (Read-RecoveryScope) '<task />' '')) 'Other SID task adopted';Assert (Test-RecoveryPotentialTaskWriter $t) 'Other SID writer not detectable'}

Case 'epoch-auxiliary-absent-key-preserved' {Fixture 'aux-key-absent' -Epoch -Seed {Remove-Item -LiteralPath $personalize};Open-RecoveryEpoch 'installed' -AssertIdle {};Epoch-Restore;Assert (-not(Test-Path -LiteralPath $personalize)) 'Absent ancillary key created'}

Case 'epoch-native-migration-receipt-precision-and-refusals' {
    Fixture 'native-probe' -Epoch
    Open-RecoveryEpoch 'installed' -AssertIdle {}
    $oldTemp=$env:TEMP
    $p=$null
    try {
        $env:TEMP=$case
        $image=Join-Path $case 'RooIndustriesMigrationProbe.exe'
        $file=Copy-OwnedProbe (Join-Path ([Environment]::GetFolderPath('System')) 'PING.EXE') $image
        $file.Dispose()
        $started=[DateTime]::UtcNow
        for($i=0;$i -lt 16;$i++){
            Close-FixtureProcess $p
            $p=$null
            $p=Start-Process $image -ArgumentList '-n','60','127.0.0.1' -WindowStyle Hidden -PassThru
            $native=(New-OwnedProcess $p).Identity
            $birth=[long]$native.creationTimeFileTimeUtc
            if($birth % 10 -ne 0){break}
        }
        Assert ($birth % 10 -ne 0) 'No non-microsecond native FILETIME observed'
        $state=@{
            probeId=$p.Id;probeStart=[DateTime]::FromFileTimeUtc($birth-1).ToString('o')
            probeIdentity=$native;probeFileIdentity=$file.Identity
        }
        $statePath=Join-Path $case 'roo-industries-migration-state.json'
        [IO.File]::WriteAllText($statePath,(ConvertTo-Json -InputObject $state -Depth 10))
        $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$p.Id)
        Register-RecoveryMigrationArtifacts $started
        $cimBirth=$row.CreationDate.ToUniversalTime().ToFileTimeUtc()
        Assert ($cimBirth -ne $birth) 'Expected CIM to lose native timestamp precision'
        Assert (Test-RecoveryOwnedProcess $row (Read-RecoveryScope)) 'Truncated CIM blocked native receipt'
        $artifact=Join-Path $epochDir 'scenario-migration-before-identity.json'
        $saved=Read-RecoveryJson $artifact
        $exact=$saved.probeIdentity.creationTimeFileTimeUtc -ceq $native.creationTimeFileTimeUtc
        Assert $exact 'Native precision lost'
        Move-Item $artifact (Join-Path $epochDir 'native-good.retained.json')
        $state.probeIdentity=[pscustomobject]@{
            pid=$p.Id;creationTimeFileTimeUtc=($birth-1).ToString();imagePath=$native.imagePath
        }
        [IO.File]::WriteAllText($statePath,(ConvertTo-Json -InputObject $state -Depth 10))
        Expect-Refusal {Register-RecoveryMigrationArtifacts $started} 'Stale native FILETIME'
        Stop-OwnedProcessIdentity $state.probeIdentity
        Assert (-not $p.HasExited) 'Stale native identity stopped process'
        $state.probeIdentity=[pscustomobject]@{
            pid=$p.Id;creationTimeFileTimeUtc=$native.creationTimeFileTimeUtc
            imagePath='C:\Windows\System32\notepad.exe'
        }
        [IO.File]::WriteAllText($statePath,(ConvertTo-Json -InputObject $state -Depth 10))
        Expect-Refusal {Register-RecoveryMigrationArtifacts $started} 'Wrong native image'
        $state.Remove('probeIdentity')
        [IO.File]::WriteAllText($statePath,(ConvertTo-Json -InputObject $state -Depth 10))
        Expect-Refusal {Register-RecoveryMigrationArtifacts $started} 'Missing native receipt'
        Assert (-not $p.HasExited) 'Refusal changed owned probe'
        Stop-OwnedProcessIdentity $native -RequireStopped
        Assert ($p.WaitForExit(5000)) 'Shared exact native stop failed'
        Save-RecoveryJson (Join-Path $epochDir 'native-precision-proof.json') @{
            native=$native;cim=$row.CreationDate.ToFileTimeUtc().ToString()
            diagnosticProbeStart=$state.probeStart;file=$file.Identity
        }
    } finally {
        $env:TEMP=$oldTemp
        Close-FixtureProcess $p
    }
}


Case 'epoch-invalidation-interruption-typed-recovery' {
 foreach($variant in 'missing','zero','one','raw'){
  Fixture ('invalidation-'+$variant) -Epoch -Seed {
   if($variant -ceq 'zero'){Set-ItemProperty $personalize EnableTransparency -Value 0 -Type DWord}
   elseif($variant -ceq 'one'){Set-ItemProperty $personalize EnableTransparency -Value 1 -Type DWord}
   elseif($variant -ceq 'raw'){Set-ItemProperty $personalize EnableTransparency -Value '%raw%' -Type ExpandString}
  }
  $before=Get-RecoveryRegistryValue (Get-Item $personalize).Name 'EnableTransparency'
  Open-RecoveryEpoch 'installed' -AssertIdle {}
  Register-RecoveryAuxiliaryIntent 'invalidation'
  $changed=if($variant -ceq 'zero'){1}else{0}
  Set-ItemProperty $personalize EnableTransparency -Value $changed -Type DWord
  Epoch-Restore
  Assert ((Get-RecoveryRegistryValue (Get-Item $personalize).Name 'EnableTransparency') -ceq $before) ('Interrupted invalidation did not restore '+$variant)
  $receipt=Read-RecoveryJson (Join-Path $epochDir 'auxiliary-EnableTransparency.json')
  Assert ($receipt.scenario -ceq 'invalidation') 'Receipt does not match real dispatcher scenario'
 }
}

foreach($missing in @($Only|Where-Object {$results.name -notcontains $_})){$results.Add(@{name=$missing;passed=$false;error='Selected case does not exist'});'FAIL missing selected case '+$missing}
$results|ConvertTo-Json -Depth 8|Set-Content -LiteralPath (Join-Path $OutDir 'checks.json') -Encoding UTF8
@{
    runnerHash=(Get-FileHash -LiteralPath $Runner).Hash;testHash=(Get-FileHash -LiteralPath $PSCommandPath).Hash
    machine=$env:COMPUTERNAME;sid=$identity.User.Value;admin=$true;before=[bool]$LegacyBefore
    fixture=$OutDir
}|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $OutDir 'identity.json') -Encoding UTF8
} finally {
    $env:TEMP=$oldTempRoot
    $env:TMP=$oldTmpRoot
    Remove-RooIndustriesFixtureTree $compile -IfPresent
}
if($results.Count -eq 0 -or @($results|Where-Object {-not$_.passed}).Count){exit 1}
exit 0
