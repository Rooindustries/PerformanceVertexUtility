. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot '..\..\tools\validation\Shared\FixtureTree.ps1')
$RooIndustriesJobChildSource = Join-Path $PSScriptRoot '..\..\tools\validation\Shared\JobChild.cs'
if ($null -eq ('RooIndustriesJobChild' -as [type])) {
    Add-Type -Path $RooIndustriesJobChildSource -IgnoreWarnings
}
$null = [RooIndustriesJobChild]::DeadlineRecords

function ConvertTo-RooIndustriesEscapedBytes([byte[]]$Bytes) {
    $escaped = New-Object Text.StringBuilder
    foreach ($byte in $Bytes) {
        if ($byte -eq 92) { [void]$escaped.Append('\\') }
        elseif ($byte -eq 10) { [void]$escaped.Append('\n') }
        elseif ($byte -eq 13) { [void]$escaped.Append('\r') }
        elseif ($byte -ge 32 -and $byte -lt 127) { [void]$escaped.Append([char]$byte) }
        else { [void]$escaped.Append(('\x{0:X2}' -f $byte)) }
    }
    return $escaped.ToString()
}

function Stop-RooIndustriesRemoverProcess([Diagnostics.Process]$Process) {
    try {
        if (-not $Process.HasExited) { $Process.Kill() }
        Wait-RooIndustriesValidationProcess $Process 10
    } catch { throw "Could not stop remover PID $($Process.Id): $($_.Exception.Message)" }
    finally { $Process.Dispose() }
}

function Get-RooIndustriesCompleteText([byte[]]$Bytes, [string]$Token) {
    $text = [Text.Encoding]::UTF8.GetString($Bytes)
    $marker = 'Record length ' + $Token + ': '
    $trailer = $text.LastIndexOf($marker, [StringComparison]::Ordinal)
    if ($trailer -lt 0 -or $text.Substring($trailer + $marker.Length) -notmatch '^(\d+)\r?\n\z') { return $null }
    $length = 0L
    if (-not [long]::TryParse($Matches[1], [ref]$length)) { return $null }
    if ([Text.Encoding]::UTF8.GetByteCount($text.Substring(0, $trailer)) -ne $length) { return $null }
    return $text
}

