param([string]$OutDir=(Join-Path $PWD 'artifacts\loadtimes-exit-proof'))
$ErrorActionPreference='Stop'
$Source=(Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
[IO.Directory]::CreateDirectory($OutDir)|Out-Null
$failures=0
function Line([string]$Text){Write-Host $Text;Add-Content -LiteralPath (Join-Path $OutDir 'proof.log') -Value $Text}
function Check([bool]$Ok,[string]$Name){if($Ok){Line ('PASS '+$Name)}else{$script:failures++;Line ('FAIL '+$Name)}}
. (Join-Path $Source 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
Add-Type -TypeDefinition @'
using System; using System.ComponentModel; using System.Runtime.InteropServices; using System.Security.AccessControl;
public static class ProofQueryDeny {
  [DllImport("kernel32.dll",SetLastError=true)] static extern IntPtr OpenProcess(uint a,bool i,int p);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool SetKernelObjectSecurity(IntPtr h,int info,byte[] sd);
  public static void Deny(int pid){RawSecurityDescriptor sd=new RawSecurityDescriptor("D:(D;;0x1410;;;WD)(A;;0x1FFFFF;;;WD)");byte[] b=new byte[sd.BinaryLength];sd.GetBinaryForm(b,0);IntPtr h=OpenProcess(0x40000,false,pid);if(h==IntPtr.Zero)throw new Win32Exception();try{if(!SetKernelObjectSecurity(h,4,b))throw new Win32Exception();}finally{CloseHandle(h);}}
}
'@
function Get-DebugState{@(@(& whoami.exe /priv /fo csv|ConvertFrom-Csv|Where-Object {$_.'Privilege Name' -ceq 'SeDebugPrivilege'}|ForEach-Object {$_.State})+@('absent'))[0]}
$privilegeSource=@'
using System; using System.ComponentModel; using System.Runtime.InteropServices;
public static class ProofPrivilege {
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool OpenProcessToken(IntPtr p,uint a,out IntPtr t);
  [DllImport("advapi32.dll",SetLastError=true,CharSet=CharSet.Unicode)] static extern bool LookupPrivilegeValue(string s,string n,out long l);
  [StructLayout(LayoutKind.Sequential,Pack=4)] struct Privileges{public int Count;public long Luid;public int Attributes;}
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool AdjustTokenPrivileges(IntPtr t,bool d,ref Privileges n,int l,IntPtr p,IntPtr r);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  public static void Set(string name,int a){IntPtr t;if(!OpenProcessToken(GetCurrentProcess(),0x28,out t))throw new Win32Exception();try{Privileges p=new Privileges();p.Count=1;p.Attributes=a;if(!LookupPrivilegeValue(null,name,out p.Luid))throw new Win32Exception();if(!AdjustTokenPrivileges(t,false,ref p,0,IntPtr.Zero,IntPtr.Zero)||Marshal.GetLastWin32Error()!=0)throw new Win32Exception();}finally{CloseHandle(t);}}
}
'@
Add-Type -TypeDefinition $privilegeSource
$privilegeFile=Join-Path $OutDir 'ProofPrivilege.cs';[IO.File]::WriteAllText($privilegeFile,$privilegeSource)
$launcher=Join-Path $OutDir 'with-debug-privilege-state.ps1'
@'
param([string]$Source,[string]$Wrapper,[int]$Privilege)
Add-Type -TypeDefinition ([IO.File]::ReadAllText($Source))
[ProofPrivilege]::Set('SeDebugPrivilege',$Privilege)
'LAUNCHER SeDebugPrivilege after setting attributes '+$Privilege+': '+$(@(& whoami.exe /priv /fo csv|ConvertFrom-Csv|Where-Object {$_.'Privilege Name' -ceq 'SeDebugPrivilege'}|ForEach-Object {$_.State})+@('absent'))[0]
& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Wrapper @args
exit $LASTEXITCODE
'@|Set-Content -LiteralPath $launcher
function Start-SystemDismHost([string]$Folder){
    [IO.Directory]::CreateDirectory($Folder)|Out-Null
    $path=Join-Path $Folder 'DismHost.exe'
    Copy-Item -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -Destination $path
    $name='RooIndustriesProofSystemDismHost-'+[Guid]::NewGuid().ToString('N')
    Assert-OwnedTaskAbsent $name
    $script:systemFixture=[pscustomobject]@{path=$path;receipt=$null;process=$null}
    $script:systemFixture.receipt=Register-OwnedProbeTask $name $path '-n 600 127.0.0.1' $Folder 'SYSTEM' 15 5
    Start-ScheduledTask -TaskName $name
    for($i=0;$i -lt 60 -and -not $script:systemFixture.process;$i++){Start-Sleep -Milliseconds 500;$script:systemFixture.process=@(Get-CimInstance Win32_Process -Filter "Name='DismHost.exe'"|Where-Object {$_.ExecutablePath -eq $path -or ($_.CommandLine -and $_.CommandLine.Contains($path))})[0]}
    if(-not $script:systemFixture.process){throw 'The SYSTEM DismHost fixture did not start'}
    $owner=Invoke-CimMethod -InputObject $script:systemFixture.process -MethodName GetOwner
    $read=try{[string](Get-Process -Id $script:systemFixture.process.ProcessId).Path}catch{'error '+$_.Exception.Message}
    Line ('LINE SYSTEM DismHost '+$script:systemFixture.process.ProcessId+' at '+$path+' owner '+$owner.Domain+'\'+$owner.User+' path read from this session: "'+$read+'"')
    Check ($owner.User -ceq 'SYSTEM') ('SYSTEM DismHost fixture at '+$Folder+' runs as SYSTEM')
    $script:systemFixture.process.ProcessId
}
function Stop-SystemDismHost{
    $fixture=$script:systemFixture;$script:systemFixture=$null
    if(-not $fixture){return}
    Remove-OwnedTask $fixture.receipt
    if($fixture.process){
        for($i=0;$i -lt 60 -and (Get-Process -Id $fixture.process.ProcessId -ErrorAction SilentlyContinue);$i++){Start-Sleep -Milliseconds 500}
        if(@(Get-CimInstance Win32_Process -Filter ('ProcessId='+$fixture.process.ProcessId)|Where-Object {$_.CommandLine -and $_.CommandLine.Contains($fixture.path)}).Count){Stop-Process -Id $fixture.process.ProcessId -Force}
    }
    Remove-Item -LiteralPath $fixture.path -Force
}
$systemFixture=$null
$outside=Join-Path ([Environment]::GetEnvironmentVariable('SystemRoot')) ('Temp\roo-industries-proof-'+[Guid]::NewGuid().ToString('N'))
$appDir='C:\Program Files\Roo Industries\Optimization Suite'
$exe=Join-Path $appDir 'app\RooIndustries.OptimizationSuite.App.exe'
$copy=Join-Path $OutDir 'LoadTimes'
$probe=Join-Path $env:TEMP 'RooIndustriesLoadTimesProbe.exe'
$fixture=@'
param([string]$OutDir,[string]$Exe)
$rows=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixture-rows.txt')
[IO.File]::WriteAllLines((Join-Path $OutDir '__LOG__'),[string[]]$rows)
if(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'fixture-csv.txt')){Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixture-csv.txt') -Destination (Join-Path $OutDir 'loadtimes.csv')}
if(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'fixture-remove-app.txt')){Remove-Item -LiteralPath '__APP__' -Force}
'x'|Set-Content (Join-Path $OutDir '__DONE__')
exit 0
'@
try {
    if(Test-Path -LiteralPath $appDir){throw 'Proof install folder already exists'}
    [IO.Directory]::CreateDirectory((Split-Path $exe -Parent))|Out-Null
    Copy-Item -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -Destination $exe
    Add-Type -OutputType ConsoleApplication -OutputAssembly (Join-Path $appDir 'unins000.exe') -TypeDefinition @'
using System; using System.IO;
public static class FixtureUninstaller { public static int Main(string[] a) { string dir = AppDomain.CurrentDomain.BaseDirectory; if (File.ReadAllText(Path.Combine(dir, "fixture-uninstall.txt")).Trim() == "clean") { File.Delete(Path.Combine(dir, @"app\RooIndustries.OptimizationSuite.App.exe")); return 0; } return 1; } }
'@
    Copy-Item -LiteralPath (Join-Path $Source 'tools\validation\LoadTimes') -Destination $copy -Recurse
    $fixture.Replace('__APP__',$exe).Replace('__LOG__','sign-in-hold.log').Replace('__DONE__','sign-in-hold.done')|Set-Content -LiteralPath (Join-Path $copy 'Test-SignInHold.ps1')
    $fixture.Replace('__APP__',$exe).Replace('__LOG__','loadtimes.log').Replace('__DONE__','measure.done')|Set-Content -LiteralPath (Join-Path $copy 'Measure-AppLoadTimes.ps1')
    Line ('LINE interactive session '+@(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'"|Where-Object {$_.SessionId -ge 1}).Count)
    $wrapper=Join-Path $copy 'Invoke-LoadTimes.ps1'
    $cases=@(
        @{label='clean';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the clean row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$false},
        @{label='pass-row-says-fails-and-error';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the check that fails on an error is quiet','12:00:00.500Z PASS error text stays readable','12:00:01.000Z RESULT failures=0 skipped=0');fail=$false},
        @{label='fail-row';scenario='sign-in-hold';rows=@('12:00:00.000Z FAIL the failing row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$true},
        @{label='indented-fail-row';scenario='sign-in-hold';rows=@('   12:00:00.000Z FAIL the indented row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$true},
        @{label='fail-row-without-timestamp';scenario='sign-in-hold';rows=@('FAIL the row without a time','12:00:01.000Z RESULT failures=0 skipped=0');fail=$true},
        @{label='scenario-cleanup-needed';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:00.500Z CLEANUP NEEDED: remove the fixture: refused','12:00:01.000Z RESULT failures=0 skipped=0');fail=$true},
        @{label='wrapper-cleanup-needed';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$true;leftover=$true},
        @{label='result-failures-1';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:01.000Z RESULT failures=1 skipped=0');fail=$true},
        @{label='result-missing';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row');fail=$true},
        @{label='loadtimes-clean';scenario='loadtimes';rows=@('12:00:00.000Z start','12:00:01.000Z done');csv=@('tour,page,visit,complete_ms,usable_ms,note','tour1,Home,first,812,640,');fail=$false},
        @{label='loadtimes-timeout-row';scenario='loadtimes';rows=@('12:00:00.000Z start','12:00:01.000Z done');csv=@('tour,page,visit,complete_ms,usable_ms,note','tour1,Home,first,812,640,','tour1,Games,first,,,timeout after 30000 ms');fail=$true},
        @{label='loadtimes-empty-complete';scenario='loadtimes';rows=@('12:00:00.000Z start','12:00:01.000Z done');csv=@('tour,page,visit,complete_ms,usable_ms,note','tour1,Home,first,812,640,','tour1,Tools,first,,512,');fail=$true},
        @{label='loadtimes-missing-csv';scenario='loadtimes';rows=@('12:00:00.000Z start','12:00:01.000Z done');fail=$true},
        @{label='uninstall-clean';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$false;uninstall='clean'},
        @{label='uninstall-fails';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$true;uninstall='fail'},
        @{label='loadtimes-error-row';scenario='loadtimes';rows=@('12:00:00.000Z start','12:00:00.500Z ERROR Home first :: timed out','12:00:01.000Z done');csv=@('tour,page,visit,complete_ms,usable_ms,note','tour1,Home,first,812,640,');fail=$true},
        @{label='uninstall-not-installed';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$false;uninstall='clean';missing=$true;removeApp=$true},
        @{label='uninstall-app-left';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$true;uninstall='clean';missing=$true},
        @{label='system-dismhost-outside';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$false;system=$outside},
        @{label='system-dismhost-inside';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$true;system=$appDir},
        @{label='refused-image';scenario='sign-in-hold';rows=@('12:00:00.000Z PASS the row','12:00:01.000Z RESULT failures=0 skipped=0');fail=$true;privilege=4;refusedImage=$true}
    )
    foreach($case in $cases){
        [IO.File]::WriteAllLines((Join-Path $copy 'fixture-rows.txt'),[string[]]$case.rows)
        if($case.leftover){[IO.File]::WriteAllText($probe,'x')}
        if(-not (Test-Path -LiteralPath $exe)){Copy-Item -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -Destination $exe}
        [IO.File]::WriteAllText((Join-Path $appDir 'fixture-uninstall.txt'),[string]$case.uninstall)
        if($case.csv){[IO.File]::WriteAllLines((Join-Path $copy 'fixture-csv.txt'),[string[]]$case.csv)}elseif(Test-Path -LiteralPath (Join-Path $copy 'fixture-csv.txt')){Remove-Item -LiteralPath (Join-Path $copy 'fixture-csv.txt') -Force}
        if($case.removeApp){[IO.File]::WriteAllText((Join-Path $copy 'fixture-remove-app.txt'),'x')}
        $systemId=$null;$denied=$null;$hostLeft=$null;$deniedDir=Join-Path $OutDir ('denied-'+[Guid]::NewGuid().ToString('N'));$hostPath=Join-Path $appDir 'Optimizer.Host.exe'
        try{
            if($case.system){$systemId=Start-SystemDismHost $case.system}
            if($case.refusedImage){
                [IO.Directory]::CreateDirectory($deniedDir)|Out-Null
                Copy-Item -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -Destination (Join-Path $deniedDir 'DismHost.exe')
                $denied=Start-Process -FilePath (Join-Path $deniedDir 'DismHost.exe') -ArgumentList '-n 600 127.0.0.1' -PassThru -WindowStyle Hidden
                [ProofQueryDeny]::Deny($denied.Id)
                Copy-Item -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -Destination $hostPath
                $hostLeft=Start-Process -FilePath $hostPath -ArgumentList '-n 600 127.0.0.1' -PassThru -WindowStyle Hidden
            }
            if($case.missing){Move-Item -LiteralPath (Join-Path $appDir 'unins000.exe') -Destination (Join-Path $appDir 'fixture-uninstaller.bak')}
            $p=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$launcher+'" -Source "'+$privilegeFile+'" -Wrapper "'+$wrapper+'" -Privilege '+[int]$case.privilege+' -Label '+$case.label+' -Scenario '+$case.scenario+' -OutRoot "'+(Join-Path $OutDir 'runs')+'" -Minutes 3'+$(if($case.uninstall){' -Uninstall'}else{''})) -RedirectStandardOutput (Join-Path $OutDir ($case.label+'.out.txt')) -RedirectStandardError (Join-Path $OutDir ($case.label+'.err.txt')) -Wait -PassThru -WindowStyle Hidden
        }finally{
            if($case.leftover -and (Test-Path -LiteralPath $probe)){Remove-Item -LiteralPath $probe -Force}
            if(Test-Path -LiteralPath (Join-Path $copy 'fixture-remove-app.txt')){Remove-Item -LiteralPath (Join-Path $copy 'fixture-remove-app.txt') -Force}
            if($case.missing -and (Test-Path -LiteralPath (Join-Path $appDir 'fixture-uninstaller.bak'))){Move-Item -LiteralPath (Join-Path $appDir 'fixture-uninstaller.bak') -Destination (Join-Path $appDir 'unins000.exe')}
            Stop-SystemDismHost
            foreach($left in $denied,$hostLeft){if($left){try{if(-not $left.HasExited){$left.Kill();$left.WaitForExit()}}catch{Stop-Process -Id $left.Id -Force}}}
            if(Test-Path -LiteralPath $deniedDir){Remove-Item -LiteralPath $deniedDir -Recurse -Force}
            if($case.refusedImage -and (Test-Path -LiteralPath $hostPath)){Remove-Item -LiteralPath $hostPath -Force}
        }
        $console=@(Get-Content -LiteralPath (Join-Path $OutDir ($case.label+'.out.txt')))+@(Get-Content -LiteralPath (Join-Path $OutDir ($case.label+'.err.txt')))
        @($console -match '^LAUNCHER ')|ForEach-Object {Line ('LINE '+$case.label+' '+$_)}
        Line ('LINE '+$case.label+' exit='+$p.ExitCode+' done='+@($console -match 'RESULT done=True').Count)
        if($case.uninstall){@($console -match 'uninstall')|ForEach-Object {Line ('LINE '+$case.label+' '+$_)}}
        Check (@($console -match 'RESULT done=True').Count -eq 1 -and $(if($case.fail){$p.ExitCode -ne 0}else{$p.ExitCode -eq 0})) ($case.label+' direct run exits '+$(if($case.fail){'non-zero'}else{'0'}))
        if($case.missing -and -not $case.removeApp){Check (@($console -match 'RESULT CLEANUP NEEDED: uninstall the test build ended with not installed remaining=True').Count -eq 1) 'uninstall-app-left: the app exe left with no uninstaller is a cleanup, not a clean uninstall'}
        elseif($case.missing){Check (@($console -match 'RESULT uninstall not installed').Count -eq 1 -and -not @($console -match 'CLEANUP NEEDED').Count) 'uninstall-not-installed: nothing installed counts as a clean uninstall'}
        if($case.refusedImage){
            $deniedRows=@($console|Where-Object {$_.Contains('retained installed process '+$denied.Id+' ')});$hostRows=@($console|Where-Object {$_.Contains('retained installed process '+$hostLeft.Id+' ')})
            $deniedRows+$hostRows+@($console -match 'debug privilege')|ForEach-Object {Line ('LINE '+$case.label+' '+$_)}
            Check ($deniedRows.Count -ge 1 -and -not @($deniedRows|Where-Object {-not $_.Contains('CLEANUP NEEDED: retained installed process '+$denied.Id+' DismHost with an unreadable image (')}).Count) 'refused-image: the running DismHost whose image read is refused gets its own row with its name and PID'
            Check ($hostRows.Count -ge 1 -and -not @($hostRows|Where-Object {-not $_.Contains('CLEANUP NEEDED: retained installed process '+$hostLeft.Id+' Optimizer.Host.exe started ')}).Count) 'refused-image: the next leftover is still reported by name (Optimizer.Host.exe)'
        }
        if($systemId){
            $flagged=@($console|Where-Object {$_.Contains('retained installed process '+$systemId+' ')})
            $flagged|ForEach-Object {Line ('LINE '+$case.label+' '+$_)}
            if($case.system -ceq $appDir){Check ($flagged.Count -ge 1 -and -not @($flagged|Where-Object {-not $_.Contains('CLEANUP NEEDED: retained installed process '+$systemId+' DismHost.exe started ')}).Count) 'system-dismhost-inside: the SYSTEM DismHost inside the install folder is reported with its path'}
            else{Check ($flagged.Count -eq 0) 'system-dismhost-outside: the SYSTEM DismHost outside the install folder is not flagged'}
        }
    }
    [IO.File]::WriteAllLines((Join-Path $copy 'fixture-rows.txt'),[string[]]@('12:00:00.000Z FAIL the failing row','12:00:01.000Z RESULT failures=0 skipped=0'))
    $caller=Join-Path $OutDir 'in-process-caller.ps1'
    @'
param([string]$Wrapper,[string]$Root)
$ErrorActionPreference='Continue';$caught=$false;$console=@()
try{$console=@(& $Wrapper -Label in-process -Scenario sign-in-hold -OutRoot $Root -Minutes 3 2>&1|ForEach-Object {[string]$_})}catch{$caught=$true}
$ErrorActionPreference='Stop'
'CALLER continued caught='+$caught+' last='+$LASTEXITCODE+' done='+@($console -match 'RESULT done=True').Count
'@|Set-Content -LiteralPath $caller
    $text=@(& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $caller -Wrapper $wrapper -Root (Join-Path $OutDir 'runs') 2>&1|ForEach-Object {[string]$_})
    $last=@($text -match '^CALLER ')|Select-Object -Last 1
    Line ('LINE in-process '+$last+' exit='+$LASTEXITCODE)
    Check ($last -ceq 'CALLER continued caught=False last=1 done=1' -and $LASTEXITCODE -eq 0) 'in-process caller keeps running, catches nothing and sees exit 1 over a failing row'
} finally {
    Stop-SystemDismHost
    if(Test-Path -LiteralPath $outside){Remove-Item -LiteralPath $outside -Recurse -Force}
    if(Test-Path -LiteralPath (Split-Path $appDir -Parent)){Remove-Item -LiteralPath (Split-Path $appDir -Parent) -Recurse -Force}
}

$report=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'tools\validation\LoadTimes\Invoke-LoadTimes.ps1'),[ref]$null,[ref]$null).Find({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -ceq 'Report-UnownedLoadTimesResources'},$true)
. ([scriptblock]::Create($report.Extent.Text))
$appDir=Join-Path $OutDir 'lookup\Roo Industries\Optimization Suite'
$script:HandoffContext=$null;$script:ChildCompleted=$false;$script:PersistentResources=$null;$Scenario='permissions'
$probeDirectory=Join-Path $OutDir 'lookup\probe';$ifeoProbe='HKLM:\SOFTWARE\RooIndustriesLookupProofAbsent-'+[Guid]::NewGuid().ToString('N');$ruleTasksBefore=@();$sessionTasksBefore=@()
[IO.Directory]::CreateDirectory($probeDirectory)|Out-Null
$started=@();$refused=$null
try {
    foreach($image in 'backend\bin\optimizer\Optimizer.Host.exe','DismHost.exe'){
        $path=Join-Path $appDir $image;[IO.Directory]::CreateDirectory((Split-Path $path -Parent))|Out-Null
        Copy-Item -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -Destination $path
        $started+=Start-Process -FilePath $path -ArgumentList '-n 300 127.0.0.1' -PassThru -WindowStyle Hidden
    }
    $script:lookups=0;$script:faulted=$null
    function Get-CimInstance {
        $script:lookups++
        if($script:lookups -eq 1){$script:faulted=[string]($args[-1]);throw 'proof lookup fault'}
        CimCmdlets\Get-CimInstance @args
    }
    $lines=@(try{Report-UnownedLoadTimesResources}catch{'RESULT CLEANUP NEEDED: report resources retained for their owner failed: '+$_.Exception.Message})
    Remove-Item Function:\Get-CimInstance
    $refusedPath=Join-Path $appDir 'DismHost.exe.refused.exe'
    Copy-Item -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -Destination $refusedPath
    $refused=Start-Process -FilePath $refusedPath -ArgumentList '-n 300 127.0.0.1' -PassThru -WindowStyle Hidden
    [ProofQueryDeny]::Deny($refused.Id)
    $gone=Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n 1 127.0.0.1' -PassThru -WindowStyle Hidden;$gone.WaitForExit()
    foreach($state in 'disabled','removed'){
        if($state -ceq 'disabled'){
            [ProofPrivilege]::Set('SeDebugPrivilege',2);$before=Get-DebugState
            $null=@(try{Report-UnownedLoadTimesResources}catch{$_.Exception.Message})
            $after=Get-DebugState;Line ('LINE privilege on: before='+$before+' after='+$after)
            Check ($before -ceq 'Enabled' -and $after -ceq 'Enabled') 'privilege on before the in-process check is still on after it'
            [ProofPrivilege]::Set('SeDebugPrivilege',0);$before=Get-DebugState
            $null=@(try{Report-UnownedLoadTimesResources}catch{$_.Exception.Message})
            $after=Get-DebugState;Line ('LINE privilege off: before='+$before+' after='+$after)
            Check ($before -ceq 'Disabled' -and $after -ceq 'Disabled') 'privilege held but off before the in-process check is off again after it'
        }else{[ProofPrivilege]::Set('SeDebugPrivilege',4);Line ('LINE privilege removed: '+(Get-DebugState))}
        foreach($fault in $(if($state -ceq 'disabled'){'refused'}else{'refused','exited'})){
            $second=$started[1]
            $stand=if($fault -ceq 'refused'){$refused}else{[pscustomobject]@{Id=$gone.Id;ProcessName='DismHost'}}
            $script:mockProcesses=@($stand,$second)
            function Get-Process {param([string[]]$Name,[int]$Id=-1,$ErrorAction) if($Id -ge 0){Microsoft.PowerShell.Management\Get-Process -Id $Id -ErrorAction SilentlyContinue}else{$script:mockProcesses}}
            $faultLines=@(try{Report-UnownedLoadTimesResources}catch{'RESULT CLEANUP NEEDED: report resources retained for their owner failed: '+$_.Exception.Message})
            Remove-Item Function:\Get-Process
            $faultLines|ForEach-Object {Line ('LINE path '+$fault+' '+$_)}
            $secondImage=$second.Path.Substring($appDir.Length+1)
            $standLines=@($faultLines|Where-Object {$_.StartsWith('RESULT CLEANUP NEEDED: retained installed process '+$stand.Id+' ')})
            if($fault -ceq 'refused' -and $state -ceq 'disabled'){Check ($standLines.Count -eq 1 -and $standLines[0].StartsWith('RESULT CLEANUP NEEDED: retained installed process '+$refused.Id+' DismHost.exe.refused.exe started ')) 'path refused, privilege held but disabled: the check enables it and reads the deny-DACL process by path'}
            elseif($fault -ceq 'refused'){Check (@($faultLines -match '^RESULT the debug privilege could not be enabled for the process image reads: ').Count -eq 1) 'path refused, privilege removed: one row says the privilege could not be enabled'; Check ($standLines.Count -eq 1 -and $standLines[0].StartsWith('RESULT CLEANUP NEEDED: retained installed process '+$refused.Id+' '+$refused.ProcessName+' with an unreadable image (') -and $standLines[0].Contains('denied')) 'path refused: the running process whose image read is refused gets its own row with its name, PID and error'}
            else{Check ($standLines.Count -eq 0) 'path exited: the process that exited before its image read is not reported'}
            Check (@($faultLines|Where-Object {$_.StartsWith('RESULT CLEANUP NEEDED: retained installed process '+$second.Id+' '+$secondImage+' started ')}).Count -eq 1) ('path '+$fault+': the second leftover is still reported by name ('+$secondImage+')')
        }
    }
    $lines|ForEach-Object {Line ('LINE lookup '+$_)}
    $faultedId=[int]($script:faulted -replace '^ProcessId=','')
    $faultedImage=@($started|Where-Object {$_.Id -eq $faultedId})[0].Path.Substring($appDir.Length+1)
    $other=@($started|Where-Object {$_.Id -ne $faultedId})[0]
    $otherImage=$other.Path.Substring($appDir.Length+1)
    $faultedLine=@($lines|Where-Object {$_.StartsWith('RESULT CLEANUP NEEDED: retained installed process '+$faultedId+' '+$faultedImage+' ')})
    $otherLine=@($lines|Where-Object {$_.StartsWith('RESULT CLEANUP NEEDED: retained installed process '+$other.Id+' '+$otherImage+' started ') -and $_.Contains(' command line ')})
    Check ($faultedLine.Count -eq 1 -and -not $faultedLine[0].Contains(' command line ') -and $faultedLine[0].Contains('proof lookup fault')) ('the process whose lookup failed is still reported by PID and image ('+$faultedImage+') with its error and no lookup details')
    Check ($otherLine.Count -eq 1) ('the other process is still reported with its details ('+$otherImage+')')
} finally {
    if($refused){try{if(-not $refused.HasExited){$refused.Kill();$refused.WaitForExit()}}catch{Stop-Process -Id $refused.Id -Force}}
    foreach($p in $started){if(-not $p.HasExited){$p.Kill();$p.WaitForExit()}}
}
Line ('RESULT failures='+$failures)
exit $failures
