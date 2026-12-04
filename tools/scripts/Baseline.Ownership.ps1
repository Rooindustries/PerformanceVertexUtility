. (Join-Path $PSScriptRoot '..\..\backend\scripts\BrandCompatibility.Common.ps1')
$script:SuiteLedgers = Join-Path ([IO.Path]::GetTempPath()) 'RooIndustriesBaselineLedgers'
$script:SuiteMarkerKey = 'SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
$script:SuiteTraceKeys = @($script:SuiteMarkerKey, 'SOFTWARE\RooIndustries\OptimizationSuite\SuspendedForMove')
if (-not ('RooIndustriesSuiteFolderLog' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
public sealed class RooIndustriesSuiteFolderLog : IDisposable
{
    readonly FileSystemWatcher watcher;
    readonly string log;
    readonly object gate = new object();
    public RooIndustriesSuiteFolderLog(string folder, string log)
    {
        this.log = log;
        watcher = new FileSystemWatcher(folder, "roo-industries-*");
        watcher.NotifyFilter = NotifyFilters.DirectoryName;
        watcher.InternalBufferSize = 65536;
        watcher.Created += (sender, change) => Write(change.Name);
        watcher.Renamed += (sender, change) => Write(change.Name);
        watcher.Error += (sender, change) => Write("|missed");
        watcher.EnableRaisingEvents = true;
    }
    void Write(string line)
    {
        lock (gate)
        {
            try { File.AppendAllText(log, line + Environment.NewLine); }
            catch (Exception) { try { File.AppendAllText(log + ".missed", ""); } catch (Exception) { } }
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

function Test-SuiteTrace($Trace, $Folder) {
    if ($Trace.task) {
        $text = @($Trace.task.Actions | ForEach-Object { $_.Execute; $_.Arguments; $_.WorkingDirectory }) -join "`n"
        $named = $text.IndexOf($Folder.path, [StringComparison]::OrdinalIgnoreCase) -ge 0
        return $named -or $text.IndexOf($Folder.marker, [StringComparison]::OrdinalIgnoreCase) -ge 0
    }
    if ($Trace.key -ne $script:SuiteMarkerKey) { return $false }
    $root = $Trace.name.Split('|')[0]
    return $root -eq $Folder.marker -or $root.StartsWith($Folder.marker + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Remove-SuiteTrace($Trace) {
    if ($Trace.task) {
        $Trace.task | Stop-ScheduledTask -ErrorAction SilentlyContinue
        $Trace.task | Unregister-ScheduledTask -Confirm:$false
        return
    }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($Trace.key, $true)
    if (-not $key) { return }
    try { $key.DeleteValue($Trace.name, $false) } finally { $key.Dispose() }
}

function Clear-SuiteRecord($Record, [string[]]$Names) {
    $temp = [IO.Path]::GetTempPath()
    $owned = @(foreach ($name in @($Names | Where-Object { $_ -and $_ -ne '|missed' } | Sort-Object -Unique)) {
        $path = Join-Path $temp $name
        if (-not [IO.File]::Exists((Join-Path $path $script:RooIndustriesFixtureMarker))) { continue }
        [pscustomobject]@{ path = $path; marker = Get-RooIndustriesDataRootMarkerName $path }
    })
    $messages = New-Object System.Collections.Generic.List[string]
    foreach ($trace in @(Get-SuiteTraces | Where-Object { $_.id -notin $Record.before })) {
        if (-not @($owned | Where-Object { Test-SuiteTrace $trace $_ }).Count) {
            $messages.Add($trace.id + ' (kept: not tied to a marked test folder this suite made)')
            continue
        }
        try {
            Remove-SuiteTrace $trace
            $messages.Add($trace.id + ' (removed)')
        } catch { $messages.Add($trace.id + ' (could not be removed: ' + $_.Exception.Message + ')') }
    }
    if ($Names -contains '|missed' -or [IO.File]::Exists($Record.log + '.missed')) {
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

function Clear-AbandonedSuites {
    if (-not [IO.Directory]::Exists($script:SuiteLedgers)) { return @() }
    $messages = @()
    foreach ($file in @(Get-ChildItem -LiteralPath $script:SuiteLedgers -Filter '*.json' -File)) {
        $record = [pscustomobject]@{ path = $file.FullName; log = [IO.Path]::ChangeExtension($file.FullName, '.folders'); before = @() }
        try { $record.before = @(([IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json).before) }
        catch {
            $messages += 'stopped run: its record could not be read: ' + $_.Exception.Message
            Remove-SuiteRecord $record
            continue
        }
        Write-Host ('CLEARING what a stopped run recorded in ' + $file.Name)
        $messages += @(Clear-SuiteRecord $record (Read-SuiteFolderLog $record) | ForEach-Object { 'stopped run: ' + $_ })
        Remove-SuiteRecord $record
    }
    foreach ($message in $messages) { Write-Host ('LEFTOVER ' + $message) }
    return $messages
}

function Start-SuiteRecord {
    $id = [Guid]::NewGuid().ToString('N')
    $record = [pscustomobject]@{
        path = Join-Path $script:SuiteLedgers ($id + '.json')
        log = Join-Path $script:SuiteLedgers ($id + '.folders')
        before = @(Get-SuiteTraces | ForEach-Object { $_.id })
        folders = @(Get-TestFolderNames)
        watcher = $null
    }
    [void][IO.Directory]::CreateDirectory($script:SuiteLedgers)
    [IO.File]::WriteAllText($record.path, ($record | Select-Object before | ConvertTo-Json -Compress -Depth 3))
    $record.watcher = [RooIndustriesSuiteFolderLog]::new([IO.Path]::GetTempPath(), $record.log)
    return $record
}

function Complete-SuiteRecord($Record) {
    $Record.watcher.Dispose()
    $appeared = @(Get-TestFolderNames | Where-Object { $_ -notin $Record.folders })
    $messages = @(Clear-SuiteRecord $Record (@(Read-SuiteFolderLog $Record) + $appeared))
    Remove-SuiteRecord $Record
    foreach ($message in $messages) { Write-Host ('LEFTOVER ' + $message) }
    return $messages
}
