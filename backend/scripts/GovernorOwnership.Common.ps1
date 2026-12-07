. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
$script:RooIndustriesGovernorManaged='Managed by the governor'
$script:RooIndustriesGovernorOwnership=$null
$script:RooIndustriesGovernorOwnershipFailedAtUtc=[DateTime]::MinValue
$script:RooIndustriesGovernorOwnershipLoggedAtUtc=[DateTime]::MinValue
$script:RooIndustriesGovernorDamagedLoggedAtUtc=[DateTime]::MinValue
$script:RooIndustriesGovernorAllControls=@('cpuPriority','affinity','cpuSets','ioPriority','gpuPriority','memoryPriority','executionQoS','priorityBoost')
$script:RooIndustriesProcessOperationPreview=$null

$script:RooIndustriesGovernorLogExceptions=@('Other','IOException','FileNotFoundException','DirectoryNotFoundException','PathTooLongException','DriveNotFoundException','EndOfStreamException',
    'UnauthorizedAccessException','InvalidDataException','JsonException','InvalidOperationException','ArgumentException','ArgumentNullException',
    'ArgumentOutOfRangeException','FormatException','NotSupportedException','TimeoutException','OverflowException','Win32Exception','COMException',
    'ObjectDisposedException','OperationCanceledException','KeyNotFoundException','NullReferenceException','OutOfMemoryException','AbandonedMutexException',
    'ControlReadException')
$script:RooIndustriesGovernorLogReasons=@('UnsupportedVersion','OtherOwner','OutsideOperations','MixedOperations','UnknownControl','UnknownStatus','NoUserSid','EmptyDocument','DuplicateMember','NameMismatch',
    'IncompleteRule','OpaqueCpuSets','NoAffinityTopology','RealtimeCpuPriority','RealtimeGpuPriority','NoQosState','UnknownPowerBits','DefaultWithSelector','UnknownSelection',
    'NoSelectionTopology','NoProcessors','RepeatedProcessor','ProcessorsWithoutLogical','SelectionPlacement','NoEnabledState','InvalidCpuPriority','NoAffinity','ZeroAffinity',
    'NoCpuSets','RepeatedCpuSet','IoPriorityRange','GpuPriorityRange','MemoryPriorityRange','StillFinishing','ReviewedBytesChanged','IncompleteSessionState','SessionSourceChanged',
    'NoSessionIdentity','IncompleteSessionPreview','UnknownSessionControl','UnsupportedGameImage','LauncherDefaultsDisagree','LauncherDefaultsChanged','IdentityChanged',
    'NoLaunchFileName','LaunchIoPriorityRange','LaunchMemoryPriorityRange','NoAffinityEvidence','AffinityOutsideGroup','LauncherPathEscaped','NoGameIdentity',
    'IncompleteGameFields','UnreviewedControl','OriginalUnknown','NoApplyReadback','RecoveryPathEscaped','StatusDisagrees','SnapshotFailed',
    'TemporaryReplaced','PrivilegeNotRestored')

function New-RooIndustriesGovernorProblem([string]$Message,[string]$Reason) {
    $problem=[IO.InvalidDataException]::new($Message)
    $problem.Data['GovernorReason']=$Reason
    return $problem
}

