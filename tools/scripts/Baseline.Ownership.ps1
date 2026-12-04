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
    if (-not $held) { throw 'Another Baseline run is active on this machine. Wait for it to finish.' }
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

function Remove-SuiteTrace($Trace, $Owned) {
    if ($Trace.task) {
        $fresh = Get-ScheduledTask -TaskPath $Trace.task.TaskPath -TaskName $Trace.task.TaskName -ErrorAction SilentlyContinue
        if (-not $fresh) { return '(gone before removal)' }
        $Trace.task = $fresh
        if (-not (Test-SuiteTrace $Trace $Owned)) { return '(kept: its action changed before removal)' }
        $fresh | Stop-ScheduledTask -ErrorAction SilentlyContinue
        $fresh | Unregister-ScheduledTask -Confirm:$false
        return '(removed)'
    }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($Trace.key, $true)
    if (-not $key) { return '(gone before removal)' }
    try { $key.DeleteValue($Trace.name, $false) } finally { $key.Dispose() }
    return '(removed)'
}

function Get-FolderFate([string]$Path, [string]$Id) {
    try { $attributes = [IO.File]::GetAttributes($Path) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { $attributes = $null }
    catch { return '(kept: could not check whether it was removed: ' + $_.Exception.Message + ')' }
    if ($null -ne $attributes) {
        if (-not ($attributes -band [IO.FileAttributes]::Directory) -or ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return '(kept: not the folder this suite recorded making)'
        }
        try { $current = Get-RooIndustriesFolderId $Path }
        catch { return '(kept: could not check whether it was removed: ' + $_.Exception.Message + ')' }
        if ($current -ceq $Id) { return 'present' }
        return '(kept: not the folder this suite recorded making)'
    }
    try {
        Initialize-RooIndustriesFolderIdentity
        $moved = [RooIndustriesFolderIdentity]::Find($Id)
    } catch { return '(kept: could not check whether it was removed: ' + $_.Exception.Message + ')' }
    if ($moved) { return '(kept: it was moved to ' + $moved + ')' }
    return 'gone'
}

function Get-SuiteFolders($Record) {
    if (-not [IO.File]::Exists($Record.fixtures)) { return }
    foreach ($line in [IO.File]::ReadAllLines($Record.fixtures)) {
        $shape = '^([0-9a-f]{32})\|([0-9a-f]{16}:[0-9a-f]{32}:\{[0-9a-f-]{36}\})\|([A-Za-z]:\\[^|]+)$'
        if ($line -cnotmatch $shape -or $Matches[1] -cne $Record.token) {
            [pscustomobject]@{ path = $line; marker = $null; fate = '(kept: not the folder this suite recorded making)' }
            continue
        }
        $path = $Matches[3]
        $fate = Get-FolderFate $path $Matches[2]
        if ($fate -eq 'gone') { continue }
        $marker = if ($fate -eq 'present') { Get-RooIndustriesDataRootMarkerName $path } else { $null }
        [pscustomobject]@{ path = $path; marker = $marker; fate = $fate }
    }
}

function Clear-SuiteRecord($Record) {
    $folders = @(Get-SuiteFolders $Record)
    $owned = @($folders | Where-Object { $_.fate -eq 'present' })
    $messages = New-Object System.Collections.Generic.List[string]
    foreach ($folder in $folders) {
        $fate = if ($folder.fate -eq 'present') { '(kept: the folder this suite made is still there)' } else { $folder.fate }
        $messages.Add($folder.path + ' ' + $fate)
    }
    foreach ($trace in @(Get-SuiteTraces | Where-Object { $_.id -notin $Record.before })) {
        if (-not (Test-SuiteTrace $trace $owned)) {
            $messages.Add($trace.id + ' (kept: not tied to a test folder this suite made)')
            continue
        }
        try { $messages.Add($trace.id + ' ' + (Remove-SuiteTrace $trace $owned)) }
        catch { $messages.Add($trace.id + ' (could not be removed: ' + $_.Exception.Message + ')') }
    }
    return $messages.ToArray()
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
    if (-not ($data.run -is [string] -and $data.run -cmatch '^[0-9a-f]{32}$')) { return 'its run ID is not valid' }
    if (-not ($data.token -is [string] -and $data.token -cmatch '^[0-9a-f]{32}$')) { return 'its token is not valid' }
    if ($File.Name -cne ($data.token + '.json')) { return 'its file name does not match its token' }
    if (-not (($data.pid -is [int] -or $data.pid -is [long]) -and $data.pid -gt 0)) { return 'its runner process ID is not valid' }
    if (-not ($data.started -is [string] -and $data.started -cmatch '^[0-9]{1,20}$')) { return 'its start time is not valid' }
    if (-not ($data.suite -is [string] -and $data.suite -cmatch '^Test-[A-Za-z0-9.-]+\.ps1$')) { return 'its suite is not valid' }
    $before = @($data.before)
    $strange = @($before | Where-Object { -not ($_ -is [string] -and $_ -match '^(value|task) ') })
    if (-not ($data.before -is [array]) -or $strange.Count) { return 'its list of earlier values and tasks is not valid' }
    return [pscustomobject]@{
        path = $File.FullName; fixtures = [IO.Path]::ChangeExtension($File.FullName, '.fixtures')
        run = $data.run; token = $data.token; pid = $data.pid; started = $data.started; suite = $data.suite; before = $before
    }
}

function Test-RunnerAlive($Record) {
    $process = Get-Process -Id $Record.pid -ErrorAction SilentlyContinue
    if (-not $process) { return $false }
    try { return [string]$process.StartTime.ToFileTimeUtc() -eq $Record.started }
    catch { return $true }
    finally { $process.Dispose() }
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
        if (Test-RunnerAlive $record) {
            $messages.Add('Baseline record ' + $file.FullName + ' was kept: runner process ' + $record.pid + ' is still running')
            continue
        }
        Write-Host ('CLEARING what a stopped run recorded in ' + $file.Name)
        $cleared = @(Clear-SuiteRecord $record)
        foreach ($message in $cleared) { $messages.Add('stopped run: ' + $message) }
        Remove-SuiteRecord $record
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
        $messages = @(Clear-SuiteRecord $Record)
        Remove-SuiteRecord $Record
    }
    foreach ($message in $messages) { Write-Host ('LEFTOVER ' + $message) }
    return $messages
}
