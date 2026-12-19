param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir)
$ErrorActionPreference='Stop'
New-Item -ItemType Directory -Path $OutDir|Out-Null
. (Join-Path $Source 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
Add-Type -Path (Join-Path $Source 'tools\validation\ProcessOutput\RooIndustriesProcessFixture.cs')
$stopSource=Join-Path $Source 'backend\native\ProcessOutput\RooIndustriesProcessStop.cs'
if(Test-Path -LiteralPath $stopSource){Add-Type -Path $stopSource,(Join-Path $Source 'tools\validation\ProcessOutput\RooIndustriesProcessStopHooks.cs')}
. (Join-Path $Source 'tools\validation\ProcessOutput\ProcessStopTest.Common.ps1')
. (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')
function Win32([object]$Thrown,[int]$Code){$Thrown -is [ComponentModel.Win32Exception] -and $Thrown.NativeErrorCode -eq $Code}
$checks=[Collections.Generic.List[object]]::new()
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){$checks.Add(@{passed=$Passed;check=$Name;detail=$Detail});$(if($Passed){'PASS '}else{'FAIL '})+$Name}
$actor=Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') -ArgumentList '/d','/c','ping -n 3 127.0.0.1 >nul' -PassThru -WindowStyle Hidden
$owned=New-OwnedProcess $actor
$script:exitedSnapshot=[Diagnostics.Process]::GetProcessById($actor.Id)
try {
    $actor.WaitForExit()
    $exited=$script:exitedSnapshot.HasExited
    function Get-Process {param([int]$Id,[object]$ErrorAction) if($Id -ne $script:exitedSnapshot.Id){throw 'Unexpected forced enumeration PID'};$script:exitedSnapshot}
    $errorText=''
    try {Stop-OwnedProcessIdentity $owned.Identity}catch{$errorText=$_.Exception.Message}
    Check ($errorText -eq '' -and $exited -and $actor.HasExited) 'A native actor exiting after PID enumeration is skipped without a null-handle cleanup failure' $errorText
} finally {Remove-Item -LiteralPath Function:\Get-Process;$script:exitedSnapshot.Dispose();if(-not $actor.HasExited){$actor.Kill()};$actor.Dispose()}
$actor=Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
$owned=New-OwnedProcess $actor
try {
    foreach($kind in @('creation','image','zero','unparseable','missing')){
        $identity=[pscustomobject]@{pid=$owned.Identity.pid;creationTimeFileTimeUtc=$owned.Identity.creationTimeFileTimeUtc;imagePath=$owned.Identity.imagePath}
        switch($kind){
            'creation' {$identity.creationTimeFileTimeUtc=([long]$identity.creationTimeFileTimeUtc+1).ToString()}
            'image' {$identity.imagePath=Join-Path ([Environment]::SystemDirectory) 'cmd.exe'}
            'zero' {$identity.creationTimeFileTimeUtc='0'}
            'unparseable' {$identity.creationTimeFileTimeUtc='not a time'}
            'missing' {$identity.creationTimeFileTimeUtc=$null}
        }
        $thrown=$null;try{Stop-OwnedProcessIdentity $identity}catch{$thrown=$_.Exception}
        switch($kind){
            'creation' {Check ($null -eq $thrown -and -not$actor.HasExited) 'A present native actor with a different start time is left running and counts as gone' $thrown.Message}
            'image' {Check ($null -eq $thrown -and -not$actor.HasExited) 'A present native actor with its start time but a different image is left running and counts as gone' $thrown.Message}
            default {Check ($null -ne $thrown -and -not$actor.HasExited) ('A present native actor saved with a '+$kind+' start time is left running and reported') $thrown.Message}
        }
    }
    $errorText='';try{Stop-OwnedProcessIdentity $owned.Identity}catch{$errorText=$_.Exception.Message}
    Check ($errorText -eq '' -and $actor.WaitForExit(5000)) 'Only the exact started native identity is stopped' $errorText
    $errorText='';try{Stop-OwnedProcessIdentity $owned.Identity}catch{$errorText=$_.Exception.Message}
    Check ($errorText -eq '') 'An absent native PID is skipped' $errorText
} finally {if(-not $actor.HasExited){$actor.Kill()};$actor.Dispose()}
$ping=Join-Path ([Environment]::SystemDirectory) 'PING.EXE'
foreach($order in 'before stop','at open','at kill'){
    $actor=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
    $owned=New-OwnedProcess $actor
    try {
        if($order -eq 'before stop'){End-Target $actor.Id}
        Set-StopHooks $(if($order -eq 'at open'){$actor.Id}else{0}) $(if($order -eq 'at kill'){$actor.Id}else{0}) 0
        $errorText=''
        try {Stop-OwnedProcess $owned}catch{$errorText=$_.Exception.Message}
        Check ($errorText -eq '' -and $actor.HasExited) ('A native actor that ends by itself '+$order+' counts as stopped') $errorText
    } finally {Set-StopHooks 0 0 0;if(-not $actor.HasExited){$actor.Kill()};$actor.Dispose()}
}
$actor=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
$owned=New-OwnedProcess $actor
$debug=$null
try {
    [RooIndustriesProcessFixture]::Allow($owned.handle,0x101000)
    $debug=[RooIndustriesProcessFixture]::SetDebug($false)
    $thrown=$null
    try {Stop-OwnedProcess $owned}catch{$thrown=$_.Exception}
    [RooIndustriesProcessFixture]::RestoreDebug($debug);$debug=$null
    Check ((Win32 $thrown 5) -and -not $actor.HasExited) 'A running native actor that cannot be ended is still a failure with its Windows error' $thrown.Message
} finally {if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug)};if(-not $actor.HasExited){$actor.Kill()};$actor.Dispose()}
function Get-Helper([string]$File,[string]$Name){
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source $File),[ref]$null,[ref]$null)
    $found=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name},$true)
    [scriptblock]::Create($found.Extent.Text)
}
. (Get-Helper 'tools\validation\LoadTimes\LauncherChecks.Common.ps1' 'Process-Row')
. (Get-Helper 'tools\validation\LoadTimes\LauncherChecks.Common.ps1' 'Stop-ProcessRow')
. (Get-Helper 'tools\validation\Governor\Test-GovernorSetupFallbacks.ps1' 'Stop-FixtureRow')
. (Get-Helper 'tools\validation\SetupMigration\Test-SetupMigration.ps1' 'StopIdentity')
. (Get-Helper 'backend\scripts\Validation.Common.ps1' 'Wait-RooIndustriesValidationProcess')
. (Get-Helper 'backend\scripts\Validation.Common.ps1' 'Stop-RooIndustriesValidationProcess')
foreach($helper in 'Stop-ProcessRow','Stop-FixtureRow','StopIdentity'){
    foreach($order in 'gone','at open','ends at kill','different process','refused','not confirmed'){
        $actor=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
        [void]$actor.get_Handle()
        Wait-Loaded $actor
        $row=Get-CimInstance Win32_Process -Filter ('ProcessId='+$actor.Id)
        $started=$actor.get_StartTime().ToUniversalTime().ToFileTimeUtc().ToString()
        $identity=[pscustomobject]@{processId=$actor.Id;created=$started;executable=$actor.get_MainModule().get_FileName()}
        $snapshot=[Diagnostics.Process]::GetProcessById($actor.Id)
        $stranger=$null;$debug=$null;$thrown=$null
        switch($order){
            'gone' {$actor.Kill();[void]$actor.WaitForExit(15000);$actor.Dispose();Wait-Gone $row.ProcessId}
            'at open' {Set-StopHooks $actor.Id 0 0}
            'ends at kill' {$snapshot=Add-EndAtKill $snapshot;Set-StopHooks 0 $actor.Id 0}
            'different process' {
                $stranger=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
                $snapshot.Dispose();$snapshot=[Diagnostics.Process]::GetProcessById($stranger.Id)
                $actor.Kill();[void]$actor.WaitForExit(15000)
                $row=[pscustomobject]@{ProcessId=$stranger.Id;CreationDate=$row.CreationDate;ExecutablePath=$row.ExecutablePath;CommandLine=$row.CommandLine}
                $identity.processId=$stranger.Id
            }
            'refused' {[RooIndustriesProcessFixture]::Allow($actor.get_Handle(),0);$debug=[RooIndustriesProcessFixture]::SetDebug($false)}
            'not confirmed' {$snapshot=Add-NeverExits $snapshot;Set-StopHooks 0 0 $actor.Id}
        }
        function Get-Process {param([int]$Id,[object]$ErrorAction) if($order -eq 'at open'){End-Target $Id};$snapshot}
        try {if($helper -eq 'StopIdentity'){StopIdentity $identity}else{& $helper $row}}
        catch {$thrown=$_.Exception}
        finally {
            Remove-Item -LiteralPath Function:\Get-Process
            Set-StopHooks 0 0 0
            if($null -ne $debug){[RooIndustriesProcessFixture]::RestoreDebug($debug)}
            $snapshot.Dispose()
        }
        $alive=$order -ne 'gone' -and -not $actor.HasExited
        $label=$helper+' ('+$order+')'
        switch($order){
            'refused' {Check ((Win32 $thrown 5) -and $alive) ($label+' keeps the Windows error of a process it cannot end') $thrown.Message}
            'different process' {Check ($null -eq $thrown -and -not $stranger.HasExited) ($label+' leaves a different process holding the ID running') $thrown.Message}
            'not confirmed' {Check ($null -ne $thrown) ($label+' does not count a process whose exit is not confirmed as stopped') $thrown.Message}
            default {Check ($null -eq $thrown -and -not $alive) ($label+' counts a process that ends by itself as stopped') $thrown.Message}
        }
        if($order -ne 'gone'){if(-not $actor.HasExited){$actor.Kill()};$actor.Dispose()}
        if($stranger){if(-not $stranger.HasExited){$stranger.Kill()};$stranger.Dispose()}
    }
}
$actor=Start-Process -FilePath $ping -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden
[void]$actor.get_Handle()
$errorText=''
try {Stop-RooIndustriesValidationProcess (Add-EndAtKill $actor)}catch{$errorText=$_.Exception.Message}
Check ($errorText -eq '' -and $actor.HasExited) 'A validation process that ends by itself just before it is ended counts as stopped' $errorText
$actor.Dispose()
$flat=Join-Path $OutDir 'flat frame'
New-Item -ItemType Directory -Path $flat|Out-Null
Copy-Item -LiteralPath (Join-Path $Source 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1') -Destination (Join-Path $flat 'ownership.ps1')
Copy-Item -LiteralPath (Join-Path $Source 'backend\native\ProcessOutput\RooIndustriesProcessStop.cs') -Destination $flat -ErrorAction SilentlyContinue
Copy-Item -LiteralPath (Join-Path $Source 'backend\native\Storage\RooIndustriesPublication.cs') -Destination $flat
Copy-Item -LiteralPath (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1') -Destination $flat -ErrorAction SilentlyContinue
$flatScript=". '"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent((Join-Path $flat 'ownership.ps1'))+"';`$p=Start-Process -FilePath '"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($ping)+"' -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden;try{Stop-OwnedProcess (New-OwnedProcess `$p);if(-not `$p.WaitForExit(5000)){exit 2}}finally{if(-not `$p.HasExited){`$p.Kill()}}"
$ErrorActionPreference='Continue'
$flatOutput=@(& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $flatScript 2>&1|ForEach-Object {[string]$_}) -join ' '
$flatExit=$LASTEXITCODE
$ErrorActionPreference='Stop'
Check ($flatExit -eq 0) 'An owned process is ended through the helper staged flat beside its process stop source' $flatOutput
$slowScript=". '"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent((Join-Path $Source 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1'))+"';function Add-Type{param([string[]]`$Path)Start-Sleep -Seconds 6;Microsoft.PowerShell.Utility\Add-Type -Path (`$Path+'"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent((Join-Path $Source 'tools\validation\ProcessOutput\RooIndustriesProcessStopHooks.cs'))+"');[RooIndustries.Optimization.ProcessOutput.ProcessStop]::SlowExitForTests[`$p.Id]=1000};`$p=Start-Process -FilePath '"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($ping)+"' -ArgumentList '-n','300','127.0.0.1' -PassThru -WindowStyle Hidden;try{Stop-OwnedProcess (New-OwnedProcess `$p);if(-not `$p.WaitForExit(1000)){throw 'still running'}}finally{if(-not `$p.HasExited){`$p.Kill()};`$p.Dispose()}"
$ErrorActionPreference='Continue'
$slowOutput=@(& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $slowScript 2>&1|ForEach-Object {[string]$_}) -join ' '
$slowExit=$LASTEXITCODE
$ErrorActionPreference='Stop'
Check ($slowExit -eq 0) 'An owned process stop that first spends 6 s loading the stop helper still gives a process that takes 1 s to end its full wait' $slowOutput
$passed=@($checks|Where-Object {-not$_.passed}).Count -eq 0
@{passed=$passed;checks=$checks.ToArray()}|ConvertTo-Json -Depth 7|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
exit [int](-not$passed)
