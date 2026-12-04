. (Join-Path $PSScriptRoot '..\..\backend\scripts\BrandCompatibility.Common.ps1')
$script:SuiteLedgers = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'RooIndustriesBaselineLedgers'
$script:SuiteTraceKeys = @(
    'SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots',
    'SOFTWARE\RooIndustries\OptimizationSuite\SuspendedForMove'
)
$script:SuiteRun = [Guid]::NewGuid().ToString('N')
$script:LedgerOwners = @('S-1-5-18', 'S-1-5-32-544')
if (-not ('RooIndustriesSuiteFolderLog' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
public sealed class RooIndustriesSuiteFolderLog : IDisposable
{
    readonly FileSystemWatcher watcher;
    readonly string log;
    readonly object gate = new object();
    volatile bool failed;
    public RooIndustriesSuiteFolderLog(string folder, string log)
    {
        this.log = log;
        watcher = new FileSystemWatcher(folder, "roo-industries-*");
        watcher.NotifyFilter = NotifyFilters.DirectoryName;
        watcher.InternalBufferSize = 65536;
        watcher.Created += (sender, change) => Write(change.Name);
        watcher.Renamed += (sender, change) => Write(change.Name);
        watcher.Error += (sender, change) => { failed = true; Write("|missed"); };
        watcher.EnableRaisingEvents = true;
    }
    public bool Failed { get { return failed; } }
    void Write(string line)
    {
        lock (gate)
        {
            try { File.AppendAllText(log, line + Environment.NewLine); }
            catch (Exception)
            {
                failed = true;
                try { File.AppendAllText(log + ".missed", ""); } catch (Exception) { }
            }
        }
    }
    public void Dispose() { watcher.Dispose(); }
}
'@
}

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

function Get-TestFolderNames {
    $temp = [IO.Path]::GetTempPath()
    return @(Get-ChildItem -LiteralPath $temp -Directory -Filter 'roo-industries-*' -Force | ForEach-Object { $_.Name })
}

function Get-TaskPrograms($Task) {
    foreach ($action in @($Task.Actions)) {
        $program = [string]$action.Execute
        $arguments = [string]$action.Arguments
        if (-not $program.Trim('"')) { continue }
        $wrapped = '^--headless\s+(?:"([^"]+)"|(\S+))\s*(.*)$'
        if ((Split-Path $program.Trim('"') -Leaf) -ieq 'conhost.exe' -and $arguments -match $wrapped) {
            $program = $Matches[1] + $Matches[2]
            $arguments = $Matches[3]
        }
        $leaf = (Split-Path $program.Trim('"') -Leaf) -replace '\.exe$', ''
        $helper = '&call "[^"]+\\Start-RooIndustriesHelper\.cmd" " \?([^?"]+)'
        if ($leaf -ieq 'cmd' -and $arguments -match $helper) { $program = $Matches[1] }
        elseif ($leaf -in @('powershell', 'pwsh') -and $arguments -match '(?i)(?:^|\s)-File\s+(?:"([^"]+)"|(\S+))') {
            $program = $Matches[1] + $Matches[2]
        }
        $program.Trim('"')
    }
}

function Test-SuiteTrace($Trace, $Folder) {
    if ($Trace.task) {
        try {
            $inside = @(Get-TaskPrograms $Trace.task | Where-Object {
                $full = if ($_ -match '^[A-Za-z]:\\') { Get-RooIndustriesDataRootMarkerName $_ } else { '' }
                $full.StartsWith($Folder.marker + '\', [StringComparison]::Ordinal)
            })
            return $inside.Count -gt 0
        } catch { return $false }
    }
    $root = $Trace.name.Split('|')[0]
    return $root -eq $Folder.marker -or $root.StartsWith($Folder.marker + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Remove-SuiteTrace($Trace, $Owned) {
    if ($Trace.task) {
        $fresh = Get-ScheduledTask -TaskPath $Trace.task.TaskPath -TaskName $Trace.task.TaskName -ErrorAction SilentlyContinue
        if (-not $fresh) { return '(gone before removal)' }
        $Trace.task = $fresh
        $tied = @($Owned | Where-Object { Test-SuiteTrace $Trace $_ })
        if (-not $tied.Count) { return '(kept: its action changed before removal)' }
        $fresh | Stop-ScheduledTask -ErrorAction SilentlyContinue
        $fresh | Unregister-ScheduledTask -Confirm:$false
        return '(removed)'
    }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($Trace.key, $true)
    if (-not $key) { return '(gone before removal)' }
    try { $key.DeleteValue($Trace.name, $false) } finally { $key.Dispose() }
    return '(removed)'
}

function Get-SuiteFolders($Record, [string[]]$Names) {
    $temp = [IO.Path]::GetTempPath()
    foreach ($name in @($Names | Where-Object { $_ -like 'roo-industries-*' -and $_ -notmatch '[\\/]' } | Sort-Object -Unique)) {
        $folder = [IO.DirectoryInfo]::new((Join-Path $temp $name))
        if (-not $folder.Exists) { continue }
        $marker = [IO.FileInfo]::new((Join-Path $folder.FullName $script:RooIndustriesFixtureMarker))
        if (-not $marker.Exists) { continue }
        $links = ($folder.Attributes -bor $marker.Attributes) -band [IO.FileAttributes]::ReparsePoint
        $token = if (-not $links -and $marker.Length -le 64) { [IO.File]::ReadAllText($marker.FullName) } else { '' }
        $owned = $token -ceq $Record.token
        $canonical = Get-RooIndustriesDataRootMarkerName $folder.FullName
        [pscustomobject]@{ path = $folder.FullName; marker = $canonical; owned = $owned }
    }
}

function Clear-SuiteRecord($Record, [string[]]$Names, [bool]$Incomplete) {
    $folders = @(Get-SuiteFolders $Record $Names)
    $owned = @($folders | Where-Object { $_.owned })
    $messages = New-Object System.Collections.Generic.List[string]
    foreach ($folder in @($folders | Where-Object { -not $_.owned })) {
        $messages.Add($folder.path + ' (kept: its test-fixture mark does not carry this suite''s token)')
    }
    foreach ($trace in @(Get-SuiteTraces | Where-Object { $_.id -notin $Record.before })) {
        if (-not @($owned | Where-Object { Test-SuiteTrace $trace $_ }).Count) {
            $messages.Add($trace.id + ' (kept: not tied to a test folder this suite marked)')
            continue
        }
        try { $messages.Add($trace.id + ' ' + (Remove-SuiteTrace $trace $owned)) }
        catch { $messages.Add($trace.id + ' (could not be removed: ' + $_.Exception.Message + ')') }
    }
    if ($Incomplete -or $Names -contains '|missed' -or [IO.File]::Exists($Record.log + '.missed')) {
        $messages.Add('the record of test folders this suite made is incomplete; values and tasks it could not tie were kept')
    }
    return $messages.ToArray()
}

function Read-SuiteFolderLog($Record) {
    if (-not [IO.File]::Exists($Record.log)) { return @() }
    return @([IO.File]::ReadAllLines($Record.log))
}

function Remove-SuiteRecord($Record) {
    foreach ($path in @($Record.log, ($Record.log + '.missed'), $Record.path)) { [IO.File]::Delete($path) }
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
        path = $File.FullName; log = [IO.Path]::ChangeExtension($File.FullName, '.folders')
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
        $cleared = @(Clear-SuiteRecord $record (Read-SuiteFolderLog $record) $false)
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
    $record | Add-Member -NotePropertyName log -NotePropertyValue ([IO.Path]::ChangeExtension($path, '.folders'))
    $record | Add-Member -NotePropertyName folders -NotePropertyValue @(Get-TestFolderNames)
    $watcher = [RooIndustriesSuiteFolderLog]::new([IO.Path]::GetTempPath(), $record.log)
    $record | Add-Member -NotePropertyName watcher -NotePropertyValue $watcher
    return $record
}

function Complete-SuiteRecord($Record) {
    $Record.watcher.Dispose()
    $problem = Get-LedgerProblem
    if ($problem) {
        $messages = @('the Baseline record folder ' + $problem + '; nothing of this suite was removed')
        $messages += @(Get-SuiteTraces | Where-Object { $_.id -notin $Record.before } | ForEach-Object { $_.id + ' (kept)' })
    } else {
        $appeared = @(Get-TestFolderNames | Where-Object { $_ -notin $Record.folders })
        $messages = @(Clear-SuiteRecord $Record (@(Read-SuiteFolderLog $Record) + $appeared) $Record.watcher.Failed)
        Remove-SuiteRecord $Record
    }
    foreach ($message in $messages) { Write-Host ('LEFTOVER ' + $message) }
    return $messages
}
