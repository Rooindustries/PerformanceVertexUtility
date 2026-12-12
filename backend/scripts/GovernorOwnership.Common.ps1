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
    'ObjectDisposedException','OperationCanceledException','KeyNotFoundException','NullReferenceException','OutOfMemoryException','AbandonedMutexException')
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
    $Failures[($failure|ConvertTo-Json -Compress)]=$failure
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

function Read-RooIndustriesGovernorJson {
    param([string]$Path,[int]$Budget,[Diagnostics.Stopwatch]$Clock,[bool]$RetryContent=$false)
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
                $data=$text.TrimStart([char]0xfeff)|ConvertFrom-Json -ErrorAction Stop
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
        throw (New-RooIndustriesDamagedOperation $Path $failure.Message)
    }
}

function New-RooIndustriesDamagedOperation([string]$Path, [string]$Reason) {
    $data = (Get-RooIndustriesLocalDataRoot).TrimEnd([char[]]'\/')
    $shown = if ($Path.StartsWith($data, [StringComparison]::OrdinalIgnoreCase)) { $Path.Substring($data.Length).TrimStart([char[]]'\/') } else { $Path }
    return [IO.InvalidDataException]::new('A saved change file is damaged: ' + $shown + ' (' + $Reason.Replace($Path, $shown) + ').')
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

function ConvertFrom-RooIndustriesClaimTime {
    param($Value)
    if ($Value -is [DateTime] -and $Value.Year -ge 1601) { return $Value.ToUniversalTime() }
    $time = [DateTime]::MinValue
    if ($Value -is [string] -and [DateTime]::TryParseExact($Value, 'yyyy-MM-ddTHH:mm:ss.FFFFFFFK', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$time) -and $time.Year -ge 1601) {
        return $time.ToUniversalTime()
    }
}

function Test-RooIndustriesClaimNumber {
    param($Value, [long]$Maximum = [uint32]::MaxValue)
    return ($Value -is [int] -or $Value -is [long]) -and $Value -ge 0 -and $Value -le $Maximum
}

function ConvertFrom-RooIndustriesJournalMask([string]$Mask) {
    if ($Mask -match '^0x([0-9a-f]{1,16})$') { return [Convert]::ToUInt64($Matches[1], 16) }
    $number = [uint64]0
    if ([uint64]::TryParse($Mask, [ref]$number)) { return $number }
}

function Test-RooIndustriesClaimValue {
    param([string]$Control, $Value, [switch]$Journal)
    $integer = $Value -is [int] -or $Value -is [long]
    if ($Journal) {
        switch -CaseSensitive ($Control) {
            'ioPriority' { return Test-RooIndustriesClaimNumber $Value 3 }
            'gpuPriority' { return Test-RooIndustriesClaimNumber $Value 5 }
            'priorityBoost' { return $Value -is [bool] }
            'cpuSets' {
                if ($Value -isnot [array]) { return $false }
                $ids = New-Object 'System.Collections.Generic.HashSet[uint32]'
                foreach ($id in $Value) {
                    if (-not (Test-RooIndustriesClaimNumber $id) -or -not $ids.Add($id)) { return $false }
                }
                return $true
            }
            'affinity' {
                if ($Value -isnot [pscustomobject] -or -not (Test-RooIndustriesClaimNumber $Value.group 65535) -or $Value.mask -isnot [string]) { return $false }
                return (ConvertFrom-RooIndustriesJournalMask $Value.mask) -gt 0
            }
            'executionQoS' { return $Value -is [pscustomobject] -and (Test-RooIndustriesClaimNumber $Value.controlMask) -and (Test-RooIndustriesClaimNumber $Value.stateMask) }
        }
    }
    switch -CaseSensitive ($Control) {
        'cpuPriority' { return $Value -is [string] -and $Value -in 'Idle','BelowNormal','Normal','AboveNormal','High','Realtime' }
        'ioPriority' { return ($Value -is [string] -and $Value -in 'Idle','VeryLow','Low','Normal','High') -or ($integer -and $Value -ge 0 -and $Value -le 3) }
        'gpuPriority' { return ($Value -is [string] -and $Value -in 'Idle','BelowNormal','Normal','AboveNormal','High','Realtime') -or ($integer -and $Value -ge 0 -and $Value -le 5) }
        'memoryPriority' { return ($integer -and $Value -ge 1 -and $Value -le 5) -or (-not $Journal -and $Value -is [string] -and $Value -match '^[1-5]$') }
        'affinity' {
            $mask = 0L
            if ($Value -is [string] -and $Value -match '^0x([0-9a-f]{1,16})$') { return [Convert]::ToInt64($Matches[1], 16) -ne 0 }
            return ($integer -or $Value -is [string]) -and [long]::TryParse([string]$Value, [ref]$mask) -and $mask -ne 0
        }
        default { return $false }
    }
}

function Read-RooIndustriesProcessOperationJournal {
    param([string]$Path, [Diagnostics.Stopwatch]$Clock)
    $read = Read-RooIndustriesGovernorJson $Path 800 $Clock $true
    if ($read.state -eq 'missing') { return $null }
    if ($read.state -ne 'read') { throw (New-RooIndustriesDamagedOperation $Path ('it could not be read: ' + $read.message)) }
    if (-not $read.objectRoot -or $read.data -isnot [pscustomobject]) { throw (New-RooIndustriesDamagedOperation $Path 'unknown schema or state') }
    $journal = $read.data
    $creation = Assert-RooIndustriesClaimJournal $journal $Path
    $processId = $journal.preview.identity.processId
    $releases = New-Object System.Collections.Generic.List[object]
    $attempted = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($change in $journal.changes) {
        $control = Get-RooIndustriesClaimField $change.name
        if ($journal.status -cnotin 'restored','expired' -and ($change.status -cin 'applyIntent','applied','restoreIntent' -or ($change.status -ceq 'pending' -and $journal.status -ceq 'applying'))) {
            [void]$attempted.Add($control)
        }
        $pending = $change.status -ceq 'restoreIntent' -and $attempted.Contains($control)
        if ($change.status -ceq 'restored' -or $pending) {
            foreach ($claim in $change.released) {
                $releases.Add([pscustomobject]@{ processId = $processId; creationTimeFileTimeUtc = $creation; control = $control; feature = $claim.feature; original = $claim.original; record = $claim.record; pending = $pending }) | Out-Null
            }
        }
    }
    return [pscustomobject]@{ processId = $processId; creationTimeFileTimeUtc = $creation; controls = @($attempted); releases = $releases.ToArray() }
}

function Get-RooIndustriesClaimField([string]$Control) {
    switch -CaseSensitive ($Control) { 'priorityClass' { 'cpuPriority' } 'affinityMask' { 'affinity' } default { $Control } }
}

function Test-RooIndustriesReviewedValue($Control, $Saved, $Reviewed) {
    switch ($Control) {
        'cpuSets' { return (($Saved | Sort-Object) -join ',') -ceq (($Reviewed | Sort-Object) -join ',') }
        'affinity' { return $Saved.group -eq $Reviewed.group -and (ConvertFrom-RooIndustriesJournalMask $Saved.mask) -eq (ConvertFrom-RooIndustriesJournalMask $Reviewed.mask) }
        'executionQoS' {
            return ($Saved.controlMask -band 1) -eq ($Reviewed.controlMask -band 1) -and
                (($Saved.controlMask -band 1) -eq 0 -or ($Saved.stateMask -band 1) -eq ($Reviewed.stateMask -band 1))
        }
        default { return $Saved -ceq $Reviewed }
    }
}

function Assert-RooIndustriesClaimJournal {
    param($Journal, [string]$Path, [switch]$CpuSelection)
    $preview = $Journal.preview
    if ($Journal -isnot [pscustomobject] -or ($Journal.schemaVersion -isnot [int] -and $Journal.schemaVersion -isnot [long]) -or $Journal.schemaVersion -ne 1 -or
        $Journal.status -isnot [string] -or $null -eq (ConvertFrom-RooIndustriesClaimTime $Journal.updatedAtUtc) -or
        $preview -isnot [pscustomobject] -or $preview.identity -isnot [pscustomobject] -or
        ($preview.schemaVersion -isnot [int] -and $preview.schemaVersion -isnot [long]) -or $preview.schemaVersion -ne 1 -or
        $preview.operationId -isnot [string] -or $preview.operationId -notmatch '^[0-9a-f]{32}$' -or
        $preview.owner -isnot [pscustomobject] -or $preview.owner.machine -isnot [string] -or $preview.owner.userSid -isnot [string] -or
        [string]::IsNullOrWhiteSpace($preview.owner.machine) -or [string]::IsNullOrWhiteSpace($preview.owner.userSid)) {
        throw (New-RooIndustriesDamagedOperation $Path 'invalid review, preview or update time')
    }
    $identity = $preview.identity
    $creation = 0L
    $processId = $identity.processId
    $executable = $identity.executablePath
    if (($processId -isnot [int] -and $processId -isnot [long]) -or $processId -le 0 -or $processId -gt [int]::MaxValue -or
        $identity.creationTimeFileTimeUtc -isnot [string] -or -not [long]::TryParse($identity.creationTimeFileTimeUtc, [Globalization.NumberStyles]::None, $null, [ref]$creation) -or $creation -le 0 -or $creation -gt [DateTime]::MaxValue.ToFileTimeUtc() -or
        $executable -isnot [string] -or [string]::IsNullOrWhiteSpace($executable) -or -not [IO.Path]::IsPathRooted($executable) -or
        ([IO.Path]::DirectorySeparatorChar -eq '\' -and $executable -notmatch '^(?:[A-Za-z]:[\\/]|\\\\[^\\]+\\[^\\]+(?:\\|$))')) {
        throw (New-RooIndustriesDamagedOperation $path 'invalid process identity')
    }
    if ($CpuSelection) {
        if ($Journal.kind -isnot [string] -or $Journal.kind -cne 'cpu-set-journal' -or $preview.kind -isnot [string] -or $preview.kind -cne 'cpu-set-preview' -or
            $Journal.status -cnotin 'apply-intent','applied','restore-intent','needs-reconciliation','restored' -or
            $Journal.reviewSha256 -isnot [string] -or $Journal.reviewSha256 -notmatch '^[0-9a-f]{64}$' -or
            $null -eq (ConvertFrom-RooIndustriesClaimTime $preview.createdAtUtc) -or
            -not (Test-RooIndustriesClaimValue 'cpuSets' $preview.originalCpuSetIds -Journal) -or
            -not (Test-RooIndustriesClaimValue 'cpuSets' $preview.desiredCpuSetIds -Journal) -or
            -not (Test-RooIndustriesClaimValue 'cpuSets' $Journal.observedCpuSetIds -Journal)) {
            throw (New-RooIndustriesDamagedOperation $Path 'invalid CPU selection journal')
        }
        return
    }
    if ($journal.status -cnotin 'applying','applied','needsReconciliation','restored','expired' -or
        $journal.changes -isnot [array] -or $journal.changes.Count -eq 0 -or $journal.reviewHash -isnot [string] -or $journal.reviewHash -notmatch '^[0-9a-f]{64}$' -or
        $journal.previewPath -isnot [string] -or [string]::IsNullOrWhiteSpace($journal.previewPath) -or $preview.topologyHash -isnot [string] -or $preview.topologyHash.Length -ne 64 -or
        $preview.original -isnot [pscustomobject] -or $preview.desired -isnot [pscustomobject] -or
        @($preview.original.PSObject.Properties).Count -ne $journal.changes.Count -or @($preview.desired.PSObject.Properties).Count -ne $journal.changes.Count) {
        throw (New-RooIndustriesDamagedOperation $Path 'invalid change list or preview')
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($change in $journal.changes) {
        if ($change -isnot [pscustomobject] -or $change.name -isnot [string] -or $change.status -isnot [string] -or
            $change.status -cnotin @('pending','unchanged','applyIntent','applied','restoreIntent','restored','leftAsSet')) {
            throw (New-RooIndustriesDamagedOperation $path 'unknown change state')
        }
        $control = Get-RooIndustriesClaimField $change.name
        if ($script:RooIndustriesGovernorAllControls -cnotcontains $control) { throw (New-RooIndustriesDamagedOperation $path 'unknown control') }
        if (-not $seen.Add($control) -or $preview.original.$control -isnot [pscustomobject] -or $preview.original.$control.known -isnot [bool] -or
            -not $preview.original.$control.known -or $null -ne $preview.original.$control.error -or
            ($null -ne $change.observed -and -not (Test-RooIndustriesClaimValue $control $change.observed -Journal)) -or
            -not (Test-RooIndustriesClaimValue $control $preview.original.$control.value -Journal) -or -not (Test-RooIndustriesClaimValue $control $preview.desired.$control -Journal) -or
            -not (Test-RooIndustriesClaimValue $control $change.original -Journal) -or -not (Test-RooIndustriesClaimValue $control $change.desired -Journal) -or
            -not (Test-RooIndustriesReviewedValue $control $change.original $preview.original.$control.value) -or
            -not (Test-RooIndustriesReviewedValue $control $change.desired $preview.desired.$control) -or
            ($change.status -ceq 'leftAsSet' -and ($change.errorKind -cne 'leftAsSet' -or $change.error -cne 'Left as another program set it.' -or $null -eq $change.observed))) {
            throw (New-RooIndustriesDamagedOperation $Path 'incomplete or repeated change')
        }
        if ($change.PSObject.Properties['appliedAtUtc'] -and $null -eq (ConvertFrom-RooIndustriesClaimTime $change.appliedAtUtc)) {
            throw (New-RooIndustriesDamagedOperation $Path 'invalid application time')
        }
        if (-not $change.PSObject.Properties['released']) { continue }
        if ($change.released -isnot [array]) { throw (New-RooIndustriesDamagedOperation $Path 'incomplete release list') }
        foreach ($claim in $change.released) {
            if ($claim -isnot [pscustomobject] -or $claim.feature -isnot [string] -or $claim.feature -cnotin 'Game priority','Background priorities','Background limits' -or
                $claim.record -isnot [string] -or $claim.record -notmatch '^([^|]*)[|]([^|]+)$' -or
                ($claim.feature -cne 'Background priorities' -and [string]::IsNullOrWhiteSpace($Matches[1])) -or $null -eq (ConvertFrom-RooIndustriesClaimTime $Matches[2]) -or
                -not (Test-RooIndustriesClaimValue $control $claim.original)) {
                throw (New-RooIndustriesDamagedOperation $Path 'invalid release record')
            }
        }
    }
    return $creation
}

function Read-RooIndustriesProcessOperationReleases {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $releases = New-Object System.Collections.Generic.List[object]
    $failures = New-Object System.Collections.Generic.List[string]
    foreach ($path in @(Get-RooIndustriesProcessOperationJournals)) {
        try {
            $journal = Read-RooIndustriesProcessOperationJournal $path $clock
            if ($null -ne $journal) { $releases.AddRange($journal.releases) }
        } catch [IO.InvalidDataException] { $failures.Add($_.Exception.Message) }
        catch { $failures.Add((New-RooIndustriesDamagedOperation $path $_.Exception.Message).Message) }
    }
    return [pscustomobject]@{ failure = $failures -join ' '; releases = $releases.ToArray() }
}

function Get-RooIndustriesPollControlPlan {
    param([hashtable]$Poll, [Diagnostics.Process]$Process, [object[]]$Changes, $Snapshot = $null)
    if ($null -eq $Poll.lookup) {
        try { $Poll.lookup = Read-RooIndustriesProcessOperationReleases }
        catch { $Poll.lookup = [pscustomobject]@{ failure = $_.Exception.Message; releases = @() } }
    }
    $pending = @(
        foreach ($release in $Poll.lookup.releases) {
            if ($release.pending -and $release.processId -eq $Process.Id -and
                $release.creationTimeFileTimeUtc -eq $Process.StartTime.ToUniversalTime().ToFileTimeUtc()) {
                $release.control
            }
        }
    )
    return [pscustomobject]@{
        changes = @($Changes | Where-Object { $pending -cnotcontains (Get-RooIndustriesClaimField $_.control) })
        restorePending = $null -ne $Snapshot -and @($Snapshot.controlChanges | Where-Object { $pending -ccontains (Get-RooIndustriesClaimField $_.control) }).Count -gt 0
    }
}

function Read-RooIndustriesProcessOperationOwnership {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $claims = New-Object System.Collections.Generic.List[object]
    foreach ($path in @(Get-RooIndustriesProcessOperationJournals)) {
        $journal = Read-RooIndustriesProcessOperationJournal $path $clock
        if ($null -ne $journal -and $journal.controls.Count -gt 0) { $claims.Add($journal) }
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
        if(Test-Path -LiteralPath $rulesPath){
            foreach($file in @(Get-ChildItem -LiteralPath $rulesPath -Filter '*.json' -File)){
                $read=Read-RooIndustriesGovernorJson $file.FullName $budget $clock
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
        }
        $statePath=Join-Path $root 'host.json'
        if(Test-Path -LiteralPath $statePath){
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
