. (Join-Path $PSScriptRoot '..\..\backend\scripts\BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot '..\..\backend\scripts\Validation.Common.ps1')
$script:SuiteLedgers = $script:RooIndustriesSuiteLedgers
$script:SuiteTraceKeys = @(
    'SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots',
    'SOFTWARE\RooIndustries\OptimizationSuite\SuspendedForMove'
)
$script:SuiteRun = [Guid]::NewGuid().ToString('N')
$script:LedgerOwners = @('S-1-5-18', 'S-1-5-32-544')

function Enter-BaselineLock {
    $script:BaselineLock = [Threading.Mutex]::new($false, 'Global\RooIndustriesBaselineRun')
    try { $held = $script:BaselineLock.WaitOne(0) }
    catch {
        if ($_.Exception.GetBaseException() -isnot [Threading.AbandonedMutexException]) { throw }
        $held = $true
    }
    if (-not $held) {
        $script:BaselineLock.Dispose()
        $script:BaselineLock = $null
        throw 'Another Baseline run is active on this machine. Wait for it to finish.'
    }
}

function Exit-BaselineLock {
    if (-not $script:BaselineLock) { return }
    $script:BaselineLock.ReleaseMutex()
    $script:BaselineLock.Dispose()
    $script:BaselineLock = $null
}

function Get-LedgerProblem {
    try { $item = Get-Item -LiteralPath $script:SuiteLedgers -Force -ErrorAction Stop }
    catch { return 'could not be read: ' + $_.Exception.Message }
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return 'is a link' }
    $acl = $item.GetAccessControl()
    $sid = [Security.Principal.SecurityIdentifier]
    if ($script:LedgerOwners -notcontains $acl.GetOwner($sid).Value) { return 'is not owned by an administrator' }
    $writers = @($acl.GetAccessRules($true, $true, $sid) | Where-Object {
        $_.AccessControlType -eq 'Allow' -and $script:LedgerOwners -notcontains $_.IdentityReference.Value -and
        (([int64]$_.FileSystemRights -band 0x500D0156) -ne 0)
    })
    if ($writers.Count) { return 'can be changed by ' + $writers[0].IdentityReference.Value }
    return $null
}

function Open-SuiteLedgers {
    if (-not [IO.Directory]::Exists($script:SuiteLedgers)) {
        $security = New-Object Security.AccessControl.DirectorySecurity
        $security.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'))
        $security.SetAccessRuleProtection($true, $false)
        foreach ($owner in $script:LedgerOwners) {
            $who = New-Object Security.Principal.SecurityIdentifier $owner
            $inherit = 'ContainerInherit,ObjectInherit'
            $rule = New-Object Security.AccessControl.FileSystemAccessRule($who, 'FullControl', $inherit, 'None', 'Allow')
            $security.AddAccessRule($rule)
        }
        [void][IO.Directory]::CreateDirectory($script:SuiteLedgers, $security)
    }
    $problem = Get-LedgerProblem
    if ($problem) {
        $fix = '. An administrator must check and remove it.'
        throw ('The Baseline record folder ' + $script:SuiteLedgers + ' ' + $problem + $fix)
    }
}