function Get-RooIndustriesDeadlineReport([string]$Root, [string]$RecordName, [string]$Token, [string]$ErrorText) {
    $shown = New-Object System.Collections.Generic.List[string]
    $problems = New-Object System.Collections.Generic.List[string]
    $records = @{}
    try {
        $files = @(Get-ChildItem -LiteralPath $Root -File -ErrorAction Stop | Where-Object { $_.Name.StartsWith($RecordName + '.') })
        foreach ($file in $files) { $records[[IO.Path]::GetFileNameWithoutExtension($file.Name)] = @{} }
    } catch { $problems.Add('the record folder could not be listed: ' + $_.Exception.Message) }
    $opening = 'Deadline record start ' + $Token + ' '
    $closing = ' Deadline record end ' + $Token
    foreach ($line in @([string]$ErrorText -split "`r?`n")) {
        if (-not $line.StartsWith($opening, [StringComparison]::Ordinal)) { continue }
        try {
            if (-not $line.EndsWith($closing, [StringComparison]::Ordinal)) { throw 'the block is cut' }
            $parts = $line.Substring($opening.Length, $line.Length - $opening.Length - $closing.Length).Split(' ')
            if ($parts.Count -ne 3 -or $parts[1] -notin @('raw', 'text')) { throw 'the block is malformed' }
            if (-not $parts[0].StartsWith($RecordName + '.')) { throw 'the block names another record' }
            $bytes = [Convert]::FromBase64String($parts[2])
            if (-not $records.ContainsKey($parts[0])) { $records[$parts[0]] = @{} }
            $records[$parts[0]][$parts[1]] = $bytes
        } catch {
            $escaped = ConvertTo-RooIndustriesEscapedBytes ([Text.Encoding]::UTF8.GetBytes($line))
            $shown.Add("A deadline record block in the test's stderr could not be read ($($_.Exception.Message)): $escaped")
        }
    }
    foreach ($name in @($records.Keys | Sort-Object)) {
        $record = Join-Path $Root $name
        $textRecord = $record + '.txt'
        $rawRecord = $record + '.raw'
        $notes = New-Object System.Collections.Generic.List[string]
        $texts = New-Object System.Collections.Generic.List[object]
        if ($null -ne $records[$name]['text']) { $texts.Add($records[$name]['text']) }
        try { if (Test-Path -LiteralPath $textRecord) { $texts.Add([IO.File]::ReadAllBytes($textRecord)) } }
        catch { $notes.Add("Text record $textRecord could not be read: $($_.Exception.Message)") }
        $complete = $null
        foreach ($bytes in $texts) { if ($null -eq $complete) { $complete = Get-RooIndustriesCompleteText $bytes $Token } }
        if ($null -ne $complete) {
            $shown.Add($complete)
            $copied = $records[$name]['raw']
            $source = "from the test's stderr"
            $copy = $records[$name]['text']
            $textCopied = $null -ne $copy -and $null -ne (Get-RooIndustriesCompleteText $copy $Token)
            if ($null -eq $copied -and $textCopied) {
                $source = 'from disk'
                try { if (Test-Path -LiteralPath $rawRecord) { $copied = [IO.File]::ReadAllBytes($rawRecord) } }
                catch { $shown.Add("Raw record $rawRecord could not be read: $($_.Exception.Message)") }
            }
            if ($null -ne $copied) {
                $escaped = ConvertTo-RooIndustriesEscapedBytes $copied
                $heading = "Raw record $rawRecord ($($copied.Length) bytes, $source), escaped:"
                $shown.Add($heading + [Environment]::NewLine + $escaped)
            }
            continue
        }
        foreach ($bytes in $texts) { $notes.Add("Text record $textRecord is partial ($($bytes.Length) bytes)") }
        if ($notes.Count -eq 0) { $notes.Add("Text record $textRecord is missing") }
        $why = $notes.ToArray() -join '. '
        $raw = $records[$name]['raw']
        try { if ($null -eq $raw -and (Test-Path -LiteralPath $rawRecord)) { $raw = [IO.File]::ReadAllBytes($rawRecord) } }
        catch { $why += ". Raw record $rawRecord could not be read: $($_.Exception.Message)" }
        if ($null -eq $raw) {
            $shown.Add("$why. Raw record $rawRecord is missing")
            continue
        }
        $escaped = ConvertTo-RooIndustriesEscapedBytes $raw
        $shown.Add("$why. Raw record $rawRecord ($($raw.Length) bytes), escaped:" + [Environment]::NewLine + $escaped)
    }
    return [pscustomobject]@{ shown = $shown; problems = $problems }
}

function Format-RooIndustriesScript([string]$Template, [hashtable]$Values) {
    $names = @($Values.Keys | Sort-Object Length -Descending | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $quote = [Management.Automation.Language.CodeGeneration]
    $escape = { param($Found) $quote::EscapeSingleQuotedStringContent($Values[$Found.Value]) }
    return [regex]::Replace($Template, $names, $escape)
}

function Get-RooIndustriesLimitedHelper([string]$Folder) {
    $helper = Join-Path $Folder 'limited-helper.dll'
    if (Test-Path -LiteralPath $helper) { return $helper }
    $options = [CodeDom.Compiler.CompilerParameters]::new([string[]]@('System.dll', 'System.Core.dll'), $helper)
    $compiler = [Microsoft.CSharp.CSharpCodeProvider]::new()
    $built = $compiler.CompileAssemblyFromFile($options, [string[]]@($RooIndustriesJobChildSource))
    $problems = @($built.Errors | Where-Object { -not $_.IsWarning })
    if ($problems.Count -ne 0) { throw ('The limited helper could not be built: ' + ($problems -join '; ')) }
    return $helper
}

function Start-RooIndustriesLimited([string]$Folder, [string]$Script, $Launches) {
    $name = Join-Path $Folder ('limited-' + [Guid]::NewGuid().ToString('N'))
    $helper = Get-RooIndustriesLimitedHelper $Folder
    $values = @{ MARKER = $name + '.marker'; ERRORS = $name + '.errors'; HELPER = $helper }
    $announce = @'
$ErrorActionPreference = 'Stop'
$limitedErrors = 'ERRORS'
trap { [IO.File]::AppendAllText($limitedErrors, ($_ | Out-String)); break }
Add-Type -Path 'HELPER'
[RooIndustriesJobChild]::ContainSelf()
$started = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToFileTimeUtc()
[IO.File]::WriteAllText('MARKER.tmp', [string]$PID + ' ' + $started)
[IO.File]::Move('MARKER.tmp', 'MARKER')
'@
    $Script = (Format-RooIndustriesScript $announce $values) + "`n" + $Script
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Script))
    $line = '/trustlevel:0x20000 "' + (Join-Path $env:SystemRoot 'System32\conhost.exe') + ' --headless powershell.exe'
    $line += ' -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $encoded + '"'
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\runas.exe'), $line)
    $runas = [RooIndustriesJobChild]::Start($start)
    $launch = [pscustomobject]@{ runas = $runas; command = $encoded; marker = $values.MARKER; errors = $values.ERRORS
        identity = $null; target = $null }
    $Launches.Add($launch)
    if (-not $runas.WaitForExit(60000)) { $runas.Stop('runas /trustlevel did not finish: ' + (Get-RooIndustriesLimitedSaid $launch)) }
    $said = 'runas /trustlevel failed with exit code ' + $runas.ExitCode + ': '
    if ($runas.ExitCode -ne 0) { throw ($said + (Get-RooIndustriesLimitedSaid $launch)) }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($null -eq ($identity = Read-RooIndustriesLimitedMarker $launch.marker)) {
        if ($clock.Elapsed.TotalSeconds -ge 60) {
            $state = if ([IO.File]::Exists($launch.marker)) { 'invalid or unreadable' }
                elseif ([IO.File]::Exists($launch.marker + '.tmp')) { 'unfinished' }
                else { 'missing' }
            $said = Get-RooIndustriesLimitedSaid $launch
            throw "Non-elevated startup marker $state after 60 s (runas exit $($runas.ExitCode)). $said"
        }
        Start-Sleep -Milliseconds 100
    }
    $launch.target = Get-RooIndustriesLimitedTarget $identity
    $launch.identity = $identity
    return $launch
}

