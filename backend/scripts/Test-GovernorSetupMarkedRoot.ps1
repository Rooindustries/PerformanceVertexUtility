param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[string]$OlderHost='')
$ErrorActionPreference='Stop'
$script:Failed=0
function Check([bool]$Passed,[string]$Message){if($Passed){Write-Output ('PASS '+$Message)}else{$script:Failed++;Write-Output ('FAIL '+$Message)}}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){Write-Output 'SKIP Governor setup needs administrator rights to suspend its own scratch task';return}
$others=@(Get-ScheduledTask -TaskName '*OptimizationSuite.ProcessRules.*' -ErrorAction SilentlyContinue)
if($others.Count -gt 0){Write-Output ('SKIP This PC has '+$others.Count+' real governor tasks, which setup would suspend');return}
$watchdog='RooIndustriesOptimizationSuite.GovernorSetupWatchdog'
$watchdogGate=[Threading.Mutex]::new($false,'Global\RooIndustriesGovernorSetupWatchdogFixture');$gateHeld=$false;try{$gateHeld=$watchdogGate.WaitOne(0)}catch [Threading.AbandonedMutexException]{$gateHeld=$true}
if(-not $gateHeld){Write-Output 'SKIP Another validation run is using the setup recovery task';return}
if(Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue){Write-Output 'SKIP This PC has a pending setup recovery task, which setup would replace';return}
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$id=[Guid]::NewGuid().ToString('N').Substring(0,19).ToUpperInvariant()
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$app=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-setup-marked-'+$id)
$parent=Join-Path $env:ProgramData ('roo-industries-setup-marked-'+$id)
$policy=Join-Path $parent 'process-rules'
$away=Join-Path $parent 'process-rules-away'
$task='RooIndustriesOptimizationSuite.ProcessRules.'+$id+'A'
$appMarkers='SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
$marker=Get-RooIndustriesDataRootMarkerName $policy
$alone=Join-Path $app 'setup-alone\Invoke-GovernorSetup.ps1'
$state=Join-Path $app 'setup\governor-suspended.json'
$hostExe=Join-Path $app 'backend\bin\optimizer\Optimizer.Host.exe'
$fullSetup=Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1'
$fakeHost=@'
using System;
using System.IO;
using System.Text;
using System.Threading;
public static class FakeHost {
    static int Write(byte[] bytes) {
        Console.OpenStandardOutput().Write(bytes, 0, bytes.Length);
        return 0;
    }
    static int Raw(string text) { return Write(new UTF8Encoding(false).GetBytes(text + "\r\n")); }
    public static int Main(string[] args) {
        var mode = File.ReadAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "fake-mode.txt")).Trim();
        Console.In.ReadToEnd();
        if (mode == "json") { Console.WriteLine("not json"); return 0; }
        if (mode == "crash") { Console.Write("{\"schemaVersion\":1,\"status\":"); return unchecked((int)0xE0434352); }
        var completed = "{\"schemaVersion\":1,\"status\":\"completed\",\"data\":{\"note\":\"fake reply\",\"paused\":false,\"hasRules\":true,\"trusted\":";
        if (mode == "fields") { Console.WriteLine(completed + "\"yes\"}}"); return 0; }
        if (mode == "after") { Console.WriteLine(completed + "true}}"); return 1; }
        var rest = ",\"status\":\"completed\",\"data\":{\"note\":\"fake reply\",\"paused\":false,\"hasRules\":true,\"trusted\":true}}";
        if (mode == "version-text") { Console.WriteLine("{\"schemaVersion\":\"1\"" + rest); return 0; }
        if (mode == "version-flag") { Console.WriteLine("{\"schemaVersion\":true" + rest); return 0; }
        if (mode == "version-twice") { Console.WriteLine("{\"schemaVersion\":\"1\",\"schemaVersion\":1" + rest); return 0; }
        if (mode == "name-quote") { Console.WriteLine(completed + "false,'label':1,'label':2}}"); return 0; }
        if (mode == "name-bare") { Console.WriteLine(completed + "false,label:1,label:2}}"); return 0; }
        if (mode == "name-date") { Console.WriteLine(completed + "false,\"\\/Date(0)\\/\":1,\"/Date(0)/\":2}}"); return 0; }
        if (mode == "name-surrogate") { Console.WriteLine(completed + "false,\"\\ud800\":1,\"\\ufffd\":2}}"); return 0; }
        if (mode == "space-nbsp") { Console.WriteLine("\u00a0" + completed + "true}}\u00a0"); return 0; }
        if (mode == "space-vtab") { Console.WriteLine("\v" + completed + "true}}\v"); return 0; }
        if (mode == "plain") { Console.WriteLine(completed + "true}}"); return 0; }
        if (mode == "paused") { Console.WriteLine(completed.Replace("\"paused\":false", "\"paused\":true") + "true}}"); return 0; }
        if (mode == "facts") { Console.WriteLine("{\"schemaVersion\":1,\"status\":\"completed\",\"data\":{\"note\":\"fake reply\",\"trusted\":true}}"); return 0; }
        if (mode == "crlf") { Console.WriteLine((completed + "true}}").Replace(",", ",\r\n")); return 0; }
        if (mode == "crlf-bom") {
            var output = Console.OpenStandardOutput();
            output.Write(new byte[] { 0xEF, 0xBB, 0xBF }, 0, 3);
            output.Flush();
            Console.WriteLine((completed + "true}}").Replace(",", ",\r\n"));
            return 0;
        }
        var names = completed + "true,\"\u00e9\":1,\"\\u00c3\\u00a9\":2}}";
        if (mode == "utf8") { return Raw(names); }
        if (mode == "utf8-bom") { return Raw("\ufeff" + names); }
        if (mode == "bom-twice") { return Raw("\ufeff\ufeff" + completed + "true}}"); }
        if (mode == "bom-inside") { return Raw(completed.Replace("{\"note", "\ufeff{\"note") + "true}}"); }
        if (mode == "utf16-le") { return Write(Encoding.Unicode.GetBytes("\ufeff" + completed + "true}}\r\n")); }
        if (mode == "utf16-be") { return Write(Encoding.BigEndianUnicode.GetBytes("\ufeff" + completed + "true}}\r\n")); }
        if (mode == "utf8-broken") {
            var broken = new UTF8Encoding(false).GetBytes(completed + "true,\"?\":1}}\r\n");
            broken[Array.LastIndexOf(broken, (byte)0x3F)] = 0xFF;
            return Write(broken);
        }
        if (mode == "cr-alone") { return Raw((completed + "true}}").Replace(",", ",\r")); }
        if (mode == "line-break") { Console.WriteLine(completed.Replace("fake reply", "fake\r\nreply") + "true}}"); return 0; }
        if (mode == "diagnostic") {
            Console.WriteLine("{\"schemaVersion\":1,\"status\":\"failed\",\"error\":{\"message\":\"host \\u009b and \\u007f\"}}");
            return 1;
        }
        var listed = completed.Replace("{\"note", "[{\"note") + "true}]}";
        if (mode == "data-list") { Console.WriteLine(listed); return 0; }
        if (mode == "answer-list") { Console.WriteLine("[" + completed + "true}}]"); return 0; }
        if (mode == "older") {
            Console.Write("{\"schemaVersion\":1,\"status\":\"failed\",");
            Console.WriteLine("\"error\":{\"message\":\"Unknown optimizer action.\"}}");
            return 1;
        }
        Thread.Sleep(Timeout.Infinite);
        return 0;
    }
}
'@
$fakeWorker=@'
param([string]$Action,[string]$PolicyRoot,[string]$HostDirectory,[switch]$ConfirmApply)
if($Action -ne 'Sync'){throw 'unexpected worker action'}
$reply=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'worker-reply.txt'))
$diagnostic=Join-Path $PSScriptRoot 'worker-diagnostic.txt'
if(Test-Path -LiteralPath $diagnostic){Write-Error ([IO.File]::ReadAllText($diagnostic))}
if($reply.Contains('"registered"')){Enable-ScheduledTask -TaskName 'TASK'|Out-Null}
$reply
'@
$clm='$ExecutionContext.SessionState.LanguageMode=''ConstrainedLanguage''; '
$counter=@'
function ConvertFrom-Json {
    [CmdletBinding()]param([Parameter(ValueFromPipeline=$true)][string]$InputObject)
    process {
        Add-Content -LiteralPath $env:ROO_INDUSTRIES_SETUP_COUNTED -Value $InputObject
        Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject $InputObject
    }
}
'@
function Invoke-Setup([string]$Name,[string]$Script,[string]$Action,[string]$Prefix='',[string]$VerdictHost=''){
    $log=Join-Path $app ($Name+'.log')
    $counted=Join-Path $app ($Name+'.converted')
    $command=$Prefix+$counter+"`n"
    $command+='try { $setup=@{Action=$env:ROO_INDUSTRIES_SETUP_ACTION;AppRoot=$env:ROO_INDUSTRIES_SETUP_APP;StatePath=$env:ROO_INDUSTRIES_SETUP_STATE;LogPath=$env:ROO_INDUSTRIES_SETUP_LOG}'
    $command+='; if($env:ROO_INDUSTRIES_SETUP_VERDICT_HOST){$setup[''VerdictHost'']=$env:ROO_INDUSTRIES_SETUP_VERDICT_HOST}'
    $command+='; & $env:ROO_INDUSTRIES_SETUP_SCRIPT @setup; exit $LASTEXITCODE } catch { $_ | Out-String | Write-Error; exit 99 }'
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $environment=@{ROO_INDUSTRIES_SETUP_COUNTED=$counted;ROO_INDUSTRIES_SETUP_SCRIPT=$Script;ROO_INDUSTRIES_SETUP_ACTION=$Action;ROO_INDUSTRIES_SETUP_APP=$app}
    $environment+=@{ROO_INDUSTRIES_SETUP_STATE=$state;ROO_INDUSTRIES_SETUP_LOG=$log;ROO_INDUSTRIES_SETUP_VERDICT_HOST=$VerdictHost}
    $process=Invoke-RooIndustriesWithEnvironment $environment {
        $started=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand',$encoded) -WindowStyle Hidden -PassThru
        [void]$started.WaitForExit(300000)
        $started
    }
    if(-not $process.HasExited){
        $stopped=Stop-RooIndustriesProcess $process
        return [pscustomobject]@{exit=-1;log=('setup did not finish within 5 minutes '+$stopped)}
    }
    $text=if(Test-Path -LiteralPath $log){(Get-Content -LiteralPath $log) -join ' / '}else{''}
    $converted=if(Test-Path -LiteralPath $counted){Get-Content -LiteralPath $counted -Raw}else{''}
    return [pscustomobject]@{exit=$process.ExitCode;log=$text;converted=$converted}
}
function Get-HostProcess {
    $all=@(Get-CimInstance Win32_Process -Filter "Name='Optimizer.Host.exe'")
    return @($all|Where-Object {$_.ExecutablePath -ieq $hostExe})
}
function Get-OwnWatchdog {
    $found=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
    if($found -and @($found.Actions|Where-Object {$_.Arguments -like ('*'+$id+'*') -or $_.Arguments -like ('*-Id '+$PID+' -*')}).Count -gt 0){return $found}
    return $null
}
function Remove-OwnWatchdog {if(Get-OwnWatchdog){Unregister-ScheduledTask -TaskName $watchdog -Confirm:$false}}
function Test-Refused([string]$Name,[string]$Script,[string]$Label,[string]$Prefix='',[switch]$Unread){
    Register-ScheduledTask -TaskName $task @definition -Force|Out-Null
    Remove-OwnWatchdog
    $run=Invoke-Setup $Name $Script 'Suspend' $Prefix
    $untouched=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
    $left=(Get-HostProcess).Count
    $refused=$run.exit -notin 0,-1 -and $run.log -match 'could not say whether a governor rules folder is protected'
    $unread=-not ($Unread -and $run.converted -match 'fake reply')
    Check ($refused -and $unread -and $untouched -and -not $recovery -and $left -eq 0) ($Label+': '+$run.log)
}
function Get-SevenVerdict([string]$Name,[string]$Prefix){
    $counted=Join-Path $app ($Name+'.converted')
    $command=$Prefix+$counter+"`n"+'$appRootPath=$env:ROO_INDUSTRIES_SETUP_APP;$VerdictHost=''''' + "`n" + '. $env:ROO_INDUSTRIES_SETUP_VERDICT_CODE' + "`n"
    $command+='$verdict=Get-GovernorRootVerdict $env:ROO_INDUSTRIES_SETUP_POLICY $env:ROO_INDUSTRIES_SETUP_SID;if($null -eq $verdict){''refused''}else{[string]$verdict.trusted}'
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $environment=@{ROO_INDUSTRIES_SETUP_COUNTED=$counted;ROO_INDUSTRIES_SETUP_APP=$app;ROO_INDUSTRIES_SETUP_VERDICT_CODE=$verdictCode;ROO_INDUSTRIES_SETUP_POLICY=$policy;ROO_INDUSTRIES_SETUP_SID=$sid}
    $answer=Invoke-RooIndustriesWithEnvironment $environment {
        try {@(& pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded 2>&1) -join ' '} catch {$_.Exception.Message}
    }
    $converted=if(Test-Path -LiteralPath $counted){Get-Content -LiteralPath $counted -Raw}else{''}
    return [pscustomobject]@{answer=$answer;converted=$converted}
}
function Get-Identity {
    $key=(Get-RooIndustriesMachineHive).OpenSubKey($appMarkers)
    try {return $key.GetValue($marker+'|identity')} finally {$key.Dispose()}
}
function Remove-Identity {
    $key=(Get-RooIndustriesMachineHive).OpenSubKey($appMarkers,$true)
    try {$key.DeleteValue($marker+'|identity',$false)} finally {$key.Dispose()}
}
function Get-SetupCalls([string]$Source){
    $tree=[Management.Automation.Language.Parser]::ParseInput($Source,[ref]$null,[ref]$null)
    $commands=$tree.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst]},$true)
    return @($commands|ForEach-Object {
        $owner=$_.Parent
        while($owner -and $owner -isnot [Management.Automation.Language.FunctionDefinitionAst]){$owner=$owner.Parent}
        $name=$_.GetCommandName()
        if(-not $name){'computed '+$owner.Name+':'+$_.CommandElements[0].Extent.Text}
        elseif($name -eq 'Start-Process'){'computed '+$owner.Name+':'+$_.Extent.Text}
        elseif(($name -split '\\')[-1] -in 'ConvertFrom-Json','Invoke-Expression','iex'){'converts '+$owner.Name}
    }|Sort-Object)
}
$source=[IO.File]::ReadAllText($fullSetup)
$calls=Get-SetupCalls $source
$approved='converts Read-SetupJson,converts Test-GovernorDotNet'
$conversions=@($calls|Where-Object {$_ -like 'converts *'})
$message='Setup converts JSON only in its own saved files, never a helper reply: '+($conversions -join ', ')
Check (($conversions -join ',') -eq $approved) $message
$reader='function Read-SetupJson([string]$Path){'
$planted=Get-SetupCalls ($source.Replace($reader,$reader+"`n    `$null='{}'|ConvertFrom-Json"))
$planted=@($planted|Where-Object {$_ -like 'converts *'}) -join ','
Check ($source.Contains($reader) -and $planted -ne $approved) 'The audit notices a second conversion inside an approved function'
function Get-SetupTypes([string]$Source){
    $tree=[Management.Automation.Language.Parser]::ParseInput($Source,[ref]$null,[ref]$null)
    $named={param($node) if($node -is [Management.Automation.Language.StringConstantExpressionAst]){$node.Value}else{$node.Extent.Text}}
    return @($tree.FindAll({$true},$true)|ForEach-Object {
        $owner=$_.Parent
        if($_ -is [Management.Automation.Language.AttributeBaseAst] -or $_ -is [Management.Automation.Language.TypeExpressionAst]){
            if($_.TypeName.FullName -ne 'type'){$_.TypeName.FullName}
            elseif($owner -is [Management.Automation.Language.ConvertExpressionAst]){& $named $owner.Child}
            elseif($owner -is [Management.Automation.Language.BinaryExpressionAst] -and $owner.Operator -eq 'As'){& $named $owner.Left}
            else{'type'}
        }
        elseif($_ -is [Management.Automation.Language.BinaryExpressionAst] -and $_.Operator -eq 'As' -and $_.Right -isnot [Management.Automation.Language.TypeExpressionAst]){& $named $_.Right}
        elseif($_ -is [Management.Automation.Language.MemberExpressionAst]){
            $member=if($_.Member -is [Management.Automation.Language.StringConstantExpressionAst]){$_.Member.Value}
            $literal=$_.Expression -is [Management.Automation.Language.TypeExpressionAst]
            if(-not $member -or ($_.Static -and -not $literal) -or $member -in 'InvokeCommand','Runspace','Assembly','Module'){$_.Extent.Text}
            elseif($_.Static){$_.Expression.TypeName.FullName+'::'+$member}
            elseif($_ -is [Management.Automation.Language.InvokeMemberExpressionAst]){'.'+$member+'()'}
        }
        elseif($_ -is [Management.Automation.Language.CommandAst] -and $_.GetCommandName() -eq 'New-Object'){
            $bound=[Management.Automation.Language.StaticParameterBinder]::BindCommand($_,$true).BoundParameters
            if($bound.ContainsKey('TypeName')){& $named $bound['TypeName'].Value}else{$_.Extent.Text}
        }
    }|Sort-Object -Unique)
}
function Get-SetupCommands([string]$Source){
    $tree=[Management.Automation.Language.Parser]::ParseInput($Source,[ref]$null,[ref]$null)
    $functions=@($tree.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst]},$true)|ForEach-Object {$_.Name})
    $shape={param($node)
        if($node -is [Management.Automation.Language.CommandParameterAst]){'-'+$node.ParameterName+$(if($node.Argument){':'})}
        elseif($node -is [Management.Automation.Language.VariableExpressionAst] -and $node.Splatted){'@'+$node.VariablePath.UserPath}
        elseif($node -is [Management.Automation.Language.ScriptBlockExpressionAst]){'{}'}
        elseif($node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.StringConstantType -eq 'BareWord'){$node.Value}
        else{'_'}
    }
    $loaders=@($tree.UsingStatements|ForEach-Object {'loads '+$_.Extent.Text})+@(if($tree.ScriptRequirements){'loads #requires'})
    $commands=$tree.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst]},$true)|ForEach-Object {
        $name=$_.GetCommandName()
        if($name -and $name -notin $functions){(@($name)+@($_.CommandElements|Select-Object -Skip 1|ForEach-Object {& $shape $_})) -join ' '}
    }
    return @(@($loaders)+@($commands)|Sort-Object -Unique)
}
$types=@(
    'bool','byte[]','char','ComponentModel.Win32Exception','DateTime','Diagnostics.Process','Diagnostics.Stopwatch'
    'double','Environment','Guid','hashtable','int','IO.Directory','IO.File','IO.Path','long'
    'Management.Automation.ErrorRecord','Management.Automation.PSCustomObject','Math','ordered','Parameter'
    'pscustomobject','PSObject','regex','RooIndustries.Optimization.ProcessOutput.ProcessStop'
    'Security.AccessControl.DirectorySecurity','Security.AccessControl.FileSystemAccessRule'
    'Security.Principal.NTAccount','Security.Principal.SecurityIdentifier','Security.Principal.WindowsIdentity','string'
    'System.Collections.Generic.List[object]','Text.UTF8Encoding','TimeSpan','ValidateSet','void'
)
$members=@(
    'char::ConvertFromUtf32','ComponentModel.Win32Exception::new','DateTime::Now','DateTime::UtcNow'
    'Diagnostics.Process::GetProcessById','Diagnostics.Stopwatch::StartNew','Environment::GetFolderPath','Guid::NewGuid'
    'IO.Directory::CreateDirectory','IO.File::ReadAllText','IO.File::WriteAllText','IO.Path::GetFullPath','Math::Min'
    'regex::Escape','regex::Unescape','Security.Principal.NTAccount::new','Security.Principal.WindowsIdentity::GetCurrent'
    'Text.UTF8Encoding::new','TimeSpan::Zero','.Add()','.AddAccessRule()','.AddMinutes()','.Contains()','.ContainsKey()'
    '.Dispose()','.EndsWith()','.GetAccessControl()','.GetAccessRules()','.GetBytes()','.GetOwner()','.GetValue()'
    '.GetValueKind()','.IndexOf()','.Kill()','.LastIndexOf()','.Match()','.Publish()','.Replace()'
    '.SetAccessRuleProtection()','.SetOwner()','.StartsWith()','.Substring()','.ToArray()','.ToFileTimeUtc()'
    '.ToString()','.ToUniversalTime()','.Translate()','.Trim()','.TrimEnd()','.TrimStart()','.Write()'
)
$unlisted=@(Get-SetupTypes $source|Where-Object {$_ -cnotin @($types)+@($members)})
Check ($unlisted.Count -eq 0) ('Setup names only the .NET types and members it uses today: '+($unlisted -join ', '))
$planted=@(Get-SetupTypes ($source.Replace($reader,$reader+"`n    `$null=[System.Text.Json.JsonDocument]::Parse('{}')")))
Check ($planted -contains 'System.Text.Json.JsonDocument') 'The type audit notices a .NET decoder inside an approved function'
$commands=@(
    'Add-Content -LiteralPath _ -Value _ -Encoding UTF8'
    'Add-Member -NotePropertyName description -NotePropertyValue _ -Force'
    'Add-Member -NotePropertyName paused -NotePropertyValue _ -Force'
    'ConvertFrom-Json'
    'ConvertTo-Json'
    'ConvertTo-Json -Compress'
    'ConvertTo-Json -Depth _'
    'ConvertTo-Json -Depth _ -Compress'
    'ConvertTo-Json -InputObject _ -Compress'
    'ConvertTo-Json -InputObject _ -Depth _'
    'Copy-Item -LiteralPath _ -Destination _'
    'Disable-ScheduledTask -TaskName _ -TaskPath _'
    'Enable-ScheduledTask -TaskName _ -TaskPath _'
    'ForEach-Object {}'
    'Get-AuthenticodeSignature -LiteralPath _ -ErrorAction Stop'
    'Get-ChildItem -LiteralPath _ -Filter _ -File -ErrorAction SilentlyContinue'
    'Get-CimInstance Win32_Process -Filter _'
    'Get-CimInstance Win32_Process -Filter _ -ErrorAction Stop'
    'Get-Command New-RooIndustriesTemporaryFile -ErrorAction SilentlyContinue'
    'Get-Content -LiteralPath _ -AsByteStream -Raw'
    'Get-Content -LiteralPath _ -Encoding Byte -Raw'
    'Get-Content -LiteralPath _ -Raw -Encoding UTF8'
    'Get-Content -LiteralPath _ -Raw -ErrorAction Stop'
    'Get-Item -LiteralPath _ -ErrorAction SilentlyContinue'
    'Get-Item -LiteralPath _ -ErrorAction Stop'
    'Get-Item -LiteralPath _ -Force'
    'Get-Item -LiteralPath _ -Force -ErrorAction SilentlyContinue'
    'Get-Item -LiteralPath _ -Force -ErrorAction Stop'
    'Get-Location'
    'Get-Process -Id _ -ErrorAction SilentlyContinue'
    'Get-Process -Name _ -ErrorAction SilentlyContinue'
    'Get-Random'
    'Get-RooIndustriesLocalAppData'
    'Get-RooIndustriesLocalDataRoot'
    'Get-RooIndustriesUserFolder -Sid _ -Profile _'
    'Get-ScheduledTask -TaskName _ -ErrorAction SilentlyContinue'
    'Get-ScheduledTask -TaskName _ -TaskPath _ -ErrorAction SilentlyContinue'
    'Invoke-CimMethod -InputObject _ -MethodName GetOwnerSid -ErrorAction Stop'
    'Join-Path _ _'
    'New-Guid'
    'New-Item -ItemType Directory -Path _ -ErrorAction Stop'
    'New-Item -ItemType File -Path _ -ErrorAction Stop'
    'New-Object PSObject -Property _'
    'New-Object Security.AccessControl.DirectorySecurity'
    'New-Object Security.AccessControl.FileSystemAccessRule _'
    'New-Object Security.Principal.SecurityIdentifier _'
    'New-Object System.Collections.Generic.List[object]'
    'New-RooIndustriesElevatedTaskAction _ _ _'
    'New-RooIndustriesTemporaryFile _'
    'New-ScheduledTaskPrincipal -UserId _ -LogonType Interactive -RunLevel Highest'
    'New-ScheduledTaskSettingsSet -ExecutionTimeLimit _ -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority _'
    'New-ScheduledTaskTrigger -AtLogOn -User _'
    'New-ScheduledTaskTrigger -Once -At _ -RepetitionInterval _'
    'New-TimeSpan -Minutes _'
    'Out-Null'
    'Read-RooIndustriesSharedText _'
    'Register-ScheduledTask -TaskName _ -TaskPath _ -Description _ -Action _ -Principal _ -Settings _ -Trigger _ -Force'
    'Remove-Item -LiteralPath _ -Force -ErrorAction SilentlyContinue'
    'Remove-Item -LiteralPath _ -Recurse -Force -ErrorAction SilentlyContinue'
    'Remove-Item Env:RooIndustriesSetupMove -ErrorAction SilentlyContinue'
    'Select-Object -Unique'
    'Set-Content -LiteralPath _ -Value _ -Encoding Unicode'
    'Set-Content -LiteralPath _ -Value _ -Encoding UTF8'
    'Set-Content -LiteralPath _ -Value _ -Encoding UTF8 -ErrorAction Stop'
    'Split-Path _ -Leaf'
    'Split-Path _ -Parent'
    'Split-Path _ -Qualifier'
    'Start-Process @start -NoNewWindow -PassThru'
    'Start-Sleep -Milliseconds _'
    'Stop-Process -InputObject _ -Force -ErrorAction SilentlyContinue'
    'Stop-RooIndustriesProcesses _ _'
    'Stop-ScheduledTask -TaskName _ -TaskPath _ -ErrorAction SilentlyContinue'
    'Test-Path -LiteralPath _'
    'Test-Path -LiteralPath _ -PathType Container'
    'Test-Path -LiteralPath _ -PathType Leaf'
    'Unregister-ScheduledTask -TaskName _ -TaskPath _ -Confirm:'
    'Wait-Process -InputObject _ -Timeout _ -ErrorAction SilentlyContinue'
    'Where-Object {}'
    'Write-Host _'
)
$unlisted=@(Get-SetupCommands $source|Where-Object {$_ -cnotin $commands})
Check ($unlisted.Count -eq 0) ('Setup runs only its own functions and the commands it uses today, in their own forms: '+($unlisted -join ', '))
$planted=@(Get-SetupCommands ($source.Replace($reader,$reader+"`n    Import-Module .\setup.psm1")))
Check ($planted -contains 'Import-Module .\setup.psm1') 'The command audit notices a module import inside an approved function'
$tools=@(
    ':$common'
    ':$workerScript'
    'Get-CurrentUser:(Join-Path $system ''whoami.exe'')'
    'Get-RawRegistryValue:(Join-Path $nativeSystem ''reg.exe'')'
    'Get-UserLocalFolder:(Join-Path $nativeSystem ''reg.exe'')'
    'Invoke-Schtasks:$schtasks'
    'Invoke-Worker:$workerScript'
    'Register-OtherGovernor:(Join-Path $AppRoot ''backend\scripts\BrandCompatibility.Common.ps1'')'
    'Save-SetupFileByMove:(Join-Path $nativeSystem ''cmd.exe'')'
    'Start-HostProcess:$hostExe'
    'Start-HostProcess:$hostExe'
    'Get-GovernorRootVerdict:Start-Process @start -NoNewWindow -PassThru'
)|ForEach-Object {'computed '+$_}|Sort-Object
$computed=@($calls|Where-Object {$_ -like 'computed *'})
$message='Setup launches only its own tools, by their own paths: '+($computed -join ', ')
Check (($computed -join '|') -ceq ($tools -join '|')) $message
$parseErrors=$null
[void][Management.Automation.Language.Parser]::ParseFile($fullSetup,[ref]$null,[ref]$parseErrors)
$savedSetupFile=$env:ROO_INDUSTRIES_SETUP_FILE
$env:ROO_INDUSTRIES_SETUP_FILE=$fullSetup
try {$sevenErrors=@(& pwsh -NoProfile -NonInteractive -Command '$e=$null;[void][Management.Automation.Language.Parser]::ParseFile($env:ROO_INDUSTRIES_SETUP_FILE,[ref]$null,[ref]$e);$e|ForEach-Object {$_.Message}')}
finally {$env:ROO_INDUSTRIES_SETUP_FILE=$savedSetupFile}
$parsed=$LASTEXITCODE -eq 0 -and @($parseErrors).Count -eq 0 -and $sevenErrors.Count -eq 0
Check $parsed ('Setup parses with no errors in this PowerShell and in PowerShell 7: '+((@($parseErrors|ForEach-Object {$_.Message})+$sevenErrors) -join ', '))
$hash=(Get-FileHash -LiteralPath $fullSetup -Algorithm SHA256).Hash
Check ($hash -eq '6CE3B0D9282A6E91563FF99717C55E68157F38E4687305C504FFCADF87DCB466') ('Setup''s exact bytes match their pinned SHA-256: '+$hash)
try {
    $hostDirectory=Join-Path $app 'backend\bin\optimizer'
    & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -o $hostDirectory|Out-Null
    if($LASTEXITCODE -ne 0){throw 'Optimizer host publish failed'}
    $incomingDirectory=Join-Path $app 'incoming\backend\bin\optimizer'
    [IO.Directory]::CreateDirectory((Split-Path $incomingDirectory -Parent))|Out-Null
    Copy-Item -LiteralPath $hostDirectory -Destination $incomingDirectory -Recurse
    [IO.Directory]::CreateDirectory((Join-Path $app 'backend\profiles'))|Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination (Join-Path $app 'backend\profiles')
    [IO.Directory]::CreateDirectory((Split-Path $alone -Parent))|Out-Null
    [IO.Directory]::CreateDirectory((Split-Path $state -Parent))|Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1') -Destination $alone
    $launcher=Join-Path $app 'backend\scripts\Start-RooIndustriesHelper.cmd'
    [IO.Directory]::CreateDirectory((Split-Path $launcher -Parent))|Out-Null
    [IO.File]::WriteAllText($launcher,"@echo off`r`nexit /b 0`r`n")
    Protect-RooIndustriesFixtureFolder $policy $appMarkers ([DateTime]::UtcNow.AddMinutes(-1))
    [IO.Directory]::CreateDirectory((Join-Path $policy 'rules'))|Out-Null
    [IO.File]::WriteAllText((Join-Path $policy 'rules\rule.json'),'{}')
    $scriptsRoot=$script:RooIndustriesScriptsRoot
    $script:RooIndustriesScriptsRoot=Split-Path $launcher -Parent
    $request=@('policy-run',(Join-Path $policy 'worker-request.json'))
    try {$action=New-RooIndustriesElevatedTaskAction (Join-Path $hostDirectory 'Optimizer.Host.exe') $request $hostDirectory}
    finally {$script:RooIndustriesScriptsRoot=$scriptsRoot}
    $definition=@{
        Action=$action
        Trigger=(New-ScheduledTaskTrigger -Once -At ([DateTime]::Now.AddYears(2)))
        Principal=(New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Highest)
        Description=('Roo Industries process rules | '+$sid+' | '+$policy)
    }
    Register-ScheduledTask -TaskName $task @definition|Out-Null
    $runs=@(
        @{name='scheduler';script=$alone;prefix='';label='Task Scheduler only'},
        @{name='constrained';script=$fullSetup;prefix=$clm;label='Constrained Language Mode'}
    )
    foreach($run in $runs){
        Remove-Identity
        $suspended=Invoke-Setup ($run.name+'-suspend') $run.script 'Suspend' $run.prefix
        $disabled=[string](Get-ScheduledTask -TaskName $task).State -eq 'Disabled'
        $message='In '+$run.label+', setup recognizes the governor of a protected rules folder outside the local folder'
        Check ($suspended.exit -eq 0 -and $disabled) ($message+', from a marker older than its identity: '+$suspended.log)
        Check ((Get-Identity) -is [string]) ('In '+$run.label+', the app''s check records that folder''s identity, as the app does at start')
        $resumed=Invoke-Setup ($run.name+'-resume') $run.script 'Resume' $run.prefix
        $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
        $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
        Check ($resumed.exit -eq 0 -and $enabled -and -not $recovery) ('In '+$run.label+', setup turns the same governor back on: '+$resumed.log)
    }
    $worker=Join-Path $app 'backend\scripts\Invoke-ProcessPolicyWorker.ps1'
    [IO.File]::WriteAllText($worker,$fakeWorker.Replace('TASK',$task))
    $data=',"status":"completed","data":{"note":"fake reply","enabled":true'
    $replies=[ordered]@{
        'its version as text'='{"schemaVersion":"1"'+$data+'}}'
        'its version as a yes or no'='{"schemaVersion":true'+$data+'}}'
        'a repeated single-quoted name'='{"schemaVersion":1'+$data+',''label'':1,''label'':2}}'
        'a repeated unquoted name'='{"schemaVersion":1'+$data+',label:1,label:2}}'
        'a repeated escaped date-shaped name'='{"schemaVersion":1'+$data+',"\/Date(0)\/":1,"/Date(0)/":2}}'
        'a repeated name that differs only by an unpaired surrogate'='{"schemaVersion":1'+$data+',"\ud800":1,"\ufffd":2}}'
        good='{"schemaVersion":1,"status":"completed","data":{"registered":true,"enabled":true,"paused":false}}'
    }
    $replies['non-breaking spaces around it']=[string][char]0xA0+$replies.good+[char]0xA0
    $replies['vertical tabs around it']=[string][char]11+$replies.good+[char]11
    foreach($reply in $replies.Keys){
        [IO.File]::WriteAllText((Join-Path $app 'backend\scripts\worker-reply.txt'),$replies[$reply])
        $name='full-sync-'+$reply.Replace(' ','-')
        Invoke-Setup ($name+'-suspend') $fullSetup 'Suspend'|Out-Null
        $synced=Invoke-Setup ($name+'-resume') $fullSetup 'Resume'
        $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
        if($reply -eq 'good'){
            $accepted=$synced.exit -eq 0 -and $synced.log -match 'Governor synced'
            Check ($accepted -and $enabled) ('Full setup accepts the governor worker''s reply: '+$synced.log)
        } else {
            $refused=$synced.exit -eq 2 -and $synced.log -match 'Sync failed: invalid response'
            $unread=$reply -notlike 'a repeated*' -or $synced.converted -notmatch 'fake reply'
            $message='Full setup refuses, before converting it, a governor worker reply with '+$reply+': '
            Check ($refused -and $unread -and $enabled) ($message+$synced.log)
        }
    }
    [IO.File]::WriteAllText((Join-Path $app 'backend\scripts\worker-reply.txt'),'not json')
    [IO.File]::WriteAllText((Join-Path $app 'backend\scripts\worker-diagnostic.txt'),("first diagnostic line`n"+[char]0x9B+'second diagnostic line'+[char]0x7F))
    Invoke-Setup 'full-sync-diagnostic-suspend' $fullSetup 'Suspend'|Out-Null
    $synced=Invoke-Setup 'full-sync-diagnostic-resume' $fullSetup 'Resume'
    $escaped=$synced.log -match 'Sync failed: "first diagnostic line\\n\\u009bsecond diagnostic line\\u007f"'
    $message='Full setup logs a worker diagnostic with line breaks and control characters as one escaped line: '
    Check ($synced.exit -eq 2 -and $escaped) ($message+$synced.log)
    Remove-Item -LiteralPath $worker
    $incoming=Join-Path $incomingDirectory 'Optimizer.Host.exe'
    $catalog=Join-Path $app 'backend\profiles\protected-processes.json'
    Remove-Item -LiteralPath $catalog
    $suspended=Invoke-Setup 'repair-suspend' $fullSetup 'Suspend' $clm $incoming
    $disabled=[string](Get-ScheduledTask -TaskName $task).State -eq 'Disabled'
    $message='A repair over an install that lost its protected process list still suspends the governor: '
    Check ($suspended.exit -eq 0 -and $disabled) ($message+$suspended.log)
    $resumed=Invoke-Setup 'repair-resume' $fullSetup 'Resume' $clm $incoming
    $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
    $message='After that repair, setup turns the governor back on: '
    Check ($resumed.exit -eq 0 -and $enabled -and -not $recovery) ($message+$resumed.log)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination $catalog
    $acl=(Get-Item -LiteralPath $policy).GetAccessControl()
    Rename-Item -LiteralPath $policy -NewName (Split-Path $away -Leaf)
    [IO.Directory]::CreateDirectory((Join-Path $policy 'rules'))|Out-Null
    (Get-Item -LiteralPath $policy).SetAccessControl($acl)
    [IO.File]::WriteAllText((Join-Path $policy 'rules\rule.json'),'{}')
    $replaced=Invoke-Setup 'replaced-suspend' $alone 'Suspend'
    $untouched=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $message='Setup does not treat a replaced rules folder as protected, even with the same permissions: '
    Check ($replaced.exit -eq 0 -and $untouched -and $replaced.log -match 'Ignoring a task') ($message+$replaced.log)
    $verdictCode=Join-Path $app 'verdict-capture.ps1'
    $verdictParts=[Management.Automation.Language.Parser]::ParseInput($source,[ref]$null,[ref]$null).FindAll({param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in 'Get-GovernorRootVerdict','Read-Utf8File','ConvertFrom-HelperJson','Get-HostAnswerData'
    },$true)
    [IO.File]::WriteAllText($verdictCode,(@($verdictParts|ForEach-Object {$_.Extent.Text}) -join "`n"))
    $sevens=@(@{name='seven-';prefix='';label='Under PowerShell 7'},@{name='seven-clm-';prefix=$clm;label='Under PowerShell 7 in Constrained Language Mode'})
    $fake=Join-Path $app 'fake-host.exe'
    Add-Type -TypeDefinition $fakeHost -OutputAssembly $fake -OutputType ConsoleApplication
    Rename-Item -LiteralPath $hostExe -NewName 'Optimizer.Host.real'
    $failures=[ordered]@{
        absent='is missing'
        json='answers with something that is not JSON'
        crash='crashes partway through its answer'
        hang='never answers'
        fields='answers without a yes or no'
        facts='trusts the folder without saying whether its rules are paused or present'
        after='answers and then fails'
        'version-text'='answers with its version as text'
        'version-flag'='answers with its version as a yes or no'
        'version-twice'='answers with its version twice'
        'name-quote'='answers with a repeated single-quoted name'
        'name-bare'='answers with a repeated unquoted name'
        'name-date'='answers with a repeated escaped date-shaped name'
        'name-surrogate'='answers with a repeated name that differs only by an unpaired surrogate'
        'space-nbsp'='answers inside non-breaking spaces'
        'space-vtab'='answers inside vertical tabs'
        'line-break'='answers with a line break inside a text value'
        'bom-twice'='answers after two byte order marks'
        'bom-inside'='answers with a byte order mark between its values'
        'utf16-le'='answers in little-endian UTF-16'
        'utf16-be'='answers in big-endian UTF-16'
        'utf8-broken'='answers with bytes that are not UTF-8'
        'data-list'='answers with a list where its answer belongs'
        'answer-list'='answers with a list instead of an answer'
        older='is an older version that cannot check the folder'
    }
    foreach($mode in $failures.Keys){
        if($mode -ne 'absent'){
            Copy-Item -LiteralPath $fake -Destination $hostExe -Force
            [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),$mode)
        }
        $label='When the app''s helper '+$failures[$mode]+', setup changes no governor task and stops'
        $unread=$mode -eq 'version-twice' -or $mode -like 'name-*' -or $mode -like 'utf*'
        Test-Refused ('host-'+$mode) $alone $label -Unread:$unread
        if($unread -or $mode -like 'version-*'){
            Test-Refused ('clm-'+$mode) $fullSetup ('In Constrained Language Mode too: '+$label) $clm -Unread:$unread
        }
        if($mode -like 'utf*'){
            foreach($engine in $sevens){
                $seven=Get-SevenVerdict ($engine.name+$mode) $engine.prefix
                $message=$engine.label+', setup''s own verdict capture refuses, before converting it, the helper''s answer when it '+$failures[$mode]+': '
                Check ($seven.answer -eq 'refused' -and $seven.converted -notmatch 'fake reply') ($message+$seven.answer)
            }
        }
    }
    foreach($mode in 'plain','crlf-bom','cr-alone','utf8','utf8-bom'){
        [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),$mode)
        $suspended=Invoke-Setup ('verdict-'+$mode+'-suspend') $alone 'Suspend'
        $disabled=[string](Get-ScheduledTask -TaskName $task).State -eq 'Disabled'
        $resumed=Invoke-Setup ('verdict-'+$mode+'-resume') $alone 'Resume'
        $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
        $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
        $message='Setup takes the helper''s trusted answer in its '+$mode+' form: '+$suspended.log
        Check ($suspended.exit -eq 0 -and $disabled -and $resumed.exit -eq 0 -and $enabled -and -not $recovery) $message
        if($mode -eq 'plain'){
            foreach($engine in $sevens){
                $seven=Get-SevenVerdict ($engine.name+$mode) $engine.prefix
                Check ($seven.answer -eq 'True') ($engine.label+', setup''s own verdict capture takes the helper''s plain trusted answer: '+$seven.answer)
            }
        }
    }
    [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),'paused')
    foreach($run in $runs){
        Disable-ScheduledTask -TaskName $task|Out-Null
        $suspended=Invoke-Setup ('facts-'+$run.name+'-suspend') $run.script 'Suspend' $run.prefix
        $resumed=Invoke-Setup ('facts-'+$run.name+'-resume') $run.script 'Resume' $run.prefix
        $kept=[string](Get-ScheduledTask -TaskName $task).State -eq 'Disabled'
        $message='In '+$run.label+', setup takes whether the rules are paused from the helper''s answer, not from the folder: '
        Check ($suspended.exit -eq 0 -and $resumed.exit -eq 0 -and $kept -and $resumed.log -match 'Left governor task') ($message+$resumed.log)
        Enable-ScheduledTask -TaskName $task|Out-Null
    }
    [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),'plain')
    Invoke-Setup 'unsure-remove-suspend' $alone 'Suspend'|Out-Null
    $held=$null -ne (Get-OwnWatchdog)
    [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),'json')
    $removed=Invoke-Setup 'unsure-remove' $fullSetup 'Remove'
    $kept=$null -ne (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue) -and $null -ne (Get-OwnWatchdog)
    $message='When the app cannot say whether a rules folder is protected, removal changes no scheduled task, setup recovery included: '
    Check ($held -and $removed.exit -notin 0,-1 -and $removed.log -match 'could not say whether' -and $kept) ($message+$removed.log)
    [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),'plain')
    $resumed=Invoke-Setup 'unsure-remove-resume' $alone 'Resume'
    $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
    Check ($resumed.exit -eq 0 -and $enabled -and -not $recovery) ('After that refused removal, setup turns the governor back on: '+$resumed.log)
    $taken=Join-Path $app 'setup-verdict-7'
    [IO.Directory]::CreateDirectory($taken)|Out-Null
    [IO.File]::WriteAllText((Join-Path $taken 'keep.txt'),'')
    Test-Refused 'taken-workspace' $alone 'When its verdict folder already exists, setup stops without the helper''s answer' 'function Get-Random {7}; '
    Check (Test-Path -LiteralPath (Join-Path $taken 'keep.txt')) 'Setup leaves a verdict folder it did not create in place'
    Remove-Item -LiteralPath $policy -Recurse -Force
    Rename-Item -LiteralPath $away -NewName (Split-Path $policy -Leaf)
    foreach($mode in 'plain','crlf','cr-alone'){
        [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),$mode)
        $suspended=Invoke-Setup ('direct-'+$mode+'-suspend') $fullSetup 'Suspend' '' $incoming
        $resumed=Invoke-Setup ('direct-'+$mode+'-resume') $fullSetup 'Resume' '' $incoming
        $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
        $read=$suspended.log -match 'Governor was not running' -and $resumed.log -match 'Timer startup: '
        $message='Full setup reads the installed helper''s answer in its '+$mode+' form: '
        Check ($read -and $resumed.exit -eq 0 -and $enabled) ($message+$suspended.log+' / '+$resumed.log)
    }
    [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),'diagnostic')
    $suspended=Invoke-Setup 'direct-diagnostic-suspend' $fullSetup 'Suspend' '' $incoming
    Invoke-Setup 'direct-diagnostic-resume' $fullSetup 'Resume' '' $incoming|Out-Null
    $escaped=$suspended.log -match 'policy-status failed \(exit 1\): "host \\u009b and \\u007f"'
    Check $escaped ('Full setup logs the installed helper''s control characters escaped: '+$suspended.log)
    $refusals='version-twice','name-quote','name-bare','name-date','name-surrogate','space-nbsp','space-vtab','line-break','bom-twice','bom-inside'
    foreach($mode in $refusals){
        [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),$mode)
        $suspended=Invoke-Setup ('direct-'+$mode+'-suspend') $fullSetup 'Suspend' '' $incoming
        $resumed=Invoke-Setup ('direct-'+$mode+'-resume') $fullSetup 'Resume' '' $incoming
        $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
        $refused=$suspended.log -match 'policy-status failed' -and $resumed.log -match 'Timer startup refresh failed'
        $unread=($suspended.converted+$resumed.converted) -notmatch 'fake reply'
        $message='Full setup refuses, before converting it, the installed helper''s answer when it '+$failures[$mode]+': '
        Check ($refused -and $unread -and $resumed.exit -eq 0 -and $enabled) ($message+$suspended.log+' / '+$resumed.log)
    }
    [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),'older')
    if($OlderHost){
        Remove-Item -LiteralPath $hostDirectory -Recurse -Force
        Copy-Item -LiteralPath $OlderHost -Destination $hostDirectory -Recurse
    }
    $label='In Constrained Language Mode, over an older helper and with no new one, setup stops before skipping a governor'
    Test-Refused 'upgrade-alone' $fullSetup $label $clm
    $suspended=Invoke-Setup 'upgrade-suspend' $fullSetup 'Suspend' $clm $incoming
    $disabled=[string](Get-ScheduledTask -TaskName $task).State -eq 'Disabled'
    $message='In Constrained Language Mode, an upgrade over an older helper asks the new one and suspends the governor: '
    Check ($suspended.exit -eq 0 -and $disabled) ($message+$suspended.log)
    $resumed=Invoke-Setup 'upgrade-resume' $fullSetup 'Resume' $clm $incoming
    $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
    $message='After that upgrade, setup turns the governor back on: '
    Check ($resumed.exit -eq 0 -and $enabled -and -not $recovery) ($message+$resumed.log)
} finally {
    Get-HostProcess|Invoke-CimMethod -MethodName Terminate|Out-Null
    Remove-OwnWatchdog
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
    $key=(Get-RooIndustriesMachineHive).OpenSubKey($appMarkers,$true)
    if($key){foreach($suffix in '','|protected-at','|identity'){$key.DeleteValue($marker+$suffix,$false)};$key.Dispose()}
    foreach($path in @($parent,$app)){if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path -Recurse -Force}}
}
$left=@(Get-ScheduledTask -TaskName ('*'+$id+'*') -ErrorAction SilentlyContinue).Count
$recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
$folders=(Test-Path -LiteralPath $parent) -or (Test-Path -LiteralPath $app)
Check (-not $folders -and $left -eq 0 -and $null -eq $recovery) 'The scenario removes its tasks, setup recovery, folders and marker values'
$watchdogGate.ReleaseMutex()
if($script:Failed -gt 0){throw ($script:Failed.ToString()+' governor setup checks failed')}