function Test-ProductTaskName([string]$Name) {
    if ($Name -like '*CS2_*') { return $false }
    $legacy = $script:RooIndustriesLegacyIdentity
    $prefixes = @('RooIndustries', 'Roo Industries ', $legacy.policyTask, $legacy.gameTask, ($legacy.dataFolder + '.'))
    return @($prefixes | Where-Object { $Name.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
}

function Get-SuiteTraces {
    $traces = New-Object System.Collections.Generic.List[object]
    foreach ($path in $script:SuiteTraceKeys) {
        $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path)
        if (-not $key) { continue }
        try {
            foreach ($name in $key.GetValueNames()) {
                $traces.Add([pscustomobject]@{ id = 'value ' + $path + '\' + $name; key = $path; name = $name; task = $null })
            }
        } finally { $key.Dispose() }
    }
    foreach ($task in @(Get-ScheduledTask -ErrorAction Stop | Where-Object { Test-ProductTaskName $_.TaskName })) {
        $traces.Add([pscustomobject]@{ id = 'task ' + $task.TaskPath + $task.TaskName; key = $null; name = $null; task = $task })
    }
    return $traces.ToArray()
}

function Split-TaskArguments([string]$Text) {
    if ($Text -match '[%\x00-\x1f]' -or $Text.Contains('\"') -or $Text.Contains('""')) { return $null }
    if (([regex]::Matches($Text, '"')).Count % 2) { return $null }
    return ,[string[]]@([regex]::Matches($Text, '(?:"[^"]*"|[^\s"])+') | ForEach-Object { $_.Value.Replace('"', '') })
}

function Get-PowerShellFile([string]$Arguments) {
    $words = Split-TaskArguments $Arguments
    if ($null -eq $words) { return $null }
    $switches = @('-NoProfile', '-NonInteractive', '-NoLogo', '-Sta', '-Mta')
    $valued = @('-ExecutionPolicy', '-WindowStyle')
    for ($index = 0; $index -lt $words.Count; $index++) {
        $word = $words[$index]
        if ($switches -contains $word) { continue }
        if ($valued -contains $word) { $index++; continue }
        if ($word -eq '-File' -and $index + 1 -lt $words.Count -and $words[$index + 1] -match '^[A-Za-z]:\\.*\.ps1$') {
            return $words[$index + 1]
        }
        return $null
    }
    return $null
}

function Get-HostKind([string]$Program) {
    $system = [Environment]::GetFolderPath('System')
    $known = @{
        (Join-Path $system 'conhost.exe') = 'conhost'; 'conhost.exe' = 'conhost'
        (Join-Path $system 'cmd.exe') = 'cmd'; 'cmd.exe' = 'cmd'
        (Join-Path $system 'WindowsPowerShell\v1.0\powershell.exe') = 'powershell'
    }
    foreach ($path in $known.Keys) { if ($Program -ieq $path) { return $known[$path] } }
    return ''
}

function Get-ActionProgram($Action) {
    $program = [string]$Action.Execute
    $arguments = [string]$Action.Arguments
    if ($program -match '^"([^"]+)"$') { $program = $Matches[1] }
    if ($program -match '[%"]' -or $arguments -match '[%\x00-\x1f]') { return $null }
    $kind = Get-HostKind $program
    if ($kind -eq 'conhost') {
        if ($arguments -notmatch '^--headless\s+(?:"([^"]+)"|([^\s"]+))(?:\s+(.*))?$') { return $null }
        $program = $Matches[1] + $Matches[2]
        $arguments = [string]$Matches[3]
        $kind = Get-HostKind $program
    }
    if ($kind -eq 'cmd') {
        $shape = '^/d /e:on /v:off /c set "SystemRoot=[^"&|<>^]+"&call "([^"&|<>^]+)" " \?([^"?&|<>^]+)(?:\?[^"?&|<>^]*){0,3}"$'
        if ($arguments -notmatch $shape) { return $null }
        $helper = Join-Path $script:RooIndustriesScriptsRoot 'Start-RooIndustriesHelper.cmd'
        if ([IO.Path]::GetFullPath($Matches[1]) -ieq [IO.Path]::GetFullPath($helper)) { return $Matches[2] }
        return $Matches[1]
    }
    if ($kind -eq 'powershell') { return Get-PowerShellFile $arguments }
    return $program
}

function Test-SuiteTrace($Trace, $Owned) {
    if ($Trace.task) {
        $actions = @($Trace.task.Actions)
        if (-not $actions.Count) { return $false }
        foreach ($action in $actions) {
            try { $program = Get-ActionProgram $action } catch { return $false }
            if ($program -notmatch '^[A-Za-z]:\\') { return $false }
            $full = Get-RooIndustriesDataRootMarkerName $program
            if (-not @($Owned | Where-Object { $full.StartsWith($_.marker + '\', [StringComparison]::Ordinal) }).Count) { return $false }
        }
        return $true
    }
    $root = $Trace.name.Split('|')[0]
    $inside = @($Owned | Where-Object {
        $root -eq $_.marker -or $root.StartsWith($_.marker + '\', [StringComparison]::OrdinalIgnoreCase)
    })
    return $inside.Count -gt 0
}

function New-Outcome([string]$State, [string]$Text) {
    [pscustomobject]@{ state = $State; text = $Text }
}

function Get-TaskAction($Task) {
    ConvertTo-Json -Compress -InputObject @($Task.Actions | ForEach-Object { [string]$_.Execute; [string]$_.Arguments; [string]$_.WorkingDirectory })
}

function Find-SuiteTask($Task) {
    try { return Get-ScheduledTask -TaskPath $Task.TaskPath -TaskName $Task.TaskName -ErrorAction Stop }
    catch { if ($_.FullyQualifiedErrorId -notlike 'CmdletizationQuery_NotFound_Task*,Get-ScheduledTask') { throw } }
    $listed = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskPath -eq $Task.TaskPath -and $_.TaskName -eq $Task.TaskName })
    if ($listed.Count) { throw 'the scheduler reported it missing but still lists it' }
    return $null
}

function Remove-SuiteTrace($Trace) {
    if ($Trace.task) {
        $action = Get-TaskAction $Trace.task
        foreach ($step in 'stopped', 'removed') {
            try { $task = Find-SuiteTask $Trace.task }
            catch { return New-Outcome 'unchecked' ('(kept: could not check it before removal: ' + $_.Exception.Message + ')') }
            if (-not $task) { return New-Outcome 'done' '(gone before removal)' }
            if ((Get-TaskAction $task) -cne $action) { return New-Outcome 'kept' '(kept: its action changed before removal)' }
            try {
                if ($step -eq 'stopped') { $task | Stop-ScheduledTask -ErrorAction Stop }
                else { $task | Unregister-ScheduledTask -Confirm:$false -ErrorAction Stop }
            } catch {
                $failure = $_.Exception.Message
                try { if (-not (Find-SuiteTask $Trace.task)) { return New-Outcome 'done' '(gone before removal)' } }
                catch { $failure += '; could not check it afterwards: ' + $_.Exception.Message }
                return New-Outcome 'failed' ('(could not be ' + $step + ': ' + $failure + ')')
            }
        }
        return New-Outcome 'done' '(removed)'
    }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($Trace.key, $true)
    if (-not $key) { return New-Outcome 'done' '(gone before removal)' }
    try { $key.DeleteValue($Trace.name, $false) } finally { $key.Dispose() }
    return New-Outcome 'done' '(removed)'
}

function Get-FolderFate([string]$Path, [string]$Id) {
    try { $attributes = [IO.File]::GetAttributes($Path) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { $attributes = $null }
    catch { return New-Outcome 'unchecked' ('(kept: could not check whether it was removed: ' + $_.Exception.Message + ')') }
    if ($null -ne $attributes) {
        if (-not ($attributes -band [IO.FileAttributes]::Directory) -or ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return New-Outcome 'kept' '(kept: not the folder this suite recorded making)'
        }
        try { $current = Get-RooIndustriesFolderId $Path }
        catch { return New-Outcome 'unchecked' ('(kept: could not check whether it was removed: ' + $_.Exception.Message + ')') }
        if ($current -ceq $Id) { return New-Outcome 'present' '(kept: the folder this suite made is still there)' }
        return New-Outcome 'kept' '(kept: not the folder this suite recorded making)'
    }
    try {
        Initialize-RooIndustriesFolderIdentity
        $moved = [RooIndustriesFolderIdentity]::Find($Id)
    } catch { return New-Outcome 'unchecked' ('(kept: could not check whether it was removed: ' + $_.Exception.Message + ')') }
    if ($moved) { return New-Outcome 'kept' ('(kept: it was moved to ' + $moved + ')') }
    return New-Outcome 'done' 'gone'
}

function Get-SuiteFolders($Record) {
    try {
        try { [void][IO.File]::GetAttributes($Record.fixtures) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return }
        $lines = [IO.File]::ReadAllLines($Record.fixtures)
    } catch {
        [pscustomobject]@{ path = $Record.fixtures; marker = $null; fate = New-Outcome 'unchecked' ('(kept: its list of test folders could not be read: ' + $_.Exception.Message + ')') }
        return
    }
    foreach ($line in $lines) {
        $shape = '^([0-9a-f]{32})\|([0-9a-f]{16}:[0-9a-f]{32}:\{[0-9a-f-]{36}\})\|([A-Za-z]:\\[^|]+)$'
        if ($line -cnotmatch $shape -or $Matches[1] -cne $Record.token) {
            [pscustomobject]@{ path = $line; marker = $null; fate = New-Outcome 'kept' '(kept: not the folder this suite recorded making)' }
            continue
        }
        $path = $Matches[3]
        $fate = Get-FolderFate $path $Matches[2]
        if ($fate.state -eq 'done') { continue }
        $marker = if ($fate.state -eq 'present') { Get-RooIndustriesDataRootMarkerName $path } else { $null }
        [pscustomobject]@{ path = $path; marker = $marker; fate = $fate }
    }
}

function Clear-SuiteRecord($Record) {
    $folders = @(Get-SuiteFolders $Record)
    $owned = @($folders | Where-Object { $_.fate.state -eq 'present' })
    $outcomes = New-Object System.Collections.Generic.List[object]
    foreach ($folder in $folders) { $outcomes.Add((New-Outcome $folder.fate.state ($folder.path + ' ' + $folder.fate.text))) }
    foreach ($trace in @(Get-SuiteTraces | Where-Object { $_.id -notin $Record.before })) {
        if (-not (Test-SuiteTrace $trace $owned)) {
            $outcomes.Add((New-Outcome 'kept' ($trace.id + ' (kept: not tied to a test folder this suite made)')))
            continue
        }
        try { $removal = Remove-SuiteTrace $trace }
        catch { $removal = New-Outcome 'failed' ('(could not be removed: ' + $_.Exception.Message + ')') }
        $outcomes.Add((New-Outcome $removal.state ($trace.id + ' ' + $removal.text)))
    }
    $open = @($outcomes | Where-Object { $_.state -in 'failed', 'unchecked' })
    $messages = @($outcomes | ForEach-Object { $_.text })
    if ($open.Count) { $messages += 'Baseline record ' + $Record.path + ' (kept until its cleanup finishes; the next run tries again)' }
    return [pscustomobject]@{ messages = $messages; finished = -not $open.Count }
}

function Remove-SuiteRecord($Record) {
    foreach ($path in @($Record.fixtures, $Record.path)) { [IO.File]::Delete($path) }
}

function Read-SuiteRecord($File) {
    try { $data = [IO.File]::ReadAllText($File.FullName) | ConvertFrom-Json }
    catch { return 'it is not valid JSON' }
    if ((@($data.PSObject.Properties.Name | Sort-Object) -join ',') -cne 'before,pid,run,started,suite,token') {
        return 'its fields are not the ones a runner writes'
    }
    if (-not ($data.run -is [string] -and $data.run -cmatch '^[0-9a-f]{32}\z')) { return 'its run ID is not valid' }
    if (-not ($data.token -is [string] -and $data.token -cmatch '^[0-9a-f]{32}\z')) { return 'its token is not valid' }
    if ($File.Name -cne ($data.token + '.json')) { return 'its file name does not match its token' }
    if (-not (($data.pid -is [int] -or $data.pid -is [long]) -and $data.pid -gt 0)) { return 'its runner process ID is not valid' }
    $started = 0L
    $digits = [Globalization.NumberStyles]::None
    if (-not ($data.started -is [string] -and $data.started -cmatch '^[1-9][0-9]{0,18}\z' -and [long]::TryParse($data.started, $digits, [Globalization.CultureInfo]::InvariantCulture, [ref]$started))) { return 'its start time is not valid' }
    if (-not ($data.suite -is [string] -and $data.suite -cmatch '^Test-[A-Za-z0-9.-]+\.ps1\z')) { return 'its suite is not valid' }
    $before = @($data.before)
    $strange = @($before | Where-Object { -not ($_ -is [string] -and $_ -match '^(value|task) ') })
    if (-not ($data.before -is [array]) -or $strange.Count) { return 'its list of earlier values and tasks is not valid' }
    return [pscustomobject]@{
        path = $File.FullName; fixtures = [IO.Path]::ChangeExtension($File.FullName, '.fixtures')
        run = $data.run; token = $data.token; pid = $data.pid; started = $data.started; suite = $data.suite; before = $before
    }
}

function Test-RunActive($Record) {
    if (-not $script:BaselineLock) { throw 'Only a run that holds the Baseline lock can tell which runs ended.' }
    return $Record.run -ceq $script:SuiteRun
}

function Clear-AbandonedSuites {
    Open-SuiteLedgers
    $messages = New-Object System.Collections.Generic.List[string]
    foreach ($file in @(Get-ChildItem -LiteralPath $script:SuiteLedgers -Filter '*.json' -File -Force)) {
        $record = Read-SuiteRecord $file
        if ($record -is [string]) {
            $messages.Add('Baseline record ' + $file.FullName + ' was kept and used for nothing: ' + $record)
            continue
        }
        if (Test-RunActive $record) {
            $messages.Add('Baseline record ' + $file.FullName + ' was kept: its run is still active')
            continue
        }
        Write-Host ('CLEARING what a stopped run recorded in ' + $file.Name)
        $cleared = Clear-SuiteRecord $record
        foreach ($message in $cleared.messages) { $messages.Add('stopped run: ' + $message) }
        if ($cleared.finished) { Remove-SuiteRecord $record }
    }
    foreach ($message in $messages) { Write-Host ('LEFTOVER ' + $message) }
    return $messages.ToArray()
}

function Start-SuiteRecord([string]$Suite) {
    Open-SuiteLedgers
    $token = [Guid]::NewGuid().ToString('N')
    $runner = [Diagnostics.Process]::GetCurrentProcess()
    $record = [pscustomobject]@{
        run = $script:SuiteRun
        pid = $runner.Id
        started = [string]$runner.StartTime.ToFileTimeUtc()
        suite = $Suite
        token = $token
        before = @(Get-SuiteTraces | ForEach-Object { $_.id })
    }
    $runner.Dispose()
    $path = Join-Path $script:SuiteLedgers ($token + '.json')
    [IO.File]::WriteAllText($path, ($record | ConvertTo-Json -Compress -Depth 3))
    $record | Add-Member -NotePropertyName path -NotePropertyValue $path
    $record | Add-Member -NotePropertyName fixtures -NotePropertyValue ([IO.Path]::ChangeExtension($path, '.fixtures'))
    return $record
}

function Complete-SuiteRecord($Record) {
    $problem = Get-LedgerProblem
    if ($problem) {
        $messages = @('the Baseline record folder ' + $problem + '; nothing of this suite was removed')
        $messages += @(Get-SuiteTraces | Where-Object { $_.id -notin $Record.before } | ForEach-Object { $_.id + ' (kept)' })
    } else {
        $cleared = Clear-SuiteRecord $Record
        $messages = $cleared.messages
        if ($cleared.finished) { Remove-SuiteRecord $Record }
    }
    foreach ($message in $messages) { Write-Host ('LEFTOVER ' + $message) }
    return $messages
}
