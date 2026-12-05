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
        var completed = "{\"schemaVersion\":1,\"status\":\"completed\",\"data\":{\"note\":\"fake reply\",\"trusted\":";
        if (mode == "fields") { Console.WriteLine(completed + "\"yes\"}}"); return 0; }
        if (mode == "after") { Console.WriteLine(completed + "true}}"); return 1; }
        var rest = ",\"status\":\"completed\",\"data\":{\"note\":\"fake reply\",\"trusted\":true}}";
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
        Add-Content -LiteralPath 'COUNTED' -Value $InputObject
        Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject $InputObject
    }
}
'@
function Invoke-Setup([string]$Name,[string]$Script,[string]$Action,[string]$Prefix='',[string]$Extra=''){
    $log=Join-Path $app ($Name+'.log')
    $counted=Join-Path $app ($Name+'.converted')
    $command=$Prefix+$counter.Replace('COUNTED',$counted)+"`n"
    $command+="try { & '"+$Script+"' -Action "+$Action+" -AppRoot '"+$app+"' -StatePath '"+$state+"'"
    $command+=" -LogPath '"+$log+"'"+$Extra
    $command+="; exit `$LASTEXITCODE } catch { `$_ | Out-String | Write-Error; exit 99 }"
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $process=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand',$encoded) -WindowStyle Hidden -PassThru
    if(-not $process.WaitForExit(300000)){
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
function Test-Refused([string]$Name,[string]$Script,[string]$Label,[string]$Prefix='',[string]$Extra='',[switch]$Unread){
    Register-ScheduledTask -TaskName $task @definition -Force|Out-Null
    Unregister-ScheduledTask -TaskName $watchdog -Confirm:$false -ErrorAction SilentlyContinue
    $run=Invoke-Setup $Name $Script 'Suspend' $Prefix $Extra
    $untouched=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
    $left=(Get-HostProcess).Count
    $refused=$run.exit -notin 0,-1 -and $run.log -match 'could not say whether a governor rules folder is protected'
    $unread=-not ($Unread -and $run.converted -match 'fake reply')
    Check ($refused -and $unread -and $untouched -and -not $recovery -and $left -eq 0) ($Label+': '+$run.log)
}
function Get-SevenVerdict([string]$Name,[string]$Prefix){
    $counted=Join-Path $app ($Name+'.converted')
    $command=$Prefix+$counter.Replace('COUNTED',$counted)+"`n`$appRootPath='"+$app+"';`$VerdictHost=''`n. '"+$verdictCode+"'`n"
    $command+="`$verdict=Get-GovernorRootVerdict '"+$policy+"' '"+$sid+"';if(`$null -eq `$verdict){'refused'}else{[string]`$verdict}"
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    try {$answer=@(& pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded 2>&1) -join ' '} catch {$answer=$_.Exception.Message}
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
        if(($_.GetCommandName() -split '\\')[-1] -in 'ConvertFrom-Json','Invoke-Expression','iex'){'converts '+$owner.Name}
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
function Get-SetupCallSites([string]$Source){
    $tokens=$null
    $tree=[Management.Automation.Language.Parser]::ParseInput($Source,[ref]$tokens,[ref]$null)
    $starts=[int[]]@($tokens|ForEach-Object {$_.Extent.StartOffset})
    $functions=@($tree.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst]},$true)|ForEach-Object {$_.Name})
    $text={param($node)
        $at=[Array]::BinarySearch($starts,$node.Extent.StartOffset)
        if($at -lt 0){return $node.Extent.Text}
        $written='';$last=$node.Extent.StartOffset
        for(;$at -lt $tokens.Count -and $tokens[$at].Extent.EndOffset -le $node.Extent.EndOffset;$at++){
            if($tokens[$at].Kind -in 'NewLine','LineContinuation'){continue}
            if($written -and $tokens[$at].Extent.StartOffset -gt $last){$written+=' '}
            $written+=$tokens[$at].Text;$last=$tokens[$at].Extent.EndOffset
        }
        return $written
    }
    $named={param($part) @(if($part){$part.FindAll({param($node) $node -is [Management.Automation.Language.VariableExpressionAst]},$true)|ForEach-Object {$_.VariablePath.UserPath -replace '^(script|global|local|private):',''}})}
    $nodes=@($tree.FindAll({param($node)
        $node -is [Management.Automation.Language.CommandAst] -or $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -or
        $node -is [Management.Automation.Language.AssignmentStatementAst] -or $node -is [Management.Automation.Language.ForEachStatementAst]
    },$true)|ForEach-Object {
        $owner=$_.Parent
        while($owner -and $owner -isnot [Management.Automation.Language.FunctionDefinitionAst]){$owner=$owner.Parent}
        $read=if($_ -is [Management.Automation.Language.ForEachStatementAst]){$_.Condition}elseif($_ -is [Management.Automation.Language.CommandAst]){$_.Parent}else{$_}
        $set=if($_ -is [Management.Automation.Language.ForEachStatementAst]){$_.Variable}else{$_.Left}
        $body=if($_ -is [Management.Automation.Language.ForEachStatementAst]){'foreach('+(& $text $_.Variable)+' in '+(& $text $_.Condition)+')'}else{& $text $_}
        [pscustomobject]@{node=$_;owner=$owner;pin=$owner.Name+': '+$body;reads=(& $named $read);sets=(& $named $set);command=if($_ -is [Management.Automation.Language.CommandAst]){[string]$_.GetCommandName()}elseif($_ -is [Management.Automation.Language.InvokeMemberExpressionAst]){'.'+$_.Member.Extent.Text}else{$null}}
    })
    $loaders=@($tree.UsingStatements|ForEach-Object {'loads '+$_.Extent.Text})+@(if($tree.ScriptRequirements){'loads #requires'})
    $sites=@($nodes|Where-Object {$null -ne $_.command -and $_.command -notin $functions}|ForEach-Object {$_.pin})
    $launchers='Start-Process','Register-ScheduledTask','New-ScheduledTaskAction','New-RooIndustriesElevatedTaskAction'
    $writers='Set-Content','Add-Content','Out-File','Save-SetupFile','.WriteAllText','.WriteAllBytes'
    $queue=[Collections.Generic.Queue[object]]::new()
    foreach($node in $nodes){
        if($node.node -is [Management.Automation.Language.CommandAst] -and (-not $node.command -or $node.command -match '[\\/]' -or $node.command -in $launchers)){foreach($name in $node.reads){$queue.Enqueue(@($node.owner,$name))}}
        foreach($name in @($node.sets|Where-Object {$_ -like 'env:*' -or $_ -eq 'OutputEncoding'})){$queue.Enqueue(@($null,$name))}
    }
    $seen=@{};$inputs=@{}
    while($queue.Count){
        $function,$name=$queue.Dequeue()
        if($seen.ContainsKey($function.Name+'|'+$name)){continue}
        $seen[$function.Name+'|'+$name]=$true
        $local=@($nodes|Where-Object {$_.owner -eq $function})
        $sources=@($local|Where-Object {$_.sets -contains $name -or ($_.command -in $writers -and $_.reads -contains $name)})
        $declared=if($function){@($function.Parameters)+@($function.Body.ParamBlock.Parameters)}else{@($tree.ParamBlock.Parameters)}
        $declared=@($declared|Where-Object {$_ -and $_.Name.VariablePath.UserPath -eq $name})
        foreach($parameter in $declared){$inputs[$parameter]=$function.Name+': '+(& $text $parameter)}
        if($function -and ($declared -or $name -eq 'args')){$sources+=@($nodes|Where-Object {$_.command -eq $function.Name})}
        elseif($function -and -not @($local|Where-Object {$_.sets -contains $name})){$queue.Enqueue(@($null,$name))}
        elseif(-not $function){$sources+=@($nodes|Where-Object {$_.sets -contains $name -and $_.node.Left.Extent.Text -match '^\$(script|global):'})}
        foreach($origin in $sources){
            if($null -eq $origin.command -or $origin.command -in $functions){$inputs[$origin.node]=$origin.pin}
            foreach($read in $origin.reads){$queue.Enqueue(@($origin.owner,$read))}
        }
    }
    return [pscustomobject]@{sites=@($loaders)+$sites;inputs=@($inputs.Values)}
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
$sites=@'
: . $common
: (Resolve-PathText $AppRoot).TrimEnd('\')
: [IO.File]::ReadAllText($workerScript)
: [IO.File]::ReadAllText($workerScript)
: [IO.Path]::GetFullPath($AppRoot)
: [IO.Path]::GetFullPath($AppRoot).TrimEnd('\')
: [Text.UTF8Encoding]::new($false)
: & $workerScript -Action Start -PolicyRoot $record.policyRoot -ConfirmApply
: $records.Add([pscustomobject]@{taskName='';taskPath='\';description='';userSid=$me;policyRoot=$root;enabled=$true;wasRunning=$false})
: $records.Add($item)
: $records.Add($record)
: Add-Member -NotePropertyName description -NotePropertyValue $match[0].description -Force
: ConvertTo-Json -InputObject @($records) -Depth 3
: Disable-ScheduledTask -TaskName $task.taskName -TaskPath $task.taskPath
: Disable-ScheduledTask -TaskName $task.taskName -TaskPath $task.taskPath
: Enable-ScheduledTask -TaskName $record.taskName -TaskPath $record.taskPath
: Enable-ScheduledTask -TaskName $record.taskName -TaskPath $record.taskPath
: Enable-ScheduledTask -TaskName $record.taskName -TaskPath $record.taskPath
: ForEach-Object {@{taskName=$_.taskName;taskPath=$_.taskPath;description=$_.description;userSid=$_.userSid;policyRoot=$_.policyRoot;enabled=$_.enabled;wasRunning=$false}}
: Get-Location
: Get-RooIndustriesLocalAppData
: Get-RooIndustriesLocalDataRoot
: Get-ScheduledTask -TaskName '*OptimizationSuite.ProcessRules.*' -ErrorAction SilentlyContinue
: Get-ScheduledTask -TaskName $record.taskName -TaskPath $record.taskPath -ErrorAction SilentlyContinue
: Get-ScheduledTask -TaskName $record.taskName -TaskPath $record.taskPath -ErrorAction SilentlyContinue
: Get-ScheduledTask -TaskName $record.taskName -TaskPath $record.taskPath -ErrorAction SilentlyContinue
: Get-ScheduledTask -TaskName $task.taskName -TaskPath $task.taskPath -ErrorAction SilentlyContinue
: Join-Path (Get-Location).ProviderPath $StatePath
: Join-Path (Split-Path $system -Parent) 'System32'
: Join-Path $AppRoot 'backend\bin\optimizer\Optimizer.Host.exe'
: Join-Path $AppRoot 'backend\scripts\Invoke-ProcessPolicyWorker.ps1'
: Join-Path $dataRoot 'process-rules'
: Join-Path $PSHOME 'powershell.exe'
: Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1'
: Join-Path $root 'rules'
: Join-Path $system 'schtasks.exe'
: New-Object System.Collections.Generic.List[object]
: New-Object System.Collections.Generic.List[object]
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Out-Null
: Select-Object -Unique
: Split-Path (Split-Path $PSHOME -Parent) -Parent
: Split-Path $nativeSystem -Parent
: Split-Path $PSHOME -Parent
: Split-Path $system -Parent
: Stop-ScheduledTask -TaskName $task.taskName -TaskPath $task.taskPath -ErrorAction SilentlyContinue
: Test-Path -LiteralPath (Join-Path $root 'rules')
: Test-Path -LiteralPath $common -PathType Leaf
: Test-Path -LiteralPath $hostExe
: Test-Path -LiteralPath $hostExe
: Test-Path -LiteralPath $hostExe
: Test-Path -LiteralPath $StatePath
: Test-Path -LiteralPath $StatePath
: Test-Path -LiteralPath $workerScript
: Test-Path -LiteralPath $workerScript
: Unregister-ScheduledTask -TaskName $task.taskName -TaskPath $task.taskPath -Confirm:$false
: Where-Object {$_.taskName -eq $item.taskName -and $_.taskPath -eq $item.taskPath -and $_.userSid -eq $item.userSid -and $_.policyRoot -ieq [string]$item.policyRoot}
: Where-Object {$_.trusted}
: Where-Object {$_.trusted}
: Where-Object {$_.trusted}
: Where-Object {$_.trusted}
: Where-Object {$_.trusted}
: Where-Object {$_.trusted}
: Where-Object {$_.userSid -eq $me -and [string]$_.policyRoot -ieq $root}
: Where-Object {$null -ne $_ -and $_.taskName -eq $task.taskName -and $_.taskPath -eq $task.taskPath -and $_.userSid -eq $task.userSid -and [string]$_.policyRoot -ieq $task.policyRoot}
ConvertFrom-HelperJson: [regex]::Unescape($string.Substring(1,$string.Length-2))
ConvertFrom-HelperJson: [regex]::Unescape($string.Substring(1,$string.Length-2))
ConvertFrom-HelperJson: $members[$depth].ContainsKey($name)
ConvertFrom-HelperJson: $string.Substring(1,$string.Length-2)
ConvertFrom-HelperJson: $string.Substring(1,$string.Length-2)
ConvertFrom-HelperJson: $Text.Substring($at)
ConvertFrom-HelperJson: $token.Match($Text,$at)
ConvertFrom-HelperJson: $token.Match($Text,0)
ConvertFrom-HelperJson: New-Object PSObject -Property $members[$depth]
ConvertFrom-XmlText: $Text.Replace('&lt;','<')
ConvertFrom-XmlText: $Text.Replace('&lt;','<').Replace('&gt;','>')
ConvertFrom-XmlText: $Text.Replace('&lt;','<').Replace('&gt;','>').Replace('&quot;','"')
ConvertFrom-XmlText: $Text.Replace('&lt;','<').Replace('&gt;','>').Replace('&quot;','"').Replace('&apos;',"'")
ConvertFrom-XmlText: $Text.Replace('&lt;','<').Replace('&gt;','>').Replace('&quot;','"').Replace('&apos;',"'").Replace('&amp;','&')
ConvertTo-XmlText: $Text.Replace('&','&amp;')
ConvertTo-XmlText: $Text.Replace('&','&amp;').Replace('<','&lt;')
ConvertTo-XmlText: $Text.Replace('&','&amp;').Replace('<','&lt;').Replace('>','&gt;')
ConvertTo-XmlText: $Text.Replace('&','&amp;').Replace('<','&lt;').Replace('>','&gt;').Replace('"','&quot;')
Format-HelperText: $code.ToString('x4')
Format-HelperText: $text.Replace([string][char]$code,'\u'+$code.ToString('x4'))
Format-HelperText: ConvertTo-Json -InputObject $Value -Compress
Get-CurrentUser: [Security.Principal.WindowsIdentity]::GetCurrent()
Get-CurrentUser: & (Join-Path $system 'whoami.exe') /user /fo csv /nh 2>$null
Get-CurrentUser: $parts[0].Trim('"')
Get-CurrentUser: $parts[1].Trim('"')
Get-CurrentUser: Join-Path $system 'whoami.exe'
Get-GovernorArguments: $part.Contains('"')
Get-GovernorArguments: $Text.IndexOf(' ')
Get-GovernorArguments: $Text.IndexOf('"',1)
Get-GovernorArguments: $Text.StartsWith(' ')
Get-GovernorArguments: $Text.StartsWith('"')
Get-GovernorArguments: $Text.Substring($end)
Get-GovernorArguments: $Text.Substring($end+1)
Get-GovernorArguments: $Text.Substring(0,$end)
Get-GovernorArguments: $Text.Substring(1,$end-1)
Get-GovernorArguments: $Text.TrimStart(' ')
Get-GovernorProblem: $Root.Substring(0,$Local.Length)
Get-GovernorRootVerdict: ConvertTo-Json -Compress
Get-GovernorRootVerdict: Get-Random
Get-GovernorRootVerdict: Join-Path $appRootPath 'backend\bin\optimizer\Optimizer.Host.exe'
Get-GovernorRootVerdict: Join-Path $appRootPath ('setup-verdict-'+(Get-Random))
Get-GovernorRootVerdict: Join-Path $work 'answer.json'
Get-GovernorRootVerdict: Join-Path $work 'error.txt'
Get-GovernorRootVerdict: Join-Path $work 'request.json'
Get-GovernorRootVerdict: New-Item -ItemType Directory -Path $work -ErrorAction Stop
Get-GovernorRootVerdict: Out-Null
Get-GovernorRootVerdict: Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Get-GovernorRootVerdict: Set-Content -LiteralPath $in -Value $request -Encoding UTF8
Get-GovernorRootVerdict: Start-Process @start -NoNewWindow -PassThru
Get-GovernorRootVerdict: Stop-Process -InputObject $process -Force -ErrorAction SilentlyContinue
Get-GovernorRootVerdict: Test-Path -LiteralPath $hostPath -PathType Leaf
Get-GovernorRootVerdict: Wait-Process -InputObject $process -Timeout 10 -ErrorAction SilentlyContinue
Get-GovernorRootVerdict: Wait-Process -InputObject $process -Timeout 30 -ErrorAction SilentlyContinue
Get-GovernorSources: $name.LastIndexOf('\')
Get-GovernorSources: $name.Substring($split)
Get-GovernorSources: $name.Substring(0,$split)
Get-GovernorSources: $name.TrimStart('\')
Get-GovernorSources: Get-Content -LiteralPath $definition -Raw -ErrorAction Stop
Get-GovernorSources: Get-ScheduledTask -TaskName '*OptimizationSuite.ProcessRules.*' -ErrorAction SilentlyContinue
Get-GovernorSources: Join-Path (Join-Path $nativeSystem 'Tasks') $name.TrimStart('\')
Get-GovernorSources: Join-Path $nativeSystem 'Tasks'
Get-GovernorTasks: $localPath.TrimEnd('\')
Get-GovernorTasks: Get-ChildItem -LiteralPath (Join-Path $root 'rules') -Filter '*.json' -File -ErrorAction SilentlyContinue
Get-GovernorTasks: Join-Path $root 'governor.json'
Get-GovernorTasks: Join-Path $root 'governor.json'
Get-GovernorTasks: Join-Path $root 'rules'
Get-GovernorTasks: Test-Path -LiteralPath (Join-Path $root 'governor.json')
Get-ListedGovernorNames: ([string]$_ -split '","')[0].Trim('"')
Get-ListedGovernorNames: ForEach-Object {([string]$_ -split '","')[0].Trim('"')}
Get-ListedGovernorNames: Select-Object -Unique
Get-ListedGovernorNames: Where-Object {$_ -match '^(\\[^\\]+)*\\[^\\]*OptimizationSuite\.ProcessRules\.[^\\]*$'}
Get-RawRegistryValue: [regex]::Escape($Name)
Get-RawRegistryValue: & (Join-Path $nativeSystem 'reg.exe') query $Key /v $Name 2>$null
Get-RawRegistryValue: Join-Path $nativeSystem 'reg.exe'
Get-Sid: [Security.Principal.NTAccount]::new($Account)
Get-Sid: [Security.Principal.NTAccount]::new($Account).Translate([Security.Principal.SecurityIdentifier])
Get-UserLocalFolder: (Get-Item -LiteralPath $local -Force -ErrorAction Stop).FullName.TrimEnd('\')
Get-UserLocalFolder: (Get-Item -LiteralPath $local -Force -ErrorAction Stop).FullName.TrimEnd('\')
Get-UserLocalFolder: [Environment]::GetFolderPath('UserProfile')
Get-UserLocalFolder: & (Join-Path $nativeSystem 'reg.exe') query ('HKU\'+$Sid) 2>$null
Get-UserLocalFolder: $blocked.TrimEnd('\')
Get-UserLocalFolder: $blocked.TrimEnd('\')
Get-UserLocalFolder: $key.GetValue('ProfileImagePath',$null,'DoNotExpandEnvironmentNames')
Get-UserLocalFolder: $key.GetValueKind('ProfileImagePath')
Get-UserLocalFolder: $profilePath.Replace('$','$$')
Get-UserLocalFolder: Get-Item -LiteralPath ('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\'+$Sid) -ErrorAction SilentlyContinue
Get-UserLocalFolder: Get-Item -LiteralPath $ancestor -Force -ErrorAction SilentlyContinue
Get-UserLocalFolder: Get-Item -LiteralPath $local -Force -ErrorAction Stop
Get-UserLocalFolder: Get-Item -LiteralPath $local -Force -ErrorAction Stop
Get-UserLocalFolder: Get-RooIndustriesUserFolder -Sid $Sid -Profile $profilePath
Get-UserLocalFolder: Join-Path $nativeSystem 'reg.exe'
Get-UserLocalFolder: Join-Path $profilePath 'AppData\Local'
Get-UserLocalFolder: Out-Null
Get-UserLocalFolder: Split-Path $ancestor -Parent
Get-UserLocalFolder: Split-Path $nativeSystem -Parent
Get-UserLocalFolder: Split-Path $nativeSystem -Qualifier
Get-UserLocalFolder: Test-Path -LiteralPath $local -PathType Container
Get-Workers: Get-CimInstance Win32_Process -Filter "Name='Optimizer.Host.exe'" -ErrorAction Stop
Get-Workers: Where-Object { $parts=@(Get-GovernorArguments ([string]$_.CommandLine)) $_.ExecutablePath -ieq $hostExe -and $parts.Count -eq 3 -and $parts[0] -ieq $hostExe -and $parts[1] -ceq 'policy-run' }
Invoke-Host: [Guid]::NewGuid()
Invoke-Host: [Guid]::NewGuid().ToString('N')
Invoke-Host: [IO.File]::WriteAllText($path,$json,[Text.UTF8Encoding]::new($false))
Invoke-Host: [Math]::Min(400,$reason.Length)
Invoke-Host: [Text.UTF8Encoding]::new($false)
Invoke-Host: $reason.Substring(0,[Math]::Min(400,$reason.Length))
Invoke-Host: ConvertTo-Json -Depth 5 -Compress
Invoke-Host: Join-Path $AppRoot ('setup-request-'+[Guid]::NewGuid().ToString('N'))
Invoke-Host: Join-Path $directory 'request.json'
Invoke-Host: Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
Invoke-Host: Where-Object {$_}
Invoke-Schtasks: & $schtasks @args 2>$null
Invoke-Worker: [Math]::Min(400,$reason.Length)
Invoke-Worker: & $workerScript -Action $WorkerAction -PolicyRoot $PolicyRoot -HostDirectory (Split-Path $hostExe -Parent) -ConfirmApply 2>&1
Invoke-Worker: $reason.Substring(0,[Math]::Min(400,$reason.Length))
Invoke-Worker: ForEach-Object {[string]$_}
Invoke-Worker: ForEach-Object {[string]$_}
Invoke-Worker: ForEach-Object {$_.message}
Invoke-Worker: Split-Path $hostExe -Parent
Invoke-Worker: Where-Object {$_ -is [Management.Automation.ErrorRecord]}
Invoke-Worker: Where-Object {$_ -isnot [Management.Automation.ErrorRecord]}
Invoke-Worker: Where-Object {$_}
New-AdminOnlyDirectory: [IO.Directory]::CreateDirectory($Path,$security)
New-AdminOnlyDirectory: $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])
New-AdminOnlyDirectory: $acl.GetOwner([Security.Principal.SecurityIdentifier])
New-AdminOnlyDirectory: $created.GetAccessControl()
New-AdminOnlyDirectory: $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow')))
New-AdminOnlyDirectory: $security.SetAccessRuleProtection($true,$false)
New-AdminOnlyDirectory: $security.SetOwner($administrators)
New-AdminOnlyDirectory: New-Object Security.AccessControl.DirectorySecurity
New-AdminOnlyDirectory: New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow')
New-AdminOnlyDirectory: New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'
New-AdminOnlyDirectory: New-Object Security.Principal.SecurityIdentifier $sid
New-AdminOnlyDirectory: Test-Path -LiteralPath $Path
New-AdminOnlyDirectory: Where-Object {$_.IdentityReference.Value -notin @('S-1-5-18','S-1-5-32-544')}
Read-SetupCopy: Copy-Item -LiteralPath $Path -Destination $copy
Read-SetupCopy: Get-Content -LiteralPath $copy -Raw -Encoding UTF8
Read-SetupCopy: Get-Content -LiteralPath $Path -Raw -Encoding UTF8
Read-SetupCopy: Join-Path $env:TEMP ('roo-industries-setup-'+(New-Guid)+'.json')
Read-SetupCopy: New-Guid
Read-SetupCopy: Remove-Item -LiteralPath $copy -Force -ErrorAction SilentlyContinue
Read-SetupCopy: Test-Path -LiteralPath $Path -PathType Container
Read-SetupJson: "$text".Trim()
Read-SetupJson: ConvertFrom-Json
Read-SetupJson: Read-RooIndustriesSharedText $Path
Read-Utf8File: [char]::ConvertFromUtf32($point)
Read-Utf8File: Get-Content -LiteralPath $Path -AsByteStream -Raw
Read-Utf8File: Get-Content -LiteralPath $Path -Encoding Byte -Raw
Register-OtherGovernor: . (Join-Path $AppRoot 'backend\scripts\BrandCompatibility.Common.ps1')
Register-OtherGovernor: ConvertTo-Json
Register-OtherGovernor: Join-Path $AppRoot 'backend\scripts\BrandCompatibility.Common.ps1'
Register-OtherGovernor: Join-Path $Record.policyRoot 'governor.json'
Register-OtherGovernor: Join-Path $Record.policyRoot 'worker-request.json'
Register-OtherGovernor: New-RooIndustriesElevatedTaskAction $hostExe @('policy-run',$request) (Split-Path $hostExe -Parent)
Register-OtherGovernor: New-ScheduledTaskPrincipal -UserId $Record.userSid -LogonType Interactive -RunLevel Highest
Register-OtherGovernor: New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 6
Register-OtherGovernor: New-ScheduledTaskTrigger -AtLogOn -User $Record.userSid
Register-OtherGovernor: New-ScheduledTaskTrigger -Once -At ([DateTime]::Now) -RepetitionInterval (New-TimeSpan -Minutes 1)
Register-OtherGovernor: New-TimeSpan -Minutes 1
Register-OtherGovernor: Out-Null
Register-OtherGovernor: Out-Null
Register-OtherGovernor: Register-ScheduledTask -TaskName $Record.taskName -TaskPath $Record.taskPath -Description $Record.description -Action $execute -Principal $principal -Settings $settings -Trigger @($logon,$clock) -Force
Register-OtherGovernor: Split-Path $hostExe -Parent
Register-OtherGovernor: Test-Path -LiteralPath $settingsPath
Register-Watchdog: [DateTime]::Now.AddMinutes(2)
Register-Watchdog: [DateTime]::Now.AddMinutes(2).ToString('s')
Register-Watchdog: $setup.StartTime.ToUniversalTime()
Register-Watchdog: $setup.StartTime.ToUniversalTime().ToFileTimeUtc()
Register-Watchdog: Get-CimInstance Win32_Process -Filter ('ProcessId='+$PID)
Register-Watchdog: Get-Process -Id $setupId -ErrorAction SilentlyContinue
Register-Watchdog: Join-Path (Split-Path $StatePath -Parent) 'governor-recovery.xml'
Register-Watchdog: Out-Null
Register-Watchdog: Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
Register-Watchdog: Set-Content -LiteralPath $file -Value $definition -Encoding Unicode
Register-Watchdog: Split-Path $StatePath -Parent
Register-Watchdog: Where-Object {$_.enabled}
Register-Watchdog: Where-Object {$_.enabled}
Remove-Watchdog: Out-Null
Remove-Watchdog: Out-Null
Resolve-PathText: [IO.Path]::GetFullPath($text)
Resolve-PathText: $Path.Replace('/','\')
Resolve-PathText: $text.Substring(2)
Save-Records: $Records.ToArray()
Save-Records: ConvertTo-Json -InputObject @($Records.ToArray()) -Depth 5
Save-SetupFile: [Text.UTF8Encoding]::new($false)
Save-SetupFile: [Text.UTF8Encoding]::new($false).GetBytes($Text)
Save-SetupFile: $file.Dispose()
Save-SetupFile: $file.Publish()
Save-SetupFile: $file.Stream.Write($bytes,0,$bytes.Length)
Save-SetupFile: Get-Command New-RooIndustriesTemporaryFile -ErrorAction SilentlyContinue
Save-SetupFile: New-RooIndustriesTemporaryFile $Path
Save-SetupFileByMove: & (Join-Path $nativeSystem 'cmd.exe') /d /v:off /c '%RooIndustriesSetupMove%' 2>&1
Save-SetupFileByMove: Get-Item -LiteralPath $item -Force
Save-SetupFileByMove: Get-Random
Save-SetupFileByMove: Join-Path (Split-Path $Path -Parent) ([string](Get-Random)+'.tmp')
Save-SetupFileByMove: Join-Path $nativeSystem 'cmd.exe'
Save-SetupFileByMove: New-Item -ItemType File -Path $item -ErrorAction Stop
Save-SetupFileByMove: Remove-Item -LiteralPath $item -Force -ErrorAction SilentlyContinue
Save-SetupFileByMove: Remove-Item -LiteralPath $item -Force -ErrorAction SilentlyContinue
Save-SetupFileByMove: Remove-Item Env:RooIndustriesSetupMove -ErrorAction SilentlyContinue
Save-SetupFileByMove: Set-Content -LiteralPath $item -Value $Text -Encoding UTF8 -ErrorAction Stop
Save-SetupFileByMove: Split-Path $Path -Parent
Save-SetupFileByMove: Test-Path -LiteralPath $candidate
Save-SetupFileByMove: Test-Path -LiteralPath $Path
Start-HostProcess: ($errors -join ' ').Trim()
Start-HostProcess: & $hostExe $HostAction '-' 2>&1
Start-HostProcess: & $hostExe $HostAction $Path 2>&1
Start-HostProcess: ForEach-Object {[string]$_}
Start-HostProcess: ForEach-Object {[string]$_}
Start-HostProcess: Where-Object {$_ -is [Management.Automation.ErrorRecord]}
Start-HostProcess: Where-Object {$_ -isnot [Management.Automation.ErrorRecord]}
Stop-Governor: [Diagnostics.Stopwatch]::StartNew()
Stop-Governor: [Diagnostics.Stopwatch]::StartNew()
Stop-Governor: ConvertTo-Json -Depth 5
Stop-Governor: Join-Path $Task.policyRoot 'host.json'
Stop-Governor: Join-Path $Task.policyRoot 'stop.request'
Stop-Governor: Out-Null
Stop-Governor: Start-Sleep -Milliseconds 200
Stop-Governor: Start-Sleep -Milliseconds 200
Stop-Governor: Stop-ScheduledTask -TaskName $Task.taskName -TaskPath $Task.taskPath -ErrorAction SilentlyContinue
Stop-Governor: Stop-ScheduledTask -TaskName $Task.taskName -TaskPath $Task.taskPath -ErrorAction SilentlyContinue
Stop-Governor: Stop-ScheduledTask -TaskName $Task.taskName -TaskPath $Task.taskPath -ErrorAction SilentlyContinue
Stop-Governor: Test-Path -LiteralPath $hostExe
Stop-Governor: Test-Path -LiteralPath $statePath
Stop-GovernorIdentity: [ComponentModel.Win32Exception]::new($outcome.code)
Stop-GovernorIdentity: Stop-RooIndustriesProcesses $Targets $TimeoutMilliseconds
Stop-Leftovers: [Diagnostics.Process]::GetProcessById([int]$worker.ProcessId)
Stop-Leftovers: [Diagnostics.Stopwatch]::StartNew()
Stop-Leftovers: $helpers.ToString()
Stop-Leftovers: $process.Dispose()
Stop-Leftovers: $process.Kill()
Stop-Leftovers: $process.StartTime.ToUniversalTime()
Stop-Leftovers: $process.StartTime.ToUniversalTime().ToFileTimeUtc()
Stop-Leftovers: $worker.CreationDate.ToUniversalTime()
Stop-Leftovers: $worker.CreationDate.ToUniversalTime().ToFileTimeUtc()
Stop-Leftovers: ForEach-Object {[pscustomobject]@{processId=[int]$_.ProcessId;created=$_.CreationDate;precision=10;image=$_.ExecutablePath}}
Stop-Leftovers: Get-Process -Name 'Optimizer.Host' -ErrorAction SilentlyContinue
Stop-Leftovers: Out-Null
Stop-Leftovers: Start-Sleep -Milliseconds 200
Stop-Leftovers: Where-Object {$_.failure}
Stop-Leftovers: Where-Object {$_.Path -ieq $hostExe}
Test-Alive: $process.StartTime.ToUniversalTime()
Test-Alive: $process.StartTime.ToUniversalTime().ToFileTimeUtc()
Test-Alive: $process.StartTime.ToUniversalTime().ToFileTimeUtc().ToString()
Test-Alive: Get-CimInstance Win32_Process -Filter ('ProcessId='+[int]$Identity.processId) -ErrorAction Stop
Test-Alive: Get-Process -Id ([int]$Identity.processId) -ErrorAction SilentlyContinue
Test-Alive: Invoke-CimMethod -InputObject $details -MethodName GetOwnerSid -ErrorAction Stop
Test-GovernorAction: $arguments.EndsWith('"')
Test-GovernorAction: $arguments.EndsWith('"')
Test-GovernorAction: $arguments.Substring($clean.Length,$arguments.Length-$clean.Length-1)
Test-GovernorAction: $arguments.Substring($inline.Length,$arguments.Length-$inline.Length-1)
Test-GovernorAction: $arguments.Substring(11)
Test-GovernorAction: ForEach-Object {'set '+$_+'='}
Test-GovernorAction: Split-Path $directory -Parent
Test-GovernorDotNet: ConvertFrom-Json
Test-GovernorDotNet: Get-AuthenticodeSignature -LiteralPath $Executable -ErrorAction Stop
Test-GovernorDotNet: Get-Content -LiteralPath (Join-Path $HostDirectory 'Optimizer.Host.runtimeconfig.json') -Raw -ErrorAction Stop
Test-GovernorDotNet: Get-Item -LiteralPath $Executable -ErrorAction Stop
Test-GovernorDotNet: Join-Path $HostDirectory 'Optimizer.Host.runtimeconfig.json'
Test-GovernorDotNet: Split-Path $Executable -Leaf
Test-GovernorDotNet: Where-Object {$_.name -eq 'Microsoft.NETCore.App' -and $_.version -is [string] -and $_.version}
Test-GovernorRootMarker: Test-Path -LiteralPath $Root -PathType Container
Test-SetupTemporary: Get-Content -LiteralPath $Item -Raw -Encoding UTF8
Test-SetupTemporary: Get-Item -LiteralPath $Item -Force -ErrorAction SilentlyContinue
Test-StartsWith: $Text.Substring(0,$Prefix.Length)
Write-Log: [DateTime]::UtcNow.ToString('o')
Write-Log: Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
Write-Log: Write-Host $line
'@ -split '\r?\n'
$found=Get-SetupCallSites $source
$changed=@(Compare-Object $sites $found.sites -CaseSensitive|ForEach-Object {$_.SideIndicator+' '+$_.InputObject})
Check ($changed.Count -eq 0) ('Setup makes only the calls it makes today, each with its operator, receiver and arguments in full: '+($changed -join ', '))
$planted=(Get-SetupCallSites ($source.Replace($reader,$reader+"`n    Import-Module .\setup.psm1"))).sites
Check ($planted -contains 'Read-SetupJson: Import-Module .\setup.psm1') 'The command audit notices a module import inside an approved function'
$inputs=@'
: [int]$SetupProcessId=0
: [Parameter(Mandatory=$true)][string]$AppRoot
: [string]$StatePath=''
: [string]$VerdictHost=''
: $AppRoot=[IO.Path]::GetFullPath($AppRoot).TrimEnd('\')
: $appRootPath=(Resolve-PathText $AppRoot).TrimEnd('\')
: $common=Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1'
: $env:PSModulePath=$PSHOME+'\Modules'
: $env:SystemRoot=Split-Path $nativeSystem -Parent
: $env:windir=$env:SystemRoot
: $hostExe=Join-Path $AppRoot 'backend\bin\optimizer\Optimizer.Host.exe'
: $me=(Get-CurrentUser).sid
: $nativeSystem=Join-Path (Split-Path $system -Parent) 'System32'
: $OutputEncoding=[Text.UTF8Encoding]::new($false)
: $powershell=Join-Path $PSHOME 'powershell.exe'
: $record.wasRunning=$stopped.wasRunning
: $record=[pscustomobject][ordered]@{taskName=$task.taskName;taskPath=$task.taskPath;description=$task.description;userSid=$task.userSid;policyRoot=$task.policyRoot;enabled=$task.enabled;wasRunning=$false}
: $records=@($tasks|ForEach-Object {@{taskName=$_.taskName;taskPath=$_.taskPath;description=$_.description;userSid=$_.userSid;policyRoot=$_.policyRoot;enabled=$_.enabled;wasRunning=$false}})
: $records=New-Object System.Collections.Generic.List[object]
: $records=New-Object System.Collections.Generic.List[object]
: $schtasks=Join-Path $system 'schtasks.exe'
: $StatePath=Join-Path (Get-Location).ProviderPath $StatePath
: $stopped=Stop-Governor $task
: $system=Split-Path (Split-Path $PSHOME -Parent) -Parent
: $tasks=@(Get-GovernorTasks|Where-Object {$_.trusted})
: $tasks=@(Get-GovernorTasks|Where-Object {$_.trusted})
: $watchdog='RooIndustriesOptimizationSuite.GovernorSetupWatchdog'
: $workerScript=Join-Path $AppRoot 'backend\scripts\Invoke-ProcessPolicyWorker.ps1'
: foreach($record in $records)
: foreach($task in @(Get-GovernorTasks|Where-Object {$_.trusted}))
: foreach($task in $tasks)
: foreach($task in $tasks)
: foreach($task in $tasks)
: foreach($task in $tasks)
: Get-UserLocalFolder $me
: Get-UserLocalFolder $me
: Invoke-Host 'timer-refresh-installed' ''
: Invoke-Host 'timer-remove-installed' ''
: Invoke-Schtasks /Change /TN ($task.taskPath+$task.taskName) /DISABLE
: Invoke-Schtasks /Change /TN ($task.taskPath+$task.taskName) /DISABLE
: Invoke-Schtasks /Change /TN ($task.taskPath+$task.taskName) /ENABLE
: Invoke-Schtasks /Delete /TN ($task.taskPath+$task.taskName) /F
: Invoke-Schtasks /End /TN ($task.taskPath+$task.taskName)
: Invoke-Schtasks /End /TN ($task.taskPath+$task.taskName)
: Invoke-Worker 'Remove' $task.policyRoot
: Invoke-Worker 'Sync' $record.policyRoot
: Register-OtherGovernor $record
: Save-SetupFile $StatePath (ConvertTo-Json -InputObject @($records) -Depth 3)
: Stop-Governor $task
: Stop-Governor $task
: Stop-Leftovers @()
: Stop-Leftovers $tasks
: Test-WatchdogRegistered $tasks
: Test-WatchdogRegistered $tasks
Get-GovernorProblem: [string]$Root
Get-GovernorProblem: $Parts
Get-GovernorProblem: Test-GovernorRootMarker $Root $Parts[1]
Get-GovernorRootVerdict: [string]$Root
Get-GovernorRootVerdict: [string]$Sid
Get-GovernorRootVerdict: $hostPath=if($VerdictHost){$VerdictHost}else{Join-Path $appRootPath 'backend\bin\optimizer\Optimizer.Host.exe'}
Get-GovernorRootVerdict: $in=Join-Path $work 'request.json'
Get-GovernorRootVerdict: $out=Join-Path $work 'answer.json'
Get-GovernorRootVerdict: $request=@{schemaVersion=1;repoRoot=$appRootPath;policyRoot=$Root;userSid=$Sid}|ConvertTo-Json -Compress
Get-GovernorRootVerdict: $start+=@{RedirectStandardOutput=$out;RedirectStandardError=(Join-Path $work 'error.txt')}
Get-GovernorRootVerdict: $start=@{FilePath=$hostPath;ArgumentList=@('governor-root-verdict','-');RedirectStandardInput=$in}
Get-GovernorRootVerdict: $work=Join-Path $appRootPath ('setup-verdict-'+(Get-Random))
Get-GovernorSources: foreach($name in @(Get-ListedGovernorNames))
Get-GovernorSources: Invoke-Schtasks /Query /TN $name /XML
Get-GovernorTasks: $local=if($localPath){$localPath.TrimEnd('\')+'\'}else{$null}
Get-GovernorTasks: $localPath=if($sid){Get-UserLocalFolder $sid}else{''}
Get-GovernorTasks: $parts=@([string]$task.description -split ' \| ',3)
Get-GovernorTasks: $root=if($parts.Count -eq 3){Resolve-PathText $parts[2]}else{''}
Get-GovernorTasks: $sid=if($parts.Count -eq 3 -and $parts[1] -match '^S-1-[0-9]+(-[0-9]+)+$'){$parts[1]}else{''}
Get-GovernorTasks: foreach($task in @(Get-GovernorSources))
Get-GovernorTasks: Get-GovernorProblem $task $parts $root $local
Get-GovernorTasks: Get-UserLocalFolder $sid
Get-ListedGovernorNames: Invoke-Schtasks /Query /FO CSV /NH
Get-RawRegistryValue: [string]$Key
Get-RawRegistryValue: [string]$Name
Get-UserLocalFolder: [string]$Sid
Get-UserLocalFolder: Get-RawRegistryValue 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion' 'ProgramFilesDir (x86)'
Get-UserLocalFolder: Get-RawRegistryValue 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion' 'ProgramFilesDir'
Get-UserLocalFolder: Get-RawRegistryValue ('HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\'+$Sid) 'ProfileImagePath'
Get-UserLocalFolder: Get-RawRegistryValue ('HKU\'+$Sid+'\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders') 'Local AppData'
Invoke-Host: [hashtable]$Extra=@{}
Invoke-Host: [string]$HostAction
Invoke-Host: [string]$PolicyRoot
Invoke-Host: $directory=New-AdminOnlyDirectory (Join-Path $AppRoot ('setup-request-'+[Guid]::NewGuid().ToString('N')))
Invoke-Host: $json=$request|ConvertTo-Json -Depth 5 -Compress
Invoke-Host: $path=Join-Path $directory 'request.json'
Invoke-Host: $request[$key]=$Extra[$key]
Invoke-Host: $request=@{schemaVersion=1;repoRoot=$AppRoot;policyRoot=$PolicyRoot;confirm=$true}
Invoke-Host: foreach($key in $Extra.Keys)
Invoke-Host: Start-HostProcess $HostAction '' $path
Invoke-Host: Start-HostProcess $HostAction $json ''
Invoke-Worker: [string]$PolicyRoot
Invoke-Worker: [string]$WorkerAction
Register-OtherGovernor: $clock=New-ScheduledTaskTrigger -Once -At ([DateTime]::Now) -RepetitionInterval (New-TimeSpan -Minutes 1)
Register-OtherGovernor: $execute=New-RooIndustriesElevatedTaskAction $hostExe @('policy-run',$request) (Split-Path $hostExe -Parent)
Register-OtherGovernor: $logon.Repetition=$clock.Repetition
Register-OtherGovernor: $logon=New-ScheduledTaskTrigger -AtLogOn -User $Record.userSid
Register-OtherGovernor: $paused=(Test-Path -LiteralPath $settingsPath) -and [bool](Read-SetupJson $settingsPath).paused
Register-OtherGovernor: $principal=New-ScheduledTaskPrincipal -UserId $Record.userSid -LogonType Interactive -RunLevel Highest
Register-OtherGovernor: $Record
Register-OtherGovernor: $request=Join-Path $Record.policyRoot 'worker-request.json'
Register-OtherGovernor: $settings.Enabled=([bool]$Record.enabled -and -not $paused)
Register-OtherGovernor: $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 6
Register-OtherGovernor: $settingsPath=Join-Path $Record.policyRoot 'governor.json'
Register-OtherGovernor: Invoke-Host 'policy-secure' $Record.policyRoot @{userSid=$Record.userSid}
Register-OtherGovernor: Save-SetupFile $request (@{schemaVersion=1;repoRoot=$AppRoot;policyRoot=$Record.policyRoot;confirm=$true}|ConvertTo-Json)
Register-Watchdog: $actions+='<Exec><Command>'+(ConvertTo-XmlText $powershell)+'</Command><Arguments>'+(ConvertTo-XmlText ('-NoProfile -NonInteractive -Command "'+$wait+'"'))+'</Arguments></Exec>'
Register-Watchdog: $actions+='<Exec><Command>'+(ConvertTo-XmlText $schtasks)+'</Command><Arguments>'+(ConvertTo-XmlText ('/Change /TN "'+$task.taskPath+$task.taskName+'" /ENABLE'))+'</Arguments></Exec>'
Register-Watchdog: $actions+='<Exec><Command>'+(ConvertTo-XmlText $schtasks)+'</Command><Arguments>'+(ConvertTo-XmlText ('/Delete /TN "\'+$watchdog+'" /F'))+'</Arguments></Exec>'
Register-Watchdog: $actions=''
Register-Watchdog: $created=$setup.StartTime.ToUniversalTime().ToFileTimeUtc()
Register-Watchdog: $definition='<?xml version="1.0" encoding="UTF-16"?><Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task"><RegistrationInfo><Description>Roo Industries Governor setup recovery</Description></RegistrationInfo><Triggers>'+$triggers+'</Triggers><Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals><Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries><StartWhenAvailable>true</StartWhenAvailable><ExecutionTimeLimit>PT3H</ExecutionTimeLimit><Enabled>true</Enabled></Settings><Actions Context="Author">'+$actions+'</Actions></Task>'
Register-Watchdog: $file=Join-Path (Split-Path $StatePath -Parent) 'governor-recovery.xml'
Register-Watchdog: $setup=$null
Register-Watchdog: $setup=Get-Process -Id $setupId -ErrorAction SilentlyContinue
Register-Watchdog: $setupId=[int](Get-CimInstance Win32_Process -Filter ('ProcessId='+$PID)).ParentProcessId
Register-Watchdog: $setupId=$SetupProcessId
Register-Watchdog: $setupId=0
Register-Watchdog: $Tasks
Register-Watchdog: $triggers+='<TimeTrigger><StartBoundary>'+[DateTime]::Now.AddMinutes(2).ToString('s')+'</StartBoundary><Enabled>true</Enabled></TimeTrigger>'
Register-Watchdog: $triggers='<BootTrigger><Enabled>true</Enabled></BootTrigger>'
Register-Watchdog: $wait='$p=Get-Process -Id '+$setupId+' -ErrorAction SilentlyContinue;if($p -and $p.StartTime.ToUniversalTime().ToFileTimeUtc() -eq '+$created+'){Wait-Process -InputObject $p -ErrorAction SilentlyContinue}'
Register-Watchdog: foreach($task in @($Tasks|Where-Object {$_.enabled}))
Register-Watchdog: Invoke-Schtasks /Create /TN ('\'+$watchdog) /XML $file /F
Remove-Watchdog: Invoke-Schtasks /Delete /TN ('\'+$watchdog) /F
Remove-Watchdog: Invoke-Schtasks /Query /TN ('\'+$watchdog)
Start-HostProcess: [string]$HostAction
Start-HostProcess: [string]$Json
Start-HostProcess: [string]$Path
Stop-Governor: $request=[ordered]@{owner=[ordered]@{machine=[string]$state.owner.machine;userSid=[string]$state.owner.userSid};host=$state.host}
Stop-Governor: $state=if(Test-Path -LiteralPath $statePath){Read-SetupJson $statePath}else{$null}
Stop-Governor: $statePath=Join-Path $Task.policyRoot 'host.json'
Stop-Governor: $Task
Stop-Governor: Invoke-Host 'policy-status' $Task.policyRoot
Stop-Governor: Invoke-Host 'policy-status' $Task.policyRoot
Stop-Governor: Invoke-Host 'policy-stop' $Task.policyRoot
Stop-Governor: Invoke-Host 'policy-summary' $Task.policyRoot
Stop-Governor: Save-SetupFile (Join-Path $Task.policyRoot 'stop.request') ($request|ConvertTo-Json -Depth 5)
Stop-Leftovers: $Tasks
Stop-Leftovers: foreach($task in @($Tasks))
Stop-Leftovers: Invoke-Schtasks /End /TN ($task.taskPath+$task.taskName)
Test-GovernorRootMarker: [string]$Root
Test-GovernorRootMarker: [string]$Sid
Test-GovernorRootMarker: Get-GovernorRootVerdict $Root $Sid
Test-WatchdogRegistered: $Tasks
Test-WatchdogRegistered: Register-Watchdog $Tasks
'@ -split '\r?\n'
$changed=@(Compare-Object $inputs $found.inputs -CaseSensitive|ForEach-Object {$_.SideIndicator+' '+$_.InputObject})
Check ($changed.Count -eq 0) ('Setup feeds its launches, the files they read and its task actions only from the values it sets today: '+($changed -join ', '))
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
    $incoming=" -VerdictHost '"+(Join-Path $incomingDirectory 'Optimizer.Host.exe')+"'"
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
    Unregister-ScheduledTask -TaskName $watchdog -Confirm:$false -ErrorAction SilentlyContinue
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