function ConvertTo-RooIndustriesGovernorFailure([Exception]$Exception) {
    while($Exception -is [Management.Automation.MethodInvocationException] -and $Exception.InnerException){$Exception=$Exception.InnerException}
    $reason=$null
    for($tagged=$Exception;$tagged -and -not $reason;$tagged=$tagged.InnerException){if($tagged.Data['GovernorReason'] -cin $script:RooIndustriesGovernorLogReasons){$reason=$tagged.Data['GovernorReason']}}
    for($inner=$Exception.InnerException;$inner;$inner=$inner.InnerException){if($inner -is [IO.IOException] -or $inner -is [UnauthorizedAccessException] -or $inner -is [ComponentModel.Win32Exception]){$Exception=$inner}}
    $type=$Exception.GetType()
    while($type.Name -cnotin $script:RooIndustriesGovernorLogExceptions -and $type.BaseType){$type=$type.BaseType}
    $failure=[ordered]@{exception=$(if($type.Name -cin $script:RooIndustriesGovernorLogExceptions){$type.Name}else{'Other'});hResult=$Exception.HResult}
    if($Exception -is [ComponentModel.Win32Exception]){$failure.win32Error=$Exception.NativeErrorCode}
    elseif((($Exception.HResult -shr 16) -band 0xFFFF) -eq 0x8007){$failure.win32Error=$Exception.HResult -band 0xFFFF}
    if($reason){$failure.reason=$reason}
    return $failure
}

function Add-RooIndustriesGovernorFailure($Failures,[Exception]$Exception) {
    $failure=ConvertTo-RooIndustriesGovernorFailure $Exception
    $key=$failure|ConvertTo-Json -Compress
    if($Failures.Contains($key)){$Failures[$key]['count']++}else{$failure['count']=1;$Failures[$key]=$failure}
}

function New-RooIndustriesGovernorJsonProblem([Exception]$Exception) {
    if(-not ('RooIndustriesGovernor.JsonException' -as [type])){Add-Type -TypeDefinition 'namespace RooIndustriesGovernor { public class JsonException : System.Exception { public JsonException(string message, System.Exception inner) : base(message, inner) {} } }'}
    return [RooIndustriesGovernor.JsonException]::new($Exception.Message,$Exception)
}