function Read-RooIndustriesLimitedMarker([string]$Path) {
    try { $text = [IO.File]::ReadAllText($Path) } catch { return $null }
    if ($text -notmatch '^([1-9][0-9]{0,8}) ([1-9][0-9]{17})\z') { return $null }
    return [pscustomobject]@{ id = [int]$Matches[1]; started = [long]$Matches[2] }
}

function Get-RooIndustriesLimitedTarget($Identity) {
    if ([long]$Identity.started -le 0) { throw "Process $($Identity.id) has no known start time to match" }
    try { $process = [Diagnostics.Process]::GetProcessById($Identity.id) } catch [ArgumentException] { return $null }
    try {
        $null = $process.Handle
        $started = $process.StartTime.ToFileTimeUtc()
    } catch {
        $problem = $_.Exception.Message
        $ended = $false
        try { $ended = $process.HasExited } catch { $problem += ' ' + $_.Exception.Message }
        $process.Dispose()
        if ($ended) { return $null }
        throw "Process $($Identity.id) could not be identified: $problem"
    }
    if ($started -gt 0 -and $started -eq $Identity.started) { return $process }
    $process.Dispose()
    if ($started -le 0) { throw "Process $($Identity.id) has no readable start time" }
    return $null
}

function Get-RooIndustriesLimitedSaid($Launch) {
    $said = $Launch.runas.Output + $Launch.runas.Error
    try {
        $failed = if (Test-Path -LiteralPath $Launch.errors) { Read-RooIndustriesSharedText $Launch.errors }
        if ($failed) { $said += "`nThe non-elevated process failed: " + $failed }
    } catch { $said += "`nThe non-elevated process's errors could not be read: " + $_.Exception.Message }
    return $said
}

function Test-RooIndustriesLimitedEnded($Launch) {
    if ($null -eq $Launch.identity) { return $false }
    return $null -eq $Launch.target -or $Launch.target.HasExited
}

function Stop-RooIndustriesTestProcess($Process) {
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) { $Process.Kill() }
        if (-not $Process.WaitForExit(15000)) { "process $($Process.Id) was still running 15 s after it was ended" }
    } catch {
        if (-not $Process.HasExited) { "process $($Process.Id) could not be stopped: $($_.Exception.Message)" }
    }
}

function Stop-RooIndustriesLimited($Launch) { Stop-RooIndustriesTestProcess $Launch.target }

