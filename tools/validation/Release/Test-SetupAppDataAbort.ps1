param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir)
$ErrorActionPreference='Stop'
New-Item -ItemType Directory -Path $OutDir|Out-Null
$work=Join-Path $OutDir ('fixture-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work|Out-Null
$rows=[Collections.Generic.List[object]]::new()
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){$rows.Add(@{passed=$Passed;check=$Name;detail=$Detail});$(if($Passed){'PASS '+$Name}elseif($Detail){'FAIL '+$Name+': '+$Detail}else{'FAIL '+$Name})}
$setupLimit=125000
. (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')
. (Join-Path $Source 'backend\scripts\Validation.Common.ps1')
. (Join-Path $Source 'tools\validation\LoadTimes\LoadTimesHandoff.Common.ps1')
function Stop-Tree($Root,$Processes){
    $tree=[Collections.Generic.List[object]]::new()
    $tree.Add($Root)
    for($i=0;$i -lt $tree.Count;$i++){
        $parent=$tree[$i]
        foreach($row in @($Processes|Where-Object {$_.ParentProcessId -eq $parent.ProcessId})){
            if($row.CreationDate -and $row.CreationDate -gt $parent.CreationDate){$tree.Add($row)}
        }
    }
    $targets=@($tree|ForEach-Object {
        [pscustomobject]@{processId=$_.ProcessId;created=$_.CreationDate;precision=10;image=$_.ExecutablePath}
    })
    foreach($outcome in @(Stop-RooIndustriesProcesses $targets 15000)){
        if($outcome.result -in 'Stopped','Gone'){continue}
        [string]$outcome.target.processId+' '+$outcome.result+' '+$outcome.code
    }
}
function Wait-ProofSetup($Child,[string]$Image,[string]$Name){
    $script:boxes=[Collections.Generic.List[string]]::new()
    $seen=[Collections.Generic.List[string]]::new()
    $phases=[Collections.Generic.List[string]]::new()
    $phaseFile=Join-Path $caseRoot 'phase.txt'
    $phase=''
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while(-not $Child.WaitForExit(250)){
        $at=$clock.Elapsed.TotalSeconds.ToString('0.0')+' s'
        $now=$phase
        try{if([IO.File]::Exists($phaseFile)){$now=[IO.File]::ReadAllText($phaseFile).Trim()}}catch{$now=$phase}
        if($now -cne $phase){$phase=$now;$phases.Add($at+' '+$now)}
        $ids=@($Child.Id)+@(Get-CimInstance Win32_Process -Filter ('ParentProcessId='+$Child.Id)|ForEach-Object {[int]$_.ProcessId})
        foreach($text in [RooIndustriesProof.Boxes]::Close([int[]]$ids,$phaseFile,[Math]::Max(0,$setupLimit-$clock.ElapsedMilliseconds))){$script:boxes.Add($text);$seen.Add($at+' '+$text)}
        if($clock.ElapsedMilliseconds -lt $setupLimit){continue}
        Check $false ('The native setup event proof finishes within '+($setupLimit/1000)+' s') $Name
        $timedOut='The native setup event proof timed out ('+$Name+')'
        $all=@()
        try{$all=@(Get-CimInstance Win32_Process -ErrorAction Stop)}catch{$timedOut+="`nprocesses unread: "+$_.Exception.Message}
        $tree=[Collections.Generic.List[object]]::new()
        $tree.AddRange(@($all|Where-Object {$_.ProcessId -eq $Child.Id}))
        for($i=0;$i -lt $tree.Count;$i++){$tree.AddRange(@($all|Where-Object {$_.ParentProcessId -eq $tree[$i].ProcessId -and $_.CreationDate -gt $tree[$i].CreationDate}))}
        $timedOut+="`nphase.txt="+$phase+"`nphases: "+($phases -join '; ')+'; timed out at '+$clock.Elapsed.TotalSeconds.ToString('0.0')+' s'
        $timedOut+="`nboxes closed: "+$(if($seen.Count){$seen -join '; '}else{'none'})
        $timedOut+="`nsetup processes: "+(@($tree|ForEach-Object {[string]$_.ProcessId+'<'+$_.ParentProcessId+' '+$_.Name+' '+$_.CommandLine}) -join '; ')
        $timedOut+="`nsetup windows: "+(@([RooIndustriesProof.Boxes]::Windows([int[]]@($tree|ForEach-Object {[int]$_.ProcessId}))) -join '; ')
        $log=Join-Path $OutDir ($Name+'-inno.log')
        if(Test-Path -LiteralPath $log){$timedOut+="`nsetup log tail:`n"+(@(Get-Content -LiteralPath $log -Tail 25) -join "`n")}
        $left=@()
        try{$left+=@(Stop-Tree ([pscustomobject]@{ProcessId=$Child.Id;CreationDate=$Child.StartTime;ExecutablePath=$Image}) $all)}catch{$left+=$_.Exception.Message}
        if($left.Count){$timedOut+="`nleft running: "+($left -join '; ')}
        throw $timedOut
    }
    $Child.ExitCode
}
function Compile([string]$Script,[string]$OutputName){
    $arguments=@('/Q','/DAppVersion=0.10.0-beta','/DAppNumericVersion=0.10.0.0',('/DGovernorSetupHash='+$setupHash),('/DGovernorSetupCommonHash='+$commonHash),('/DProcessStopHash='+$stopHash),('/DSourceDir='+$stage),('/DOutputDir='+$work),('/DOutputName='+$OutputName),$Script)
    $text=(& $iscc @arguments 2>&1|Out-String);$code=$LASTEXITCODE
    [IO.File]::WriteAllText((Join-Path $OutDir ($OutputName+'-compile.log')),$text,[Text.UTF8Encoding]::new($false))
    Check ($code -eq 0 -and $text -notmatch '(?im)^Error') ($OutputName+' compiles with the real Inno compiler and zero errors') $text
    if($code -ne 0){throw 'The compiled setup proof failed to build'}
}
try {
    $ping=Join-Path ([Environment]::SystemDirectory) 'ping.exe'
    $pings=@()
    $pingStopFailed=$false
    try{
        foreach($name in 'older','parent','child'){
            $pings+=Start-Process -FilePath $ping -ArgumentList '-n 900 127.0.0.1' -WindowStyle Hidden -PassThru
            $null=$pings[-1].Handle
            Start-Sleep -Milliseconds 50
        }
        $older,$parent,$young=$pings
        $listed=@(Get-CimInstance Win32_Process|Where-Object {$_.ProcessId -in $older.Id,$young.Id})
        $stale=@($listed|Select-Object ProcessId,@{n='ParentProcessId';e={$parent.Id}},CreationDate,ExecutablePath)
        $top=[pscustomobject]@{ProcessId=$parent.Id;CreationDate=$parent.StartTime;ExecutablePath=$ping}
        $left=@(Stop-Tree $top $stale)
        $stopped=$parent.WaitForExit(15000) -and $young.WaitForExit(15000)
        $kept=$stale.Count -eq 2 -and $stopped -and -not $older.HasExited -and -not $left.Count
        Check $kept 'The timeout cleanup stops only processes started after their parent' ($left -join '; ')
    }
    finally{
        $stopErrors=@()
        foreach($process in $pings){
            try {
                if(-not $process.HasExited){$process.Kill()}
                if(-not $process.WaitForExit(5000)){throw 'process did not exit after Kill'}
            } catch {$stopErrors+='PING pid='+$process.Id+' stop error: '+$_.Exception.Message}
            finally {$process.Dispose()}
        }
        if($stopErrors.Count){
            $pingStopFailed=$true
            Check $false 'The check stopped its PING fixtures before removing their files' ($stopErrors -join '; ')
        }
    }
    $iscc=@((Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),(Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'))|Where-Object {Test-Path -LiteralPath $_}|Select-Object -First 1
    if(-not$iscc){throw 'Inno Setup 6 was not found'}
    & (Join-Path $Source 'tools\validation\Shared\Initialize-SetupModuleCache.ps1') -IsccPath $iscc
    [IO.File]::WriteAllText((Join-Path $OutDir 'compiler.txt'),$iscc+"`n"+(Get-Item -LiteralPath $iscc).VersionInfo.FileVersion)
    $folders=Join-Path $work 'folders';New-Item -ItemType Directory -Path $folders|Out-Null
    'private setup AppData fixture'|Set-Content -LiteralPath (Join-Path $work 'fixture-owner.txt')
    $folders|Set-Content -LiteralPath (Join-Path $work 'fixture-folders.txt')
    New-Item -ItemType Directory -Path (Join-Path $folders 'redir\Local'),(Join-Path $folders 'redir\Roaming')|Out-Null
    Add-Type -Path (Join-Path $Source 'tools\validation\RedirectedFolders\Fixture.cs')
    Add-Type -TypeDefinition @'
using System;using System.Collections.Generic;using System.Runtime.InteropServices;using System.Text;
namespace RooIndustriesProof{public static class Boxes{
delegate bool Visit(IntPtr w,IntPtr l);
[DllImport("user32.dll")]static extern bool EnumWindows(Visit v,IntPtr l);
[DllImport("user32.dll")]static extern bool EnumChildWindows(IntPtr w,Visit v,IntPtr l);
[DllImport("user32.dll")]static extern uint GetWindowThreadProcessId(IntPtr w,out int p);
[DllImport("user32.dll")]static extern bool IsWindowVisible(IntPtr w);
[DllImport("user32.dll",CharSet=CharSet.Unicode)]static extern int GetClassName(IntPtr w,StringBuilder s,int n);
[DllImport("user32.dll",EntryPoint="SendMessageTimeoutW",CharSet=CharSet.Unicode)]static extern IntPtr SendMessageTimeout(IntPtr w,uint m,IntPtr a,StringBuilder s,uint f,uint t,out IntPtr r);
[DllImport("user32.dll")]static extern bool PostMessage(IntPtr w,uint m,IntPtr a,IntPtr b);
public static string[] Close(int[] ids,string phase,long wait){
var until=System.Diagnostics.Stopwatch.StartNew();
var shown=new List<string>();
EnumWindows((w,l)=>{int p;GetWindowThreadProcessId(w,out p);var c=new StringBuilder(64);GetClassName(w,c,c.Capacity);
if(Array.IndexOf(ids,p)<0||!IsWindowVisible(w)||c.ToString()!="#32770")return true;
var text=new List<string>();
EnumChildWindows(w,(k,m)=>{var n=new StringBuilder(64);GetClassName(k,n,n.Capacity);var t=new StringBuilder(4096);IntPtr r;var left=wait-until.ElapsedMilliseconds;if(left<=0||SendMessageTimeout(k,0x0D,(IntPtr)t.Capacity,t,3,(uint)left,out r)==IntPtr.Zero)return false;if(n.ToString()=="Static"&&t.Length>0)text.Add(t.ToString());return true;},IntPtr.Zero);
shown.Add((System.IO.File.Exists(phase)?System.IO.File.ReadAllText(phase).Trim():"")+"-box="+string.Join(" ",text).Replace("\r"," ").Replace("\n"," ").Trim());
PostMessage(w,0x10,IntPtr.Zero,IntPtr.Zero);return true;},IntPtr.Zero);
return shown.ToArray();}
[DllImport("user32.dll",CharSet=CharSet.Unicode)]static extern int GetWindowText(IntPtr w,StringBuilder s,int n);
public static string[] Windows(int[] ids){
var found=new List<string>();
EnumWindows((w,l)=>{int p;GetWindowThreadProcessId(w,out p);if(Array.IndexOf(ids,p)<0)return true;var c=new StringBuilder(64);GetClassName(w,c,c.Capacity);var t=new StringBuilder(512);GetWindowText(w,t,t.Capacity);
found.Add(p+" "+c+(IsWindowVisible(w)?" visible ":" hidden ")+t.ToString().Replace("\r"," ").Replace("\n"," "));return true;},IntPtr.Zero);
return found.ToArray();}}}
'@
    $stage=Join-Path $work 'payload';New-Item -ItemType Directory -Path (Join-Path $stage 'backend\scripts'),(Join-Path $stage 'assets\brand\roo-industries')|Out-Null
    Copy-Item -LiteralPath (Join-Path $Source 'assets\brand\roo-industries\favicon.ico') -Destination (Join-Path $stage 'assets\brand\roo-industries\favicon.ico')
    Copy-Item -LiteralPath (Join-Path $Source 'LICENSE') -Destination (Join-Path $stage 'LICENSE.txt')
    [IO.File]::WriteAllText((Join-Path $stage 'proof-payload.txt'),'replacement payload')
    New-Item -ItemType Directory -Path (Join-Path $stage 'app')|Out-Null
    foreach($name in 'unins000.dat','app\RooIndustries.OptimizationSuite.App.exe'){[IO.File]::WriteAllText((Join-Path $stage $name),'installed layout')}
    $recorder=@'
param([string]$Action,[string]$AppRoot,[string]$LogPath)
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'calls.txt'),$Action+"`r`n")
if($Action -eq 'Suspend' -and (Test-Path -LiteralPath (Join-Path $AppRoot 'suspend-fails.txt'))){exit 1}
if($Action -eq 'Resume'){Add-Content -LiteralPath $LogPath -Value ([DateTime]::UtcNow.ToString('o')+' Resume Governor synced for '+$AppRoot+'\Daten-'+[char]0xF6+[char]0x6771+[char]0x4EAC+': registered=True enabled=True running=False paused=False') -Encoding UTF8}
exit 0
'@
    [IO.File]::WriteAllText((Join-Path $stage 'backend\scripts\Invoke-GovernorSetup.ps1'),$recorder)

    [IO.File]::WriteAllText((Join-Path $stage 'backend\scripts\BrandCompatibility.Common.ps1'),'private Inno action recorder')
    $setupHash=(Get-FileHash (Join-Path $stage 'backend\scripts\Invoke-GovernorSetup.ps1')).Hash
    $commonHash=(Get-FileHash (Join-Path $stage 'backend\scripts\BrandCompatibility.Common.ps1')).Hash
    $stopSource=Join-Path $stage 'backend\native\ProcessOutput\RooIndustriesProcessStop.cs'
    New-Item -ItemType Directory -Path (Split-Path $stopSource -Parent)|Out-Null
    Copy-Item -LiteralPath (Join-Path $Source 'backend\native\ProcessOutput\RooIndustriesProcessStop.cs') -Destination $stopSource
    $stopHash=(Get-FileHash $stopSource).Hash
    $installerPath=Join-Path $Source 'tools\release\RooIndustries.OptimizationSuite.iss'
    $helperPath=Join-Path $Source 'tools\release\SetupProcess.iss'
    $installer=[IO.File]::ReadAllText($installerPath);$helper=[IO.File]::ReadAllText($helperPath)
    $dontCopy=[regex]::Matches($installer,'(?m)^Source: .*; Flags: dontcopy\r?$')
    $setupFiles=@($dontCopy|ForEach-Object {$_.Value.TrimEnd()}) -join "`n"
    Compile $installerPath 'ProductInstallerCompileOnly'
    $code=$installer.Substring($installer.IndexOf('[Code]')+6)
    $code=$code.Replace('function InitializeSetup(): Boolean;','function ProductInitializeSetup(): Boolean;').Replace('procedure DeinitializeSetup();','procedure ProductDeinitializeSetup();')
    $code=$code.Replace('#include "SetupProcess.iss"',('#include "'+$helperPath+'"'))
    $prepareStart=$code.IndexOf('function PrepareToInstall(var NeedsRestart: Boolean): String;')
    $prepareEnd=$code.IndexOf('procedure CurStepChanged(', $prepareStart)
    $prepare=$code.Substring($prepareStart,$prepareEnd-$prepareStart)
    $prepare=[regex]::Replace($prepare,'(?m)^(\s*)Result := ([^\r\n]+);','$0'+"`n"+'$1ProofResult := Result;')
    $prepare=[regex]::Replace($prepare,'(?m)^(\s*)exit;','$1begin ProofReturned := True; exit; end;')
    $prepare=[regex]::Replace($prepare,'\r?\nend;\s*$',"`n"+'  ProofReturned := True;'+"`n"+'end;'+"`n")
    $code=($code.Substring(0,$prepareStart)+$prepare+$code.Substring($prepareEnd)).Replace('function PrepareToInstall(','function ProductPrepareToInstall(')
    $code=$code.Replace('#include "'+$helperPath+'"','#include "'+$helperPath+'"'+"`n"+'var ProofResult: String; ProofReturned: Boolean;')
    $wrapper=@'
var
  ProofWork, ProofUninstall: String;
  ProofFixtureKey, ProofUserKey: THandle;
function ProofLoad(Path: String; var Key: THandle; Access, Options, Reserved: DWORD): Longint; external 'RegLoadAppKeyW@advapi32.dll stdcall';
function ProofOpen(Key: THandle; Sub: String; Options, Access: DWORD; var ResultKey: THandle): Longint; external 'RegOpenKeyExW@advapi32.dll stdcall';
function ProofOverride(Key, NewKey: THandle): Longint; external 'RegOverridePredefKey@advapi32.dll stdcall';
function ProofClose(Key: THandle): Longint; external 'RegCloseKey@advapi32.dll stdcall';
function InitializeSetup(): Boolean;
begin
  ProofWork := ExpandConstant('{param:proofwork}');
  if (ProofWork = '') or (Pos(Lowercase(ProofWork + '\'), Lowercase(ExpandConstant('{param:DIR}'))) <> 1) and DirExists(ExtractFileDrive(ExpandConstant('{param:DIR}')) + '\') then RaiseException('Proof install path differs');
  SaveStringToFile(ProofWork + '\phase.txt', 'install', False);
  if ProofLoad(ExpandConstant('{param:proofhive}'), ProofFixtureKey, $F003F, 0, 0) <> 0 then RaiseException('Proof hive failed');
  if ProofOpen(ProofFixtureKey, ExpandConstant('{param:proofsid}'), 0, $F003F, ProofUserKey) <> 0 then RaiseException('Proof SID failed');
  if ProofOverride(HKCU, ProofUserKey) <> 0 then RaiseException('Proof override failed');
  Result := ProductInitializeSetup();
end;
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
begin
  if ExpandConstant('{param:proofskip|0}') = '1' then
  begin
    Result := 'Setup stopped before the app folder check.';
    exit;
  end;
  Result := ProductPrepareToInstall(NeedsRestart);
  if (Result <> '') and (ExpandConstant('{param:proofretry|0}') = '1') then
  begin
    if not Exec(ExpandConstant('{sys}\icacls.exe'), AddQuotes(ExpandConstant('{app}\backend\bin\keep.txt')) + ' /grant *S-1-5-32-545:M /Q', '', SW_HIDE, ewWaitUntilTerminated, Code) or (Code <> 0) then RaiseException('Proof retry change failed');
    Result := ProductPrepareToInstall(NeedsRestart);
  end;
end;
procedure DeinitializeSetup();
var
  Calls: AnsiString;
begin
  SaveStringToFile(ProofWork + '\phase.txt', 'uninstall', False);
  try
    ProofUninstall := IntToStr(Ord(InitializeUninstall()));
  except
    ProofUninstall := GetExceptionMessage;
  end;
  SaveStringToFile(ProofWork + '\prepare.txt', 'uninstall=' + ProofUninstall + #13#10 + 'returned=' + IntToStr(Ord(ProofReturned)) + #13#10 + 'result=' + ProofResult + #13#10 + 'suspended=' + IntToStr(Ord(GovernorSuspended)) + #13#10 + 'refusal=' + SetupFolderRefusal, False);
  Calls := '';
  if SetupFolder <> '' then LoadStringFromFile(SetupFolder + '\calls.txt', Calls);
  SaveStringToFile(ProofWork + '\calls.txt', String(Calls), False);
  SaveStringToFile(ProofWork + '\phase.txt', 'finish', False);
  ProductDeinitializeSetup();
  ProofOverride(HKCU, 0);
  ProofClose(ProofUserKey);
  ProofClose(ProofFixtureKey);
end;
'@
    if(-not$helper.Contains('SetupFolderRefusal')){$wrapper='var SetupFolderRefusal: String;'+"`n"+$wrapper}
    $fixture=@"
#define AppName "Roo Industries setup event proof"
#define AppExe "RooIndustries.OptimizationSuite.App.exe"
[Setup]
AppId={{7EA5E869-74C9-4947-9A3D-F7756C407C71}
AppName={#AppName}
AppVersion=0
DefaultDirName={tmp}\unused-proof
Uninstallable=no
PrivilegesRequired=admin
DisableProgramGroupPage=yes
DisableDirPage=yes
OutputDir={#OutputDir}
OutputBaseFilename=SetupEventProof
[Files]
$setupFiles
Source: "{#SourceDir}\proof-payload.txt"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceDir}\unins000.dat"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceDir}\app\{#AppExe}"; DestDir: "{app}\app"; Flags: ignoreversion
[Code]
$code
$wrapper
"@
    $fixturePath=Join-Path $work 'SetupEventProof.iss';[IO.File]::WriteAllText($fixturePath,$fixture,[Text.UTF8Encoding]::new($false))
    Compile $fixturePath 'SetupEventProof'
    $admin=Join-Path ($env:SystemDrive+'\') ('roo-industries-setup-proof-'+[Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $admin|Out-Null
    icacls.exe $admin /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'|Out-Null
    $limited=$LASTEXITCODE
    icacls.exe $admin /setowner '*S-1-5-32-544'|Out-Null
    if($limited -ne 0 -or $LASTEXITCODE -ne 0){throw 'The setup proof folder could not be limited to administrators'}
    foreach($case in @('reparse-parent','unc','valid')){
        try{[FolderFixture]::Begin($work,$(if($case -eq 'valid'){'redirect-string'}else{$case}),'setup');$sid=[FolderFixture]::Sid}finally{[FolderFixture]::End()}
        $hive=Join-Path $work ($(if($case -eq 'valid'){'redirect-string'}else{$case})+'-setup-users.hive')
        $caseRoot=Join-Path $admin $case;$app=Join-Path $caseRoot 'app';New-Item -ItemType Directory -Path $app|Out-Null
        $file=Join-Path $app 'proof-payload.txt';[IO.File]::WriteAllText($file,'original payload')
        icacls.exe $caseRoot /setowner '*S-1-5-32-544' /T /C /Q|Out-Null;$given=$LASTEXITCODE
        icacls.exe $caseRoot /reset /T /C /Q|Out-Null
        if($given -ne 0 -or $LASTEXITCODE -ne 0){throw 'The fixture folder could not be given to administrators'}
        $start=[Diagnostics.ProcessStartInfo]::new((Join-Path $work 'SetupEventProof.exe'),('/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR="'+$app+'" /proofwork="'+$caseRoot+'" /proofhive="'+$hive+'" /proofsid='+$sid+' /LOG="'+(Join-Path $OutDir ($case+'-inno.log'))+'"'))
        $start.UseShellExecute=$false;$child=[Diagnostics.Process]::Start($start)
        try{$exit=Wait-ProofSetup $child $start.FileName $case}finally{$child.Dispose()}
        $report=[IO.File]::ReadAllText((Join-Path $caseRoot 'prepare.txt'));$calls=[IO.File]::ReadAllText((Join-Path $caseRoot 'calls.txt'));$payload=[IO.File]::ReadAllText($file)
        [IO.File]::WriteAllText((Join-Path $OutDir ($case+'-report.txt')),$report+"`nexit="+$exit+"`ncalls="+$calls+"`npayload="+$payload,[Text.UTF8Encoding]::new($false))
        if($case -eq 'valid'){
            Check ($exit -eq 0 -and $report -match '(?m)^returned=1' -and $report -match '(?m)^result=\r?$' -and $report -match '(?m)^suspended=1' -and $calls -match '(?m)^Suspend\r?$' -and $report -match '(?m)^uninstall=1\r?$') 'Valid AppData reaches the real Suspend and marks GovernorSuspended, and uninstall goes ahead from that folder' $report
            Check ($payload -ceq 'replacement payload' -and $calls -match '(?m)^Resume\r?$') 'Valid AppData installs the fixture payload and resumes after install' $calls
            $synced=@(([Text.UTF8Encoding]::new($false).GetString([IO.File]::ReadAllBytes((Join-Path $OutDir 'valid-inno.log'))) -split '\r?\n')|Where-Object {$_.Contains('Governor synced for')})
            $expected='Governor synced for '+$app+'\Daten-'+[char]0xF6+[char]0x6771+[char]0x4EAC+': registered=True enabled=True running=False paused=False'
            Check (@(Get-HandoffResumeLines ([IO.File]::ReadAllBytes((Join-Path $OutDir 'valid-inno.log')))|Where-Object {$_.text -ceq $expected}).Count -eq 1) 'Setup logs the governor''s UTF-8 Resume line with a non-ASCII root exactly, and the hand-off re-record reads it' ($synced -join ' | ')
        }else{
            Check ($exit -ne 0 -and $report -match '(?m)^returned=1' -and $report -match "(?m)^result=The app needs this Windows user's AppData folder.* No files were changed\.") ($case+' PrepareToInstall returns the refusal and stops installation') $report
            Check ($payload -ceq 'original payload' -and $report -match '(?m)^suspended=0' -and $calls -eq '') ($case+' keeps the existing file and never suspends or resumes') ($payload+' '+$calls)
        }
        if($case -eq 'valid'){$validHive=$hive;$validSid=$sid}
    }
    $me=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $writers=@{'user-writable'='*S-1-5-32-545:(OI)(CI)M';'owner-writable'=('*'+$me+':(OI)(CI)M');'service-writable'='*S-1-5-80-880578595-1860270145-482643319-2788375705-1540778122:(OI)(CI)M';'attribute-writable'='*S-1-5-32-545:(WA)'}
    $free=@([char[]](90..68)|Where-Object {-not(Test-Path -LiteralPath ([string]$_+':\'))})[0]
    $programFiles=Join-Path $env:ProgramFiles ('roo-industries-setup-proof-'+[Guid]::NewGuid().ToString('N'));New-Item -ItemType Directory -Path $programFiles|Out-Null
    icacls.exe $programFiles /setowner '*S-1-5-32-544'|Out-Null;$given=$LASTEXITCODE
    icacls.exe $programFiles /reset|Out-Null
    if($given -ne 0 -or $LASTEXITCODE -ne 0){throw 'The Program Files fixture folder could not be given to administrators'}
    Add-Type -Namespace RooIndustriesProof -Name Acl -MemberDefinition '[DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)]public static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string s,int r,out IntPtr sd,IntPtr size);[DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)]public static extern bool SetFileSecurity(string n,int i,IntPtr sd);[DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)]public static extern bool GetFileSecurity(string n,int i,byte[] sd,int l,out int need);[DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)]public static extern bool ConvertSecurityDescriptorToStringSecurityDescriptor(byte[] sd,int r,int i,out string s,IntPtr l);'
    function Get-Dacl([string]$Path){$need=0;[void][RooIndustriesProof.Acl]::GetFileSecurity($Path,4,$null,0,[ref]$need);$sd=New-Object byte[] $need;$text=$null;if(-not([RooIndustriesProof.Acl]::GetFileSecurity($Path,4,$sd,$need,[ref]$need) -and [RooIndustriesProof.Acl]::ConvertSecurityDescriptorToStringSecurityDescriptor($sd,1,4,[ref]$text,[IntPtr]::Zero))){throw ('The permission list could not be read: '+$Path)};$text}
    $owned=@('owned','owned-parent')
    $layout=@('protected','file-writable','file-symlink','file-hardlink','file-hardlink-unreadable','unreadable-entry','retry','relaunch','retry-relaunch','skip-relaunch','skip-refused')
    $inheritOnly=@{'app-inherits-writable'='app';'child-inherits-writable'='app\backend'}
    function Get-TreeState([string]$Root){(@(Get-Item -LiteralPath $Root -Force)+@(Get-ChildItem -LiteralPath $Root -Force -Recurse)|ForEach-Object{$_.FullName+'|'+(Get-Acl -LiteralPath $_.FullName).Sddl+'|'+$(if(-not $_.PSIsContainer){try{(Get-FileHash -LiteralPath $_.FullName).Hash}catch{'unreadable'}})}) -join "`n"}
    function Open-LockedEntry{if(-not $script:locked){return $true};takeown.exe /F $script:locked /A|Out-Null;$given=$LASTEXITCODE;$script:lockedDacl=$(try{Get-Dacl $script:locked}catch{$_.Exception.Message});icacls.exe $script:locked /reset /Q|Out-Null;if($given -ne 0 -or $LASTEXITCODE -ne 0){return $false};$script:locked=$null;$true}
    function Start-ProofSetup([string]$Name,[string]$Extra=''){
        $start=[Diagnostics.ProcessStartInfo]::new((Join-Path $work 'SetupEventProof.exe'),('/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR="'+$app+'" /proofwork="'+$caseRoot+'" /proofhive="'+$validHive+'" /proofsid='+$validSid+'  /LOG="'+(Join-Path $OutDir ($Name+'-inno.log'))+'"'+$Extra))
        $start.UseShellExecute=$false;$child=[Diagnostics.Process]::Start($start)
        try{$code=Wait-ProofSetup $child $start.FileName $Name}finally{$child.Dispose()}
        $text=[IO.File]::ReadAllText((Join-Path $caseRoot 'prepare.txt'))+(@($script:boxes|ForEach-Object {"`n"+$_}) -join '')
        [IO.File]::WriteAllText((Join-Path $OutDir ($Name+'-report.txt')),$text+"`nexit="+$code,[Text.UTF8Encoding]::new($false))
        return @($code,$text)
    }
    $refusal='The app folder .* passes through a link, could not be fully checked, or a standard Windows user owns it or can change it'
    $prepareRefusedExit=7
    $runs=@('link','under-link','user-writable','owner-writable','service-writable','attribute-writable','missing-parent','inherits-writable','object-inherits-writable','app-inherits-writable','child-inherits-writable','child-writable','child-link','missing-drive','quoted','default','repair','protected','owned','owned-parent','file-writable','file-symlink','file-hardlink','file-hardlink-unreadable','unreadable-entry','retry','relaunch','retry-relaunch','skip-relaunch','skip-refused','null-acl')
    $ran=0
    foreach($run in $runs){
        $ran++
        try{
            $case=$run
            $caseRoot=$(if($case -in 'default','repair'){Join-Path $programFiles ('default'+$run.Substring($case.Length))}elseif($case -in $owned -or $case -in $layout -and $case -ne 'protected'){Join-Path $programFiles $run}else{Join-Path $admin $run})
            if($case -ne 'repair'){New-Item -ItemType Directory -Path $caseRoot|Out-Null}
            $canary=Join-Path $caseRoot 'canary'
            $app=Join-Path $caseRoot 'app'
            if($case -eq 'link'){
                New-RooIndustriesAdminCanary $canary;$kept=Join-Path $canary 'setup';New-RooIndustriesAdminCanary $kept
                New-RooIndustriesJunction $app $canary
            }elseif($case -eq 'under-link'){
                New-RooIndustriesAdminCanary $canary;$kept=Join-Path $canary 'app\setup';New-RooIndustriesAdminCanary $kept
                New-RooIndustriesJunction (Join-Path $caseRoot 'link') $canary;$app=Join-Path $caseRoot 'link\app'
            }elseif($writers.ContainsKey($case)){
                New-Item -ItemType Directory -Path (Join-Path $app 'setup')|Out-Null;[IO.File]::WriteAllText((Join-Path $app 'setup\keep.txt'),'canary')
                icacls.exe $app /grant $writers[$case]|Out-Null
                if($LASTEXITCODE -ne 0){throw ('The '+$case+' fixture folder could not be opened to its writer')}
            }elseif($case -eq 'child-writable'){
                $sub=Join-Path $app 'backend\scripts';New-Item -ItemType Directory -Path $sub|Out-Null;[IO.File]::WriteAllText((Join-Path $sub 'keep.txt'),'canary')
                icacls.exe $sub /grant '*S-1-5-32-545:(OI)(CI)M'|Out-Null
                if($LASTEXITCODE -ne 0){throw 'The child-writable fixture folder could not be opened to standard users'}
            }elseif($case -eq 'child-link'){
                New-RooIndustriesAdminCanary $canary;$kept=$canary
                New-Item -ItemType Directory -Path $app|Out-Null;New-RooIndustriesJunction (Join-Path $app 'setup') $canary
            }elseif($case -in 'inherits-writable','object-inherits-writable'){
                icacls.exe $caseRoot /grant $(if($case -eq 'inherits-writable'){'*S-1-5-11:(OI)(CI)(IO)M'}else{'*S-1-5-11:(OI)(IO)M'})|Out-Null
                if($LASTEXITCODE -ne 0){throw 'The fixture root could not pass write rights to new folders'}
            }elseif($inheritOnly.ContainsKey($case)){
                $sub=Join-Path $caseRoot $inheritOnly[$case];New-Item -ItemType Directory -Path $sub|Out-Null
                icacls.exe $sub /grant '*S-1-5-32-545:(OI)(CI)(IO)M'|Out-Null
                if($LASTEXITCODE -ne 0){throw 'The fixture folder could not pass write rights to what setup creates in it'}
            }elseif($case -eq 'missing-parent'){
                icacls.exe $caseRoot /grant '*S-1-5-11:(AD)'|Out-Null
                if($LASTEXITCODE -ne 0){throw 'The fixture root could not be opened to new folders from standard users'}
            }elseif($case -eq 'missing-drive'){
                if(-not $free){throw 'No free drive letter is left for the missing drive case'}
                $app=[string]$free+':\'+(Split-Path $admin -Leaf)+'\app'
            }elseif($case -eq 'quoted'){
                $app=Join-Path $caseRoot ('O'+[char]0x2019+'Neil''s caf'+[char]0xE9+'\app');New-Item -ItemType Directory -Path $app|Out-Null
            }elseif($case -in $owned -or $case -in $layout){
                $top=$(if($case -in $owned){Join-Path $caseRoot 'Roo Industries'}else{$app})
                if($top -ne $app){$app=Join-Path $top 'Optimization Suite'}
                foreach($sub in 'app','backend\bin','backend\scripts','setup'){New-Item -ItemType Directory -Path (Join-Path $app $sub) -Force|Out-Null}
                if($top -ne $app){[IO.File]::WriteAllText((Join-Path $top 'other.txt'),'canary')}
                foreach($name in 'unins000.dat','app\RooIndustries.OptimizationSuite.App.exe','backend\bin\keep.txt','backend\scripts\old.ps1','setup\keep.txt'){[IO.File]::WriteAllText((Join-Path $app $name),'canary')}
                [IO.File]::WriteAllText((Join-Path $app 'proof-payload.txt'),'original payload')
                if($case -in 'relaunch','retry-relaunch','skip-relaunch','skip-refused'){Add-Type -TypeDefinition 'public static class Started{public static void Main(){System.IO.File.WriteAllText(System.IO.Path.Combine(System.AppDomain.CurrentDomain.BaseDirectory,"started.txt"),"started");}}' -OutputAssembly (Join-Path $app 'app\RooIndustries.OptimizationSuite.App.exe') -OutputType WindowsApplication}
                if($case -eq 'retry-relaunch'){[IO.File]::WriteAllText((Join-Path $app 'suspend-fails.txt'),'canary')}
            }elseif($case -eq 'null-acl'){
                New-Item -ItemType Directory -Path $app|Out-Null
            }
            if($case -notin 'link','under-link','child-link','missing-drive','repair'){
                icacls.exe $caseRoot /setowner '*S-1-5-32-544' /T /C /Q|Out-Null;$given=$LASTEXITCODE
                if($case -in 'quoted','default','null-acl' -or $case -in $owned -or $case -in $layout){icacls.exe $caseRoot /reset /T /C /Q|Out-Null}
                if($given -ne 0 -or $LASTEXITCODE -ne 0){throw 'The fixture folder could not be given to administrators'}
            }elseif($case -eq 'child-link'){
                icacls.exe $caseRoot /setowner '*S-1-5-32-544' /Q|Out-Null;$given=$LASTEXITCODE
                icacls.exe $app /setowner '*S-1-5-32-544' /Q|Out-Null
                if($given -ne 0 -or $LASTEXITCODE -ne 0){throw 'The fixture folder could not be given to administrators'}
            }
            if($case -eq 'protected'){
                icacls.exe $app /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /Q|Out-Null
                if($LASTEXITCODE -ne 0){throw 'The install folder fixture could not be limited to administrators'}
                icacls.exe $caseRoot /grant '*S-1-5-11:(AD)' '*S-1-5-11:(OI)(CI)(IO)M' /Q|Out-Null
                if($LASTEXITCODE -ne 0){throw 'The fixture root could not be opened like the root of a drive'}
            }elseif($case -in 'file-writable','retry','relaunch','skip-refused'){
                icacls.exe (Join-Path $app 'backend\bin\keep.txt') /grant '*S-1-5-32-545:M' /Q|Out-Null
                if($LASTEXITCODE -ne 0){throw 'The fixture file could not be opened to standard users'}
            }
            if($case -in $owned){
                icacls.exe $(if($case -eq 'owned-parent'){$top}else{$app}) /setowner ('*'+$me) /T /C /Q|Out-Null
                if($LASTEXITCODE -ne 0){throw 'The install folder fixture could not be handed to the signed-in account'}
            }
            if($case -in 'file-symlink','file-hardlink','file-hardlink-unreadable','retry'){
                New-RooIndustriesAdminCanary $canary
                $planted=Join-Path $app $(if($case -eq 'file-symlink'){'backend\bin\cache.txt'}elseif($case -eq 'retry'){'link.txt'}else{'backend\bin\outside.txt'})
                cmd.exe /d /c ('mklink '+$(if($case -ne 'file-symlink'){'/H '}else{''})+'"'+$planted+'" "'+(Join-Path $canary 'keep.txt')+'"')|Out-Null
                if($LASTEXITCODE -ne 0){throw ('The fixture link could not be made: '+$planted)}
                if($case -eq 'file-hardlink-unreadable'){
                    icacls.exe (Join-Path $canary 'keep.txt') /deny '*S-1-5-32-544:(RD)' /Q|Out-Null
                    if($LASTEXITCODE -ne 0){throw 'The linked file could not be closed to reads by administrators'}
                }
                $canaryAcl=(Get-Acl -LiteralPath $canary).Sddl+'|'+(Get-Acl -LiteralPath (Join-Path $canary 'keep.txt')).Sddl
            }
            if($case -eq 'null-acl'){
                $descriptor=[IntPtr]::Zero
                if(-not([RooIndustriesProof.Acl]::ConvertStringSecurityDescriptorToSecurityDescriptor('D:NO_ACCESS_CONTROL',1,[ref]$descriptor,[IntPtr]::Zero) -and [RooIndustriesProof.Acl]::SetFileSecurity($app,4,$descriptor))){throw 'The app folder fixture could not be left without a permission list'}
                $sddl=Get-Dacl $app;if($sddl -ne 'D:NO_ACCESS_CONTROL'){throw ('The app folder fixture still has a permission list: '+$sddl)}
            }
            if($case -eq 'protected'){
                $tree=@($app,(Join-Path $app 'backend'),(Join-Path $app 'backend\bin'),(Join-Path $app 'backend\bin\keep.txt'),(Join-Path $app 'backend\scripts\old.ps1'))
                $before=@(foreach($path in $tree){(Get-Acl -LiteralPath $path).Sddl})
            }elseif($case -in $owned -or $case -in $layout){$before=Get-TreeState $top}
            if($case -eq 'unreadable-entry'){
                $locked=Join-Path $app 'backend\bin\keep.txt'
                icacls.exe $locked /setowner '*S-1-5-18' /Q|Out-Null;$given=$LASTEXITCODE
                icacls.exe $locked /inheritance:r /grant:r '*S-1-5-18:F' /Q|Out-Null
                if($given -ne 0 -or $LASTEXITCODE -ne 0){throw 'The fixture file could not be closed to administrators'}
            }
            $exit,$report=Start-ProofSetup $run $(if($case -eq 'relaunch'){' /ROORELAUNCH=1'}elseif($case -eq 'retry-relaunch'){' /ROORELAUNCH=1 /proofretry=1'}elseif($case -like 'skip-*'){' /ROORELAUNCH=1 /proofskip=1'})
            $lockedDacl=$null
            if(-not(Open-LockedEntry)){throw 'The fixture file could not be given back to administrators'}
            if($case -eq 'unreadable-entry'){Check ($lockedDacl -cmatch '^D:P(AI)?\(A;;FA;;;SY\)$') 'Setup and uninstall leave the permissions of a file they could not check as they were' $lockedDacl}
            if($case -in 'quoted','default','repair','protected'){
                $passes=@{quoted='An app folder named with straight and curly apostrophes installs, and uninstall goes ahead from it';default='A new app folder in Program Files installs, and uninstall goes ahead from it';repair='Setup run again over a Program Files install installs, and uninstall goes ahead from it';protected='An administrators-owned install folder with its own administrators-only permissions, under a folder standard users can add to, installs, and uninstall goes ahead from it'}
                Check ($exit -eq 0 -and $report -match '(?m)^result=\r?$' -and $report -match '(?m)^suspended=1' -and $report -match '(?m)^uninstall=1\r?$' -and [IO.File]::ReadAllText((Join-Path $app 'proof-payload.txt')) -ceq 'replacement payload') ($passes[$case]) $report
                if($case -eq 'protected'){
                    $changed=@(for($k=0;$k -lt $tree.Count;$k++){$sddl=(Get-Acl -LiteralPath $tree[$k]).Sddl;if($sddl -cne $before[$k]){$tree[$k]+' '+$sddl}})
                    Check (-not $changed.Count -and [IO.File]::ReadAllText((Join-Path $app 'backend\bin\keep.txt')) -ceq 'canary') ('The protected install folder and everything setup keeps in it keep their owner and permission lists byte for byte, and their contents') ($changed -join '; ')
                }
                continue
            }
            if($case -eq 'missing-drive'){
                Check ($exit -ne 0 -and $report -match '(?m)^uninstall=0\r?$' -and $report -match '(?m)^suspended=0') ('An app folder on a drive that does not exist is refused by setup and uninstall') $report
                continue
            }
            if($case -like 'skip-*'){
                $started=Join-Path $app 'app\started.txt'
                for($i=0;$i -lt 40 -and -not(Test-Path -LiteralPath $started);$i++){Start-Sleep -Milliseconds 250}
                $logged=[IO.File]::ReadAllText((Join-Path $OutDir ($run+'-inno.log')))
                if($case -eq 'skip-relaunch'){Check ($exit -eq $prepareRefusedExit -and $report -match '(?m)^returned=0' -and (Test-Path -LiteralPath $started) -and $logged.Contains('Relaunched the app after update setup.')) 'A silent update that stops before its app folder check checks the folder at the end and relaunches the app when it passes' ($report+$logged)}
                else{Check ($exit -eq $prepareRefusedExit -and $report -match '(?m)^returned=0' -and $logged.Contains('APP_FOLDER_REFUSED '+$app) -and -not(Test-Path -LiteralPath $started) -and (Get-TreeState $top) -ceq $before) 'A silent update that stops before its app folder check starts nothing when the check at the end refuses the folder' ($report+$logged)
                    Check (@(($report -split '\r?\n') -like 'finish-box=*').Count -eq 1 -and $report -match ('(?m)^finish-box=The app folder '+[regex]::Escape($app)+' passes through a link')) 'A silent update that stops before its app folder check shows the refusal at the end once, in a message box the silent switches do not hide' $report}
                continue
            }
            if($case -eq 'retry-relaunch'){
                $running=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($app+'\',[StringComparison]::OrdinalIgnoreCase)}|ForEach-Object ExecutablePath)
                $made=Join-Path $app 'setup\calls.txt'
                Check ($exit -eq $prepareRefusedExit -and $report -match ('(?m)^result='+$refusal) -and (Test-Path -LiteralPath $made) -and [IO.File]::ReadAllText($made) -ceq "Suspend`r`nResume`r`n" -and -not $running.Count -and -not(Test-Path -LiteralPath (Join-Path $app 'app\started.txt'))) 'An update whose first try passed the folder check and then failed, and whose retry refuses the folder, starts nothing from it and deletes nothing in it when setup ends, the setup folder the first try made and the relaunch included' ($running -join '; ')
                continue
            }
            Check ($exit -ne 0 -and $report -match '(?m)^returned=1' -and $report -match ('(?m)^result='+$refusal) -and $report.Contains($app) -and $report -match '(?m)^suspended=0') ($case+' install folder is refused by name before setup changes anything') $report
            Check ($report -match '(?m)^uninstall=0\r?$') ($case+' install folder is refused by uninstall too') $report
            $untouched=$(if($case -in $owned -or $case -in $layout){(Get-TreeState $top) -ceq $before}else{-not(Test-Path -LiteralPath (Join-Path $app 'proof-payload.txt'))})
            if($case -in 'link','under-link','child-link'){$untouched=$untouched -and (Test-RooIndustriesAdminCanary $canary) -and (Test-RooIndustriesAdminCanary $kept)}
            elseif($writers.ContainsKey($case)){$untouched=$untouched -and [IO.File]::Exists((Join-Path $app 'setup\keep.txt'))}
            elseif($case -in 'file-symlink','file-hardlink','file-hardlink-unreadable','retry'){
                $untouched=$untouched -and ((Get-Acl -LiteralPath $canary).Sddl+'|'+(Get-Acl -LiteralPath (Join-Path $canary 'keep.txt')).Sddl) -ceq $canaryAcl
                if($case -eq 'file-hardlink-unreadable'){icacls.exe (Join-Path $canary 'keep.txt') /remove:d '*S-1-5-32-544' /Q|Out-Null;$untouched=$untouched -and $LASTEXITCODE -eq 0}
                $untouched=$untouched -and (Test-RooIndustriesAdminCanary $canary) -and [IO.File]::ReadAllText((Join-Path $canary 'keep.txt')) -ceq 'canary'
            }
            elseif($case -eq 'null-acl'){$untouched=$untouched -and (Get-Dacl $app) -eq 'D:NO_ACCESS_CONTROL'}
            elseif($case -eq 'child-writable'){$untouched=$untouched -and [IO.File]::Exists((Join-Path $app 'backend\scripts\keep.txt'))}
            elseif($inheritOnly.ContainsKey($case)){$untouched=$untouched -and @(Get-ChildItem -LiteralPath (Join-Path $caseRoot $inheritOnly[$case]) -Force).Count -eq 0}
            elseif(-not($case -in $owned -or $case -in $layout)){$untouched=$untouched -and -not(Test-Path -LiteralPath $app)}
            Check $untouched ($case+' install folder and anything it reaches stay as they were') $run
            $named='The app folder '+[regex]::Escape($app)+' passes through a link, could not be fully checked, or a standard Windows user owns it or can change it'
            $logged=[IO.File]::ReadAllText((Join-Path $OutDir ($run+'-inno.log')))
            if($case -eq 'unreadable-entry'){
                Check ($report -match ('(?m)^install-box='+$named) -and $report -match ('(?m)^uninstall-box='+$named) -and $logged -cmatch ('(?m)^\S+ \S+ +'+[regex]::Escape((Join-Path $app 'backend\bin\keep.txt'))+' could not be checked\r?$')) 'An app folder holding a file setup cannot read is refused by setup and uninstall as not fully checked, and the setup log names that file' $report
            }
            if($case -eq 'relaunch'){
                Check ($exit -eq $prepareRefusedExit -and @(($report -split '\r?\n') -like 'install-box=*').Count -eq 1 -and $report -match ('(?m)^install-box='+$named) -and $logged -match ('(?m)^\S+ \S+ +'+$named) -and $logged -cmatch ('(?m)^\S+ \S+ +APP_FOLDER_REFUSED '+[regex]::Escape($app)+'\r?$')) 'A refused update shows the refusal by name in a message box the silent switches do not hide, logs it by name with the APP_FOLDER_REFUSED reason code and exits with the refused exit code' $report
                Check (@(($report -split '\r?\n') -like 'uninstall-box=*').Count -eq 1 -and $report -match ('(?m)^uninstall-box='+$named)) 'The uninstall check in the same refused update shows the refusal by name in its own message box the silent switches do not hide' $report
                $running=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($app+'\',[StringComparison]::OrdinalIgnoreCase)}|ForEach-Object ExecutablePath)
                Check (-not $running.Count -and -not(Test-Path -LiteralPath (Join-Path $app 'app\started.txt'))) 'A refused update starts nothing from the app folder afterwards, the relaunch included' ($running -join '; ')
            }
            if($case -eq 'retry'){
                Remove-Item -LiteralPath $planted -Force
                $before=Get-TreeState $top
                $exit,$report=Start-ProofSetup ($run+'-again')
                Check ($exit -ne 0 -and $report -match ('(?m)^result='+$refusal) -and $report -match '(?m)^uninstall=0\r?$' -and (Get-TreeState $top) -ceq $before) ('Run again after the link is removed, setup checks the whole folder again and the standard-user-writable file further in still refuses, with nothing changed') $report
                icacls.exe (Join-Path $app 'backend\bin\keep.txt') /reset /Q|Out-Null
                if($LASTEXITCODE -ne 0){throw 'The fixture file could not be limited to administrators again'}
                $exit,$report=Start-ProofSetup ($run+'-fixed')
                Check ($exit -eq 0 -and $report -match '(?m)^result=\r?$' -and $report -match '(?m)^uninstall=1\r?$' -and [IO.File]::ReadAllText((Join-Path $app 'proof-payload.txt')) -ceq 'replacement payload') ('Once that file is limited to administrators too, the same folder installs') $report
            }
        }catch{$ran--;Check $false ($run+' case runs to the end') $_.Exception.Message}
    }
    'Cases run to the end: '+$ran+' of '+$runs.Count
    Check ($ran -eq $runs.Count) ('Every one of the '+$runs.Count+' cases runs to the end')
} finally {
    if('FolderFixture' -as [type]){[FolderFixture]::End()}
    if(-not $pingStopFailed){Remove-RooIndustriesFixtureLinks $work}
    if($pingStopFailed){
        Check $false 'The check removed its setup fixture trees' `
            'fixture removal skipped because a PING fixture did not stop'
    } elseif($admin){
        Remove-RooIndustriesFixtureLinks $admin
        if(Test-Path -LiteralPath $admin){
            try {Remove-Item -LiteralPath $admin -Recurse -Force -ErrorAction Stop}
            catch {
                Check $false 'The check removed its administrator setup fixture' ('remove error: '+$_.Exception.Message)
            }
        }
    }
    if($locked){[void](Open-LockedEntry)}
    if(-not $pingStopFailed -and $programFiles){Remove-RooIndustriesFixtureLinks $programFiles}
    if(-not $pingStopFailed -and $programFiles -and (Test-Path -LiteralPath $programFiles)){
        try {Remove-Item -LiteralPath $programFiles -Recurse -Force -ErrorAction Stop}
        catch {Check $false 'The check removed its program files fixture' ('remove error: '+$_.Exception.Message)}
    }
    $rows|ConvertTo-Json -Depth 6|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
    if(-not $pingStopFailed -and (Test-Path -LiteralPath $work)){
        try {Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Stop}
        catch {Check $false 'The check removed its temporary setup fixture' ('remove error: '+$_.Exception.Message)}
    }
}
Check (-not(Test-Path -LiteralPath $work) -and -not($admin -and (Test-Path -LiteralPath $admin)) -and -not($programFiles -and (Test-Path -LiteralPath $programFiles))) 'The compiled private installer, hive and app folder fixtures are removed'
$rows|ConvertTo-Json -Depth 6|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
if(@($rows|Where-Object {-not $_.passed}).Count){exit 1}