function Write-RooIndustriesGovernorOwnershipLog([string]$Kind,$Record) {
    $root=Join-Path (Get-RooIndustriesLocalDataRoot) 'process-rules'
    if(-not (Test-Path -LiteralPath $root)){return}
    $path=Join-Path $root 'logs\governor.log'
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($true){
        try {
            [IO.Directory]::CreateDirectory((Split-Path $path -Parent))|Out-Null
            $stream=[IO.FileStream]::new($path,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
            try {
                if($stream.Length -gt 262144){
                    try {
                        if(-not ('RooIndustriesGovernorLogFile' -as [type])){Add-Type -TypeDefinition 'public static class RooIndustriesGovernorLogFile { [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode, SetLastError=true)] public static extern bool MoveFileEx(string from, string to, int flags); }'}
                        if([RooIndustriesGovernorLogFile]::MoveFileEx($path,$path+'.1',1)){continue}
                    } catch {}
                }
                $lead=''
                if($stream.Length -gt 0){$stream.Position=$stream.Length-1;if($stream.ReadByte() -ne 10){$lead=[Environment]::NewLine}}
                $stream.Position=$stream.Length
                $bytes=[Text.UTF8Encoding]::new($false).GetBytes($lead+[DateTime]::UtcNow.ToString('o')+' '+$Kind+': '+($Record|ConvertTo-Json -Compress -Depth 4)+[Environment]::NewLine)
                $stream.Write($bytes,0,$bytes.Length)
            } finally {$stream.Dispose()}
            return
        } catch {
            $failure=$_.Exception
            while($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException){$failure=$failure.InnerException}
            if($failure.HResult -notin @(0x80070020,0x80070021) -or $clock.ElapsedMilliseconds -ge 2000){return}
            Start-Sleep -Milliseconds 20
        }
    }
}

function Assert-RooIndustriesGovernorRuleText([string]$Text) {
    $found=[regex]::Matches($Text,'\G(?:[ \t\r\n]+|[{}\[\]:,]|"(?:[^"\\\x00-\x1F]|\\(?:["\\/bfnrt]|u[0-9A-Fa-f]{4}))*"|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?|true|false|null)')
    $tokens=@($found|ForEach-Object {$_.Value}|Where-Object {$_.Trim(" `t`r`n")})
    $state=@{at=0;version=$null;objects=[Collections.Generic.List[object]]::new()}
    function Read-RooIndustriesGovernorJsonValue([int]$Depth) {
        $token=$tokens[$state.at];$state.at++
        if($token -cnotin @('[','{')){if($null -eq $token -or $token -cin @(']','}',':',',')){throw 'value'};return $token}
        if($Depth -gt 64){throw 'depth'}
        $close=if($token -ceq '['){']'}else{'}'}
        $names=[Collections.Generic.List[string]]::new()
        if($tokens[$state.at] -ceq $close){$state.at++}
        else {
            do {
                if($close -ceq '}'){
                    $name=[string]$tokens[$state.at]
                    if(-not $name.StartsWith('"') -or $tokens[$state.at+1] -cne ':'){throw 'member'}
                    $state.at+=2
                    $name=[regex]::Unescape($name.Substring(1,$name.Length-2))
                    $names.Add($name)
                }
                $value=Read-RooIndustriesGovernorJsonValue ($Depth+1)
                if($Depth -eq 1 -and $close -ceq '}' -and $name -ceq 'schemaVersion'){$state.version=$value}
                $next=$tokens[$state.at];$state.at++
            } while($next -ceq ',')
            if($next -cne $close){throw 'close'}
        }
        if($close -ceq '}'){$state.objects.Add($names)}
        return $token
    }
    try {
        $root=Read-RooIndustriesGovernorJsonValue 1
        if($state.at -ne $tokens.Count -or ($found|Measure-Object -Property Length -Sum).Sum -ne $Text.Length){throw 'rest'}
    } catch {throw (New-RooIndustriesGovernorJsonProblem ([FormatException]::new('The saved rule is not valid JSON.')))}
    if($root -ceq '{' -and $state.version -cne '1'){throw (New-RooIndustriesGovernorProblem 'The saved rule is from another version.' 'UnsupportedVersion')}
    foreach($comparer in @([StringComparer]::Ordinal,[StringComparer]::OrdinalIgnoreCase)){
        foreach($names in $state.objects){
            $seen=[Collections.Generic.HashSet[string]]::new($comparer)
            foreach($name in $names){
                if($seen.Add($name)){continue}
                if($comparer -eq [StringComparer]::Ordinal){throw (New-RooIndustriesGovernorProblem 'The saved rule repeats a member.' 'DuplicateMember')}
                throw (New-RooIndustriesGovernorJsonProblem ([FormatException]::new('The saved rule has members that differ only in letter case.')))
            }
        }
    }
}

function Read-RooIndustriesGovernorJson {
    param([string]$Path,[int]$Budget,[Diagnostics.Stopwatch]$Clock,[bool]$RetryContent=$false,[switch]$Versioned)
    while($true){
        $text=$null;$failure=$null;$content=$false
        try {
            $stream=[IO.FileStream]::new($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try {$text=[IO.StreamReader]::new($stream,[Text.UTF8Encoding]::new($false),$true).ReadToEnd()} finally {$stream.Dispose()}
        } catch {
            $failure=$_.Exception
            while($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException){$failure=$failure.InnerException}
        }
        if($null -eq $failure){
            try {
                if($Versioned){Assert-RooIndustriesGovernorRuleText $text.TrimStart([char]0xfeff)}
                try {$data=$text.TrimStart([char]0xfeff)|ConvertFrom-Json -ErrorAction Stop}
                catch {if($_.Exception.GetType() -ne [ArgumentException]){throw};throw (New-RooIndustriesGovernorJsonProblem $_.Exception)}
                if($null -eq $data){throw (New-RooIndustriesGovernorProblem 'The file holds no JSON value.' 'EmptyDocument')}
                return [pscustomobject]@{state='read';data=$data;message=$null;failure=$null;objectRoot=$text.TrimStart([char]0xfeff).TrimStart().StartsWith('{',[StringComparison]::Ordinal)}
            } catch {$failure=$_.Exception;$content=$true}
        }
        if($failure -is [IO.FileNotFoundException] -or $failure -is [IO.DirectoryNotFoundException]){return [pscustomobject]@{state='missing';data=$null;message=$failure.Message;failure=$failure}}
        $expired=$Clock.ElapsedMilliseconds -ge $Budget
        if($content -and (-not $RetryContent -or $expired)){return [pscustomobject]@{state='damaged';data=$null;message=$failure.Message;failure=$failure}}
        if($expired){return [pscustomobject]@{state='unreadable';data=$null;message=$failure.Message;failure=$failure}}
        Start-Sleep -Milliseconds 50
    }
}

function Get-RooIndustriesProcessOperationDirectories {
    param([string]$Path)
    try {
        $attributes = [IO.File]::GetAttributes($Path)
        if (($attributes -band [IO.FileAttributes]::Directory) -eq 0) { throw [IO.InvalidDataException]::new('The saved operations path is not a directory.') }
        foreach ($directory in [IO.Directory]::EnumerateDirectories($Path)) { [IO.DirectoryInfo]::new($directory) }
    } catch {
        $failure = $_.Exception
        while ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
        if ($failure -is [IO.FileNotFoundException] -or $failure -is [IO.DirectoryNotFoundException]) { return }
        throw $failure
    }
}

function New-RooIndustriesDamagedOperation([string]$Path, [string]$Reason) {
    $data = (Get-RooIndustriesLocalDataRoot).TrimEnd([char[]]'\/')
    $shown = if ($Path.StartsWith($data, [StringComparison]::OrdinalIgnoreCase)) { $Path.Substring($data.Length).TrimStart([char[]]'\/') } else { $Path }
    return [IO.InvalidDataException]::new('A saved change file is damaged: ' + $shown + ' (' + $Reason + ').')
}

function Get-RooIndustriesProcessOperationJournals {
    $journals = New-Object System.Collections.Generic.List[string]
    $root = Join-Path (Get-RooIndustriesLocalDataRoot) 'operations'
    foreach ($operation in @(Get-RooIndustriesProcessOperationDirectories $root)) {
        if ($operation.Name -like 'process-*') {
            $journals.Add((Join-Path $operation.FullName 'journal.json')) | Out-Null
        } elseif ($operation.Name -like 'game-session-*') {
            $session = Join-Path $operation.FullName 'session'
            $journals.Add((Join-Path $session 'launcher-journal.json')) | Out-Null
            foreach ($instance in @(Get-RooIndustriesProcessOperationDirectories (Join-Path $session 'games'))) {
                foreach ($field in @(Get-RooIndustriesProcessOperationDirectories $instance.FullName)) {
                    $journals.Add((Join-Path $field.FullName 'journal.json')) | Out-Null
                }
            }
        }
    }
    return @($journals.ToArray())
}

function Read-RooIndustriesProcessOperationReleases {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $releases = New-Object System.Collections.Generic.List[object]
    try { $journals = @(Get-RooIndustriesProcessOperationJournals) } catch { return @() }
    foreach ($path in $journals) {
        try {
            $read = Read-RooIndustriesGovernorJson $path 800 $clock $true
            if ($read.state -ne 'read' -or -not $read.objectRoot -or $read.data -isnot [pscustomobject]) { continue }
            $journal = $read.data
            $identity = if ($journal.preview -is [pscustomobject]) { $journal.preview.identity } else { $null }
            $created = 0L
            if ($identity -isnot [pscustomobject] -or ($identity.processId -isnot [int] -and $identity.processId -isnot [long]) -or
                $identity.creationTimeFileTimeUtc -isnot [string] -or -not [long]::TryParse($identity.creationTimeFileTimeUtc, [ref]$created)) { continue }
            foreach ($change in @(@($journal.changes) | Where-Object { $_ -is [pscustomobject] -and $_.status -ceq 'restored' -and $_.name -is [string] -and $null -ne $_.PSObject.Properties['released'] })) {
                $control = switch -CaseSensitive ($change.name) { 'priorityClass' { 'cpuPriority' } 'affinityMask' { 'affinity' } default { $change.name } }
                foreach ($claim in @($change.released)) {
                    if ($claim -is [pscustomobject] -and $claim.feature -is [string] -and $claim.record -is [string] -and $claim.record) {
                        $releases.Add([pscustomobject]@{ processId = [long]$identity.processId; creationTimeFileTimeUtc = $created; control = $control; feature = $claim.feature; original = $claim.original; record = $claim.record }) | Out-Null
                    }
                }
            }
        } catch { continue }
    }
    return @($releases.ToArray())
}

function Read-RooIndustriesProcessOperationOwnership {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $claims = New-Object System.Collections.Generic.List[object]
    foreach ($path in @(Get-RooIndustriesProcessOperationJournals)) {
        $read = Read-RooIndustriesGovernorJson $path 800 $clock $true
        if ($read.state -eq 'missing') { continue }
        if ($read.state -ne 'read') { throw (New-RooIndustriesDamagedOperation $path ('it could not be read: ' + $read.message)) }
        $journal = $read.data
        if (-not $read.objectRoot -or $journal -isnot [pscustomobject] -or ($journal.schemaVersion -isnot [int] -and $journal.schemaVersion -isnot [long]) -or $journal.schemaVersion -ne 1 -or
            $journal.status -isnot [string] -or $journal.status -cnotin @('applying','applied','needsReconciliation','restored','expired')) {
            throw (New-RooIndustriesDamagedOperation $path 'unknown schema or state')
        }
        if ($journal.status -cin @('restored','expired')) { continue }
        if ($journal.changes -isnot [array] -or $journal.preview -isnot [pscustomobject] -or $journal.preview.identity -isnot [pscustomobject]) {
            throw (New-RooIndustriesDamagedOperation $path 'no complete identity or change list')
        }
        $identity = $journal.preview.identity
        $creation = 0L
        $processId = $identity.processId
        $executable = $identity.executablePath
        if (($processId -isnot [int] -and $processId -isnot [long]) -or $processId -le 0 -or $processId -gt [int]::MaxValue -or
            $identity.creationTimeFileTimeUtc -isnot [string] -or -not [long]::TryParse($identity.creationTimeFileTimeUtc, [ref]$creation) -or $creation -le 0 -or
            $executable -isnot [string] -or [string]::IsNullOrWhiteSpace($executable) -or -not [IO.Path]::IsPathRooted($executable) -or
            ([IO.Path]::DirectorySeparatorChar -eq '\' -and $executable -notmatch '^(?:[A-Za-z]:[\\/]|\\\\[^\\]+\\[^\\]+(?:\\|$))')) {
            throw (New-RooIndustriesDamagedOperation $path 'invalid process identity')
        }
        $attempted = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($change in $journal.changes) {
            if ($change -isnot [pscustomobject] -or $change.name -isnot [string] -or $change.status -isnot [string] -or
                $change.status -cnotin @('pending','unchanged','applyIntent','applied','restoreIntent','restored','leftAsSet')) {
                throw (New-RooIndustriesDamagedOperation $path 'unknown change state')
            }
            $control = switch -CaseSensitive ($change.name) { 'priorityClass' { 'cpuPriority' } 'affinityMask' { 'affinity' } default { $change.name } }
            if ($script:RooIndustriesGovernorAllControls -cnotcontains $control) { throw (New-RooIndustriesDamagedOperation $path 'unknown control') }
            if ($change.status -cin @('applyIntent','applied','restoreIntent') -or ($change.status -ceq 'pending' -and $journal.status -ceq 'applying')) {
                [void]$attempted.Add($control)
            }
        }
        $claims.Add([pscustomobject]@{ processId = [int]$processId; creationTimeFileTimeUtc = $creation; controls = @($attempted) }) | Out-Null
    }
    return [pscustomobject]@{ claims = @($claims.ToArray()); failure = $null }
}

function Get-RooIndustriesProcessOperationControls {
    param([System.Diagnostics.Process]$Process, [switch]$ForPreview)
    if ($null -eq $Process) { throw [IO.InvalidDataException]::new('The live process identity could not be read.') }
    if ($ForPreview) {
        if ($null -eq $script:RooIndustriesProcessOperationPreview) {
            try { $script:RooIndustriesProcessOperationPreview = Read-RooIndustriesProcessOperationOwnership }
            catch { $script:RooIndustriesProcessOperationPreview = [pscustomobject]@{ claims = @(); failure = $_.Exception } }
        }
        $snapshot = $script:RooIndustriesProcessOperationPreview
    } else {
        $snapshot = Read-RooIndustriesProcessOperationOwnership
    }
    if ($null -ne $snapshot.failure) { throw $snapshot.failure }
    $owned = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($claim in $snapshot.claims) {
        if ($claim.processId -ne $Process.Id) { continue }
        $liveCreation = $Process.StartTime.ToUniversalTime().ToFileTimeUtc()
        if ($liveCreation -le 0) { throw [IO.InvalidDataException]::new('The live process identity could not be read.') }
        if ($claim.creationTimeFileTimeUtc -ne $liveCreation) { continue }
        foreach ($control in $claim.controls) { [void]$owned.Add($control) }
    }
    return @($owned)
}

function Get-RooIndustriesGovernorOwnership {
    $now=[DateTime]::UtcNow
    $cached=$script:RooIndustriesGovernorOwnership
    if($null -ne $cached -and ($now-$cached.readAtUtc).TotalMilliseconds -lt 1000 -and ($now-$cached.readAtUtc).TotalMilliseconds -ge 0){return $cached}
    $root=Join-Path (Get-RooIndustriesLocalDataRoot) 'process-rules'
    $sinceFailure=($now-$script:RooIndustriesGovernorOwnershipFailedAtUtc).TotalMilliseconds
    $budget=if($sinceFailure -ge 0 -and $sinceFailure -lt 10000){0}else{800}
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $attempts=0
    while($true){
    $attempts++
    $readAtUtc=[DateTime]::UtcNow
    $rules=New-Object System.Collections.Generic.List[object]
    $instances=New-Object System.Collections.Generic.List[object]
    $damaged=0
    $damagedFailures=[ordered]@{}
    $unreadable=0
    $unreadableFailures=[ordered]@{}
    $unknown=0
    $unknownFailures=[ordered]@{}
    $hostFailure=$null
    $failure=$null
    $hostError=$null
    $folderError=$null
    try {
        $rulesPath=Join-Path $root 'rules'
        $files=@()
        try {$files=[IO.Directory]::GetFiles($rulesPath,'*.json')}
        catch {
            $listed=$_.Exception
            while($listed -is [Management.Automation.MethodInvocationException] -and $listed.InnerException){$listed=$listed.InnerException}
            if($listed -isnot [IO.DirectoryNotFoundException]){throw $listed}
        }
        foreach($file in $files){
            $read=Read-RooIndustriesGovernorJson $file $budget $clock -Versioned
            if($read.state -eq 'missing'){continue}
            if($read.state -eq 'unreadable'){$unreadable++;Add-RooIndustriesGovernorFailure $unreadableFailures $read.failure;continue}
            try {
                if($read.state -ne 'read'){throw $read.failure}
                $rule=$read.data
                if($rule.enabled -isnot [bool]){throw (New-RooIndustriesGovernorProblem 'The saved rule has no enabled state.' 'NoEnabledState')}
                if(-not $rule.enabled){continue}
                $controls=@($rule.controls.PSObject.Properties|ForEach-Object {$_.Name})
                if($null -ne $rule.cpuSelection){$controls+='cpuSets'}
                $rules.Add([pscustomobject]@{matchMode=[string]$rule.matchMode;executablePath=[string]$rule.executablePath;controls=$controls})
            } catch {
                $damaged++
                Add-RooIndustriesGovernorFailure $damagedFailures $_.Exception
            }
        }
        $statePath=Join-Path $root 'host.json'
        $hostRead=Read-RooIndustriesGovernorJson $statePath $budget $clock $true
        if($hostRead.state -in @('unreadable','damaged')){$hostFailure=$hostRead.message;$hostError=$hostRead.failure}
        elseif($hostRead.state -eq 'read'){
            try {
                foreach($instance in @($hostRead.data.instances)){
                    if([string]$instance.status -notin @('applying','active','conflict')){continue}
                    if($instance.PSObject.Properties['field'] -and $instance.field){$fields=@([string]$instance.field)}
                    else {
                        $preview=Read-RooIndustriesGovernorJson ([string]$instance.previewPath) $budget $clock $true
                        if($preview.state -eq 'read'){$fields=@($preview.data.desired.PSObject.Properties|ForEach-Object {$_.Name})}
                        else {$fields=$script:RooIndustriesGovernorAllControls;$unknown++;Add-RooIndustriesGovernorFailure $unknownFailures $preview.failure}
                    }
                    $instances.Add([pscustomobject]@{processId=[int]$instance.process.processId;creationTimeFileTimeUtc=[string]$instance.process.creationTimeFileTimeUtc;controls=$fields})
                }
            } catch {$hostFailure=if($_.Exception.Message){$_.Exception.Message}else{$_.Exception.GetType().FullName};$hostError=$_.Exception}
        }
    } catch {$failure=if($_.Exception.Message){$_.Exception.Message}else{$_.Exception.GetType().FullName};$folderError=$_.Exception}
    if(-not $failure -or $clock.ElapsedMilliseconds -ge $budget){break}
    Start-Sleep -Milliseconds 50
    }
    $ownership=[pscustomobject]@{readAtUtc=$readAtUtc;rules=@($rules.ToArray());instances=@($instances.ToArray());failure=$failure;hostFailure=$hostFailure}
    $failed=$failure -or $hostFailure -or $unreadable -gt 0 -or $unknown -gt 0
    if($failed){
        $script:RooIndustriesGovernorOwnershipFailedAtUtc=[DateTime]::UtcNow
        $sinceLog=([DateTime]::UtcNow-$script:RooIndustriesGovernorOwnershipLoggedAtUtc).TotalSeconds
        if($sinceLog -lt 0 -or $sinceLog -ge 60){
            $script:RooIndustriesGovernorOwnershipLoggedAtUtc=[DateTime]::UtcNow
            $record=[ordered]@{attempts=$attempts;elapsedMs=$clock.ElapsedMilliseconds}
            if($failure){$record.folder=ConvertTo-RooIndustriesGovernorFailure $folderError}
            if($hostFailure){$record.hostState=ConvertTo-RooIndustriesGovernorFailure $hostError}
            $record.previews=$unknown
            $record.previewFailures=@($unknownFailures.Values)
            $record.ruleFiles=$unreadable
            $record.ruleFileFailures=@($unreadableFailures.Values)
            Write-RooIndustriesGovernorOwnershipLog 'Could not read the saved rules' $record}
    }
    if($damaged -gt 0){
        $sinceDamaged=([DateTime]::UtcNow-$script:RooIndustriesGovernorDamagedLoggedAtUtc).TotalSeconds
        if($sinceDamaged -lt 0 -or $sinceDamaged -ge 60){
            $script:RooIndustriesGovernorDamagedLoggedAtUtc=[DateTime]::UtcNow
            Write-RooIndustriesGovernorOwnershipLog 'Skipped damaged saved rules while checking which process settings the governor manages' ([ordered]@{rules=$damaged;failures=@($damagedFailures.Values)})}
    }
    if($failed){return $ownership}
    $script:RooIndustriesGovernorOwnership=$ownership
    return $ownership
}

function Enter-RooIndustriesGovernorGate([double]$Seconds=30) {
    $name='Global\RooIndustriesGovernorGate-'+[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($true){
        $mutex=$null
        try {$mutex=[Threading.Mutex]::new($false,$name)}
        catch {
            $failure=$_.Exception
            while($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException){$failure=$failure.InnerException}
            if($failure -isnot [UnauthorizedAccessException]){throw}
            if($clock.Elapsed.TotalSeconds -ge $Seconds){return $null}
            Start-Sleep -Milliseconds 100
            continue
        }
        $held=$false
        try {$held=$mutex.WaitOne([TimeSpan]::FromSeconds([Math]::Max(0.0,$Seconds-$clock.Elapsed.TotalSeconds)))}
        catch {
            $failure=$_.Exception
            while($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException){$failure=$failure.InnerException}
            if($failure -isnot [Threading.AbandonedMutexException]){$mutex.Dispose();throw}
            $held=$true
        }
        if(-not $held){$mutex.Dispose();return $null}
        $script:RooIndustriesGovernorOwnership=$null
        return $mutex
    }
}

function Exit-RooIndustriesGovernorGate($Gate) {
    if($null -eq $Gate){return}
    try {$Gate.ReleaseMutex()} finally {$Gate.Dispose()}
}

function Get-RooIndustriesGovernorOwnedControls {
    param([int]$ProcessId,[string]$ExecutablePath,[string]$ImageName,[string]$CreationTimeFileTimeUtc)
    $ownership=Get-RooIndustriesGovernorOwnership
    if($ownership.failure){return $script:RooIndustriesGovernorAllControls}
    $owned=New-Object 'System.Collections.Generic.HashSet[string]'
    $matched=$false
    if(-not $ImageName -and $ExecutablePath){$ImageName=[IO.Path]::GetFileName($ExecutablePath)}
    foreach($rule in $ownership.rules){
        $ruleName=[IO.Path]::GetFileName($rule.executablePath)
        $match=if($rule.matchMode -eq 'filename' -or -not $ExecutablePath){$ruleName -ieq $ImageName}else{$rule.executablePath -ieq $ExecutablePath}
        if($match){$matched=$true;foreach($control in $rule.controls){[void]$owned.Add([string]$control)}}
    }
    if($ownership.hostFailure -and $matched){return $script:RooIndustriesGovernorAllControls}
    foreach($instance in $ownership.instances){
        if($instance.processId -eq $ProcessId -and (-not $CreationTimeFileTimeUtc -or $instance.creationTimeFileTimeUtc -eq $CreationTimeFileTimeUtc)){
            foreach($control in $instance.controls){[void]$owned.Add([string]$control)}
        }
    }
    return @($owned)
}

function Get-RooIndustriesGovernorProcessControls {
    param([System.Diagnostics.Process]$Process)
    if($null -eq $Process){return @()}
    $path=$null;try{$path=$Process.Path}catch{}
    $created=$null;try{$created=[string]$Process.StartTime.ToUniversalTime().ToFileTimeUtc()}catch{}
    $image=$null;try{$image=if($path){[IO.Path]::GetFileName($path)}else{$Process.ProcessName+'.exe'}}catch{}
    return @(Get-RooIndustriesGovernorOwnedControls -ProcessId $Process.Id -ExecutablePath $path -ImageName $image -CreationTimeFileTimeUtc $created)
}

function Test-RooIndustriesGovernorOwnsControl {
    param([System.Diagnostics.Process]$Process,[string]$Control)
    if($null -eq $Process){return $false}
    $native=switch($Control){'priorityClass'{'cpuPriority'} 'affinityMask'{'affinity'} default{$Control}}
    return @(Get-RooIndustriesGovernorProcessControls $Process) -contains $native
}