function Invoke-RooIndustriesUninstallFixture {
    param([string]$ScriptPath, [guid]$FixtureId, [string[]]$Folders, [string]$MarkerKey, [string[]]$UserKeys=@())
    foreach ($folder in $Folders) {
        if (Test-Path -LiteralPath $folder) { throw "Fixture path already exists: $folder" }
    }
    Start-RooIndustriesFixtureGuard -MachineKeys @($MarkerKey) -CurrentUserKeys $UserKeys -Folders $Folders
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -FixtureId {1}' -f `
        $ScriptPath,$FixtureId
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'), $arguments)
    $job = [RooIndustriesJobChild]::Start($start)
    $problems = @()
    try {
        if (-not $job.WaitForExit(900000)) { $problems += "Fixture host did not finish: $ScriptPath" }
        elseif ($job.ExitCode) { $problems += "$ScriptPath exited with code $($job.ExitCode)." }
    } catch { $problems += $_.Exception.Message }
    finally {
        $stopped = $false
        try { $job.Dispose(); $stopped = $true }
        catch { $problems += "Fixture job failed to stop, folders retained: $($_.Exception.Message)" }
        $problems += @(($job.get_Output() + "`n" + $job.get_Error()) -split '\r?\n' -match 'step=fixture-')
        $job.Release()
        if ($stopped) {
            foreach ($folder in $Folders) {
                try {
                    Remove-RooIndustriesFixtureTree $folder -ResetDeny -IfPresent
                    if (Test-Path -LiteralPath $folder) { $problems += "Fixture folder remains: $folder" }
                } catch { $problems += "Could not delete $folder because $($_.Exception.Message)" }
            }
        }
        if ($problems.Count) { throw ($problems -join '; ') }
    }
}

function Get-RooIndustriesRemoverProcess($Invocation) {
    $identity = @{id = [int]$Invocation.processId; started = [long]$Invocation.creationTimeFileTimeUtc}
    $process = Get-RooIndustriesLimitedTarget $identity
    if (-not $process) { throw "Remover PID $($identity.id) exited or was reused." }
    return $process
}

function Start-RooIndustriesManualGovernor($DotNetPath, $HostDirectory, $PolicyRoot) {
    $dll = Join-Path $HostDirectory 'Optimizer.Host.dll'
    $request = Join-Path $PolicyRoot 'worker-request.json'
    $arguments = '"{0}" policy-run "{1}"' -f $dll, $request
    [RooIndustriesJobChild]::Start([Diagnostics.ProcessStartInfo]::new($DotNetPath, $arguments))
}

function Register-RooIndustriesGovernorLaunch($Worker, $Launches) {
    if ($Worker.hostRunning -ne $true) { return }
    $reported = $Worker.state.host
    $identity = @{id = [int]$reported.processId; started = [long]$reported.creationTimeFileTimeUtc}
    $process = Get-RooIndustriesLimitedTarget $identity
    if ($process) { $Launches.Add($process) }
}

function Wait-RooIndustriesGovernorLaunches($Launches) {
    foreach ($process in $Launches) {
        try {
            if (-not $process.WaitForExit(10000)) { "Governor PID $($process.Id) remained after task removal." }
        } catch { "Governor PID $($process.Id) exit check failed: $($_.Exception.Message)" }
        finally { $process.Dispose() }
    }
    $Launches.Clear()
}

function Close-RooIndustriesLimited($Launches, [double]$Seconds) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    foreach ($launch in $Launches) {
        $ended = $false
        while ($null -ne $launch.identity) {
            try { $ended = Test-RooIndustriesLimitedEnded $launch } catch { $ended = $false }
            if ($ended -or $clock.Elapsed.TotalSeconds -ge $Seconds) { break }
            Start-Sleep -Milliseconds 500
        }
        if ($null -eq $launch.identity) {
            "the non-elevated test process for $($launch.marker) could not be identified, so it was left to runas's job"
        } elseif (-not $ended) {
            "a non-elevated test process was still running after $Seconds s"
            try { Stop-RooIndustriesLimited $launch }
            catch { "a non-elevated test process could not be stopped: $($_.Exception.Message)" }
        }
        try { $launch.runas.Dispose() } catch { "runas could not be released: $($_.Exception.Message)" }
        if ($launch.target) { $launch.target.Dispose() }
    }
}

function Get-RooIndustriesValidationTemp {
    $temp = Get-RooIndustriesHelperTemp
    if ($temp) { return $temp }
    return [IO.Path]::GetTempPath()
}

function Assert-RooIndustriesValidationScript([string]$Path) {
    if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return }
    $leaf = $true
    for ($folder = Split-Path -Path ([IO.Path]::GetFullPath($Path)); $folder; $folder = Split-Path -Path $folder) {
        if (-not (Test-RooIndustriesHelperTempLevel $folder $leaf)) { throw ('An elevated check runs only scripts the signed-in account cannot change, and ' + $folder + ' is not an administrator-only folder.') }
        $leaf = $false
    }
}
