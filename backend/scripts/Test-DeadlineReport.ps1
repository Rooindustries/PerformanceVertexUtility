$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
$root = Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-deadline-report-' + [Guid]::NewGuid().ToString('N'))
$common = Join-Path $PSScriptRoot 'Validation.Common.Process.ps1'
$token = 'Local\RooIndustriesDeadlineReport-' + [Guid]::NewGuid().ToString('N')
$signal = [Threading.Semaphore]::new(0, [int]::MaxValue, $token)
$everyone = New-Object Security.Principal.SecurityIdentifier 'S-1-1-0'
$deny = New-Object Security.AccessControl.FileSystemAccessRule($everyone, 'CreateFiles', 'Deny')
$script:failures = 0

function Check([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "PASS $Message" } else { Write-Host "FAIL $Message"; $script:failures++ }
}

function Complete-Cleanup($Original, [string]$Fixture, [scriptblock[]]$Steps, [scriptblock]$Remove) {
    $problems = @(foreach ($step in $Steps) { try { $null = & $step } catch { $_.Exception.Message } })
    $kept = $null -ne $Remove -and ($null -ne $Original -or $problems.Count -ne 0)
    if ($null -ne $Remove -and -not $kept) { try { $null = & $Remove } catch { $problems += $_.Exception.Message } }
    if ($problems.Count -eq 0 -and -not $kept) { if ($null -ne $Original) { throw $Original }; return }
    $text = 'the cleanup of ' + $Fixture + ' was not complete'
    if ($kept) { $text = if ($problems.Count -eq 0) { $Fixture + ' was kept' } else { $text + ', so ' + $Fixture + ' was kept' } }
    if ($problems.Count -ne 0) { $text += ': ' + ($problems -join '; ') }
    if ($null -eq $Original) { throw ('The ' + $text.Substring(4)) }
    throw [InvalidOperationException]::new('The deadline report checks failed (' + $Original.Exception.Message + ') and ' + $text, $Original.Exception)
}

function Invoke-Fixture([string]$Folder, [Text.Encoding]$Encoding, [bool]$Denied) {
    [IO.Directory]::CreateDirectory($Folder) | Out-Null
    if ($Denied) {
        $acl = Get-Acl -LiteralPath $Folder
        $acl.AddAccessRule($deny)
        Set-Acl -LiteralPath $Folder -AclObject $acl
    }
    Assert-RooIndustriesValidationScript (Join-Path $root 'fixture.ps1')
    $start = [Diagnostics.ProcessStartInfo]::new('powershell.exe')
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $root 'fixture.ps1') + '"'
    $start.Arguments += ' "' + $common + '" "' + $root + '"'
    $start.StandardErrorEncoding = $Encoding
    $start.EnvironmentVariables['ROO_INDUSTRIES_DEADLINE_RECORDS'] = Join-Path $Folder 'fixture.deadline'
    $start.EnvironmentVariables['ROO_INDUSTRIES_DEADLINE_SIGNAL'] = $token
    $run = [RooIndustriesJobChild]::Start($start)
    $failure = $null
    try { $run.Finish(120000, 'The deadline report fixture') } catch { $failure = $_ } finally {
        Complete-Cleanup $failure $Folder @({ $run.Dispose() }, {
            if ($Denied) {
                $acl = Get-Acl -LiteralPath $Folder
                $null = $acl.RemoveAccessRule($deny)
                Set-Acl -LiteralPath $Folder -AclObject $acl
            }
        })
    }
    Check $signal.WaitOne(0) "The fixture's deadline raised the run signal ($Folder)"
    return $run.Error
}

function Get-Shown([string]$Folder, [string]$ErrorText) {
    $report = Get-RooIndustriesDeadlineReport $Folder 'fixture.deadline' $token $ErrorText
    $text = $report.shown.ToArray() -join "`n--`n"
    $text = $text.Replace($Folder, 'FOLDER')
    $text = [regex]::Replace($text, 'fixture\.deadline\.[0-9a-f]{32}', 'RECORD')
    $text = [regex]::Replace($text, 'powershell\.exe \d+', 'powershell.exe PID')
    $text = [regex]::Replace($text, '\(\d+ bytes\)', '(N bytes)')
    return [regex]::Replace($text, '(Record length [^:]+: )\d+', '$1N')
}

$trialFailure = $null
try {
    [IO.Directory]::CreateDirectory($root) | Out-Null
    $stdout = '0x63,0x61,0x66,0x82,0x2D,0x62,0x65,0x66,0x6F,0x72,0x65,0x0D,0x61,0x66,0x74,0x65,0x72,0x0A'
    $stderr = '0x63,0x61,0x66,0xC3,0xA9,0x2D,0x73,0x74,0x64,0x65,0x72,0x72,0x0A'
    $command = '$o=[Console]::OpenStandardOutput();$o.Write([byte[]](' + $stdout + '),0,18);$o.Flush();'
    $command += '$e=[Console]::OpenStandardError();$e.Write([byte[]](' + $stderr + '),0,13);$e.Flush();'
    $command += '[IO.File]::WriteAllText($env:ROO_INDUSTRIES_FIXTURE_READY,'''');Start-Sleep 60'
    $fixture = @(
        'param([string]$Common, [string]$Root)'
        '. $Common'
        '$start = [Diagnostics.ProcessStartInfo]::new(''powershell.exe'')'
        '$start.RedirectStandardOutput = $true'
        '$start.RedirectStandardError = $true'
        '$start.Arguments = ''-NoProfile -Command ' + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($command) + ''''
        '$start.StandardOutputEncoding = [Text.Encoding]::GetEncoding(437)'
        '$start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)'
        '$ready = Join-Path $Root ([Guid]::NewGuid().ToString(''N''))'
        '$start.EnvironmentVariables[''ROO_INDUSTRIES_FIXTURE_READY''] = $ready'
        '$child = [RooIndustriesJobChild]::Start($start)'
        '$clock = [Diagnostics.Stopwatch]::StartNew()'
        'while (-not (Test-Path -LiteralPath $ready) -and $clock.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 20 }'
        'if (-not (Test-Path -LiteralPath $ready)) { $child.Dispose(); exit 3 }'
        'try { $child.Finish(2000, ''The report fixture'') } catch { } finally { $child.Dispose() }'
    ) -join [Environment]::NewLine
    [IO.File]::WriteAllText((Join-Path $root 'fixture.ps1'), $fixture, [Text.UTF8Encoding]::new($true))

    $files = Join-Path $root 'files'
    $null = Invoke-Fixture $files ([Text.UTF8Encoding]::new($false)) $false
    $fileView = Get-Shown $files ''
    $cafe = 'caf' + [char]0xE9
    $said = 'Stdout (IBM437): ' + $cafe + "-before`rafter`n"
    Check $fileView.Contains($said) 'The text record shows the IBM437 stdout exactly, carriage return included'
    Check $fileView.Contains('Stderr (utf-8): ' + $cafe + "-stderr`n") 'The text record shows the UTF-8 stderr exactly'

    foreach ($outer in @([Text.Encoding]::GetEncoding(437), [Text.UTF8Encoding]::new($false))) {
        $label = '(' + $outer.WebName + ' stderr)'
        $denied = Join-Path $root ('denied-' + $outer.CodePage)
        $errorText = Invoke-Fixture $denied $outer $true
        $lines = @($errorText -split "`r?`n")
        Check (@(Get-ChildItem -LiteralPath $denied -File).Count -eq 0) "No record file could be written $label"
        $deniedView = Get-Shown $denied $errorText
        Check $deniedView.StartsWith($fileView + "`n--`n") "The stderr copy shows exactly what the record files show $label"
        $rawBytes = 'Stdout bytes: caf\x82-before\rafter\n'
        Check $deniedView.Contains($rawBytes) "The stderr copy also shows the raw record byte for byte $label"
        $rawOnly = @($lines | Where-Object { $_ -notmatch ' text [A-Za-z0-9+/=]+ Deadline record end ' }) -join "`n"
        $rawView = Get-Shown $denied $rawOnly
        Check $rawView.Contains($rawBytes) "The raw stderr copy shows the original bytes $label"
        $textFile = @(Get-ChildItem -LiteralPath $files -Filter '*.txt')[0]
        $kept = [IO.File]::ReadAllBytes($textFile.FullName)
        Remove-Item -LiteralPath $textFile.FullName
        Check ((Get-Shown $files '') -ceq $rawView) "The raw stderr copy shows exactly what the raw record file shows $label"
        [IO.File]::WriteAllBytes($textFile.FullName, $kept)
        $block = @($lines | Where-Object { $_.StartsWith('Deadline record start') -and $_.Contains(' raw ') })[0]
        $cutView = Get-Shown $denied $block.Substring(0, $block.Length - 20)
        Check $cutView.Contains('could not be read (the block is cut)') "A cut stderr copy is reported, not dropped $label"
    }
    $partial = Join-Path $root 'partial'
    [IO.Directory]::CreateDirectory($partial) | Out-Null
    $rawLine = @($lines | Where-Object { $_.StartsWith('Deadline record start') -and $_.Contains(' raw ') })[0]
    $textLine = @($lines | Where-Object { $_.StartsWith('Deadline record start') -and $_.Contains(' text ') })[0]
    $name = $rawLine.Split(' ')[4]
    $fullRaw = [Convert]::FromBase64String($rawLine.Split(' ')[6])
    $fullText = [Convert]::FromBase64String($textLine.Split(' ')[6])
    [IO.File]::WriteAllBytes((Join-Path $partial ($name + '.raw')), [byte[]]$fullRaw[0..([int]($fullRaw.Length / 3))])
    [IO.File]::WriteAllBytes((Join-Path $partial ($name + '.txt')), [byte[]]$fullText[0..([int]($fullText.Length / 3))])
    $partialView = Get-Shown $partial $rawLine
    $bothStreams = 'Stdout bytes: caf\x82-before\rafter\n', 'Stderr bytes: caf\xC3\xA9-stderr\n'
    $shownBoth = $partialView.Contains($bothStreams[0]) -and $partialView.Contains($bothStreams[1])
    Check $shownBoth 'A complete stderr copy wins over partial record files'
    $diskRaw = Join-Path $root 'disk-raw'
    [IO.Directory]::CreateDirectory($diskRaw) | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $diskRaw ($name + '.raw')), $fullRaw)
    Check ((Get-Shown $diskRaw $textLine).Contains($bothStreams[0])) 'A text copy from stderr still shows the raw record on disk'
    $huge = Join-Path $root 'huge'
    [IO.Directory]::CreateDirectory($huge) | Out-Null
    $hugeLength = 'Record length ' + $token + ': 9223372036854775808'
    $hugeText = 'Deadline: cut' + [Environment]::NewLine + $hugeLength + [Environment]::NewLine
    [IO.File]::WriteAllBytes((Join-Path $huge ($name + '.txt')), [Text.Encoding]::UTF8.GetBytes($hugeText))
    [IO.File]::WriteAllBytes((Join-Path $huge ($name + '.raw')), $fullRaw)
    $hugeView = ''
    try { $hugeView = Get-Shown $huge '' } catch { $hugeView = 'The report stopped: ' + $_.Exception.Message }
    Check $hugeView.Contains($bothStreams[0]) "A record length too large to count is a partial record: $hugeView"

    $unlisted = Get-RooIndustriesDeadlineReport (Join-Path $root 'missing') 'fixture.deadline' $token ''
    $apart = $unlisted.shown.Count -eq 0 -and $unlisted.problems.Count -eq 1
    Check $apart 'A record folder that cannot be listed is a reading problem, not a missed deadline'

    $data = Join-Path $root 'collector.bin'
    [IO.File]::WriteAllBytes($data, [byte[]]::new(8192))
    $holder = [IO.FileStream]::new($data, 'Open', 'ReadWrite', 'ReadWrite')
    $reading = $null
    $holderFailure = $null
    try {
        $holder.Lock(4096, 4096)
        $reading = [IO.FileStream]::new($data, 'Open', 'Read', 'ReadWrite', 4096, $true)
        $type = [RooIndustriesJobChild].GetNestedType('Collector', [Reflection.BindingFlags]::NonPublic)
        $collector = [Activator]::CreateInstance($type, @($reading, [Text.Encoding]::ASCII, $null))
        $null = $type.GetMethod('Next').Invoke($collector, $null)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $ended = $type.GetProperty('Ended')
        while (-not $ended.GetValue($collector) -and $clock.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 20 }
        $failure = $null
        $property = $type.GetProperty('Failure')
        if ($property) { $failure = $property.GetValue($collector) }
        $kept = $type.GetMethod('Bytes').Invoke($collector, $null).Length
        $message = "A read error keeps the bytes already read and is reported apart from the end of the output ($kept bytes)"
        Check ($failure -and $kept -eq 4096) $message
        $reader = [Runtime.Serialization.FormatterServices]::GetUninitializedObject([RooIndustriesJobChild])
        [RooIndustriesJobChild].GetField('output', [Reflection.BindingFlags]'NonPublic,Instance').SetValue($reader, $collector)
        $lineFailure = $null
        try { $null = $reader.ReadLine(1000, 'The failed reader') } catch { $lineFailure = $_.Exception.GetBaseException() }
        Check ($lineFailure -is [IO.IOException]) 'A line read after a failed read reports the failure, not the end of the output'
    } catch { $holderFailure = $_ } finally {
        Complete-Cleanup $holderFailure $data @({ if ($reading) { $reading.Dispose() } }, { $holder.Dispose() })
    }

    $pidFile = Join-Path $root 'breakaway.pid'
    $runnerScript = @(
        'param([string]$Common, [string]$PidFile)'
        '. $Common'
        '$ping = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot ''System32\PING.EXE''), ''-n 300 127.0.0.1'')'
        '$ping.RedirectStandardOutput = $true'
        '$ping.RedirectStandardError = $true'
        '$owned = [RooIndustriesJobChild]::Start($ping, $true)'
        '[IO.File]::WriteAllText($PidFile + ''.tmp'', [string]$owned.Id)'
        '[IO.File]::Move($PidFile + ''.tmp'', $PidFile)'
        'Start-Sleep 300'
    ) -join [Environment]::NewLine
    [IO.File]::WriteAllText((Join-Path $root 'runner.ps1'), $runnerScript, [Text.UTF8Encoding]::new($true))
    Assert-RooIndustriesValidationScript (Join-Path $root 'runner.ps1')
    $runnerStart = [Diagnostics.ProcessStartInfo]::new('powershell.exe')
    $runnerStart.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $root 'runner.ps1') + '"'
    $runnerStart.Arguments += ' "' + $common + '" "' + $pidFile + '"'
    $runnerStart.RedirectStandardOutput = $true
    $runnerStart.RedirectStandardError = $true
    $runner = [RooIndustriesJobChild]::Start($runnerStart)
    $runnerFailure = $null
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path -LiteralPath $pidFile) -and $clock.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 50 }
        $ping = [Diagnostics.Process]::GetProcessById([int][IO.File]::ReadAllText($pidFile))
        $runner.Process.Kill()
        Check $ping.WaitForExit(15000) 'A job that allows breakaway still ends its processes when its owner is killed'
    } catch { $runnerFailure = $_ } finally { Complete-Cleanup $runnerFailure 'the breakaway job fixture' @({ $runner.Dispose() }) }

    $queryOnly = Join-Path $root 'query-only.cs'
    [IO.File]::WriteAllText($queryOnly, @'
using System;
using System.Runtime.InteropServices;
public static class RooIndustriesQueryOnlyJob {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DuplicateHandle(
        IntPtr from, IntPtr source, IntPtr to, out IntPtr target, uint access, bool inherit, uint options);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle);
    public static IntPtr Narrow(IntPtr job) {
        IntPtr narrowed;
        if (!DuplicateHandle(GetCurrentProcess(), job, GetCurrentProcess(), out narrowed, 4, false, 0))
            throw new System.ComponentModel.Win32Exception();
        return narrowed;
    }
}
'@)
    Assert-RooIndustriesValidationScript $queryOnly
    Add-Type -Path $queryOnly
    $stuckStart = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\PING.EXE'), '-n 300 127.0.0.1')
    $stuckStart.RedirectStandardOutput = $true
    $stuckStart.RedirectStandardError = $true
    $stuck = [RooIndustriesJobChild]::Start($stuckStart)
    $field = [RooIndustriesJobChild].GetField('job', [Reflection.BindingFlags]'NonPublic,Instance')
    $full = $field.GetValue($stuck)
    $narrowed = [RooIndustriesQueryOnlyJob]::Narrow($full)
    $refused = ''
    $runningAfterDispose = $false
    $exitSeenAfterDispose = $false
    $stuckFailure = $null
    try {
        $field.SetValue($stuck, $narrowed)
        try { $stuck.Kill() } catch { $refused = $_.Exception.InnerException.Message }
        $field.SetValue($stuck, [IntPtr]::Zero)
        $stuck.Dispose()
        $runningAfterDispose = -not $stuck.HasExited -and -not $stuck.WaitForExit(0)
        if (-not $stuck.HasExited) { $stuck.Process.Kill() }
        $exitSeenAfterDispose = $stuck.WaitForExit(15000) -and $stuck.HasExited
    } catch { $stuckFailure = $_ } finally {
        Complete-Cleanup $stuckFailure 'the narrowed job fixture' @({ $field.SetValue($stuck, $full) }, { if (-not [RooIndustriesQueryOnlyJob]::CloseHandle($narrowed)) { throw 'The narrowed job handle could not be closed' } }, { $stuck.Dispose() })
    }
    Check ($refused -like '*still running*') "A job that cannot be ended is reported, not ignored: $refused"
    Check $runningAfterDispose 'A child still running at Dispose reads as running after Dispose'
    Check $exitSeenAfterDispose 'A child killed after Dispose reads as exited once it ends'

    $stopFolder = Join-Path $root 'undying'
    [IO.Directory]::CreateDirectory($stopFolder) | Out-Null
    $stopScript = @(
        'param([string]$Common, [string]$QueryOnly)'
        '. $Common'
        'Add-Type -Path $QueryOnly'
        '$writing = ''-NoProfile -Command while(1){[Console]::Out.Write(1234567890);[Threading.Thread]::SpinWait(50000)}'''
        '$writer = [Diagnostics.ProcessStartInfo]::new(''powershell.exe'', $writing)'
        '$writer.RedirectStandardOutput = $true'
        '$writer.RedirectStandardError = $true'
        '$undying = [RooIndustriesJobChild]::Start($writer)'
        '$clock = [Diagnostics.Stopwatch]::StartNew()'
        'while ($undying.Output.Length -lt 10000 -and $clock.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 20 }'
        '$field = [RooIndustriesJobChild].GetField(''job'', [Reflection.BindingFlags]''NonPublic,Instance'')'
        '$full = $field.GetValue($undying)'
        '$narrowed = [RooIndustriesQueryOnlyJob]::Narrow($full)'
        'try {'
        '    $field.SetValue($undying, $narrowed)'
        '    try { $undying.Stop(''The undying child did not end'') } catch { }'
        '} finally {'
        '    $field.SetValue($undying, $full)'
        '    $null = [RooIndustriesQueryOnlyJob]::CloseHandle($narrowed)'
        '    $undying.Dispose()'
        '}'
    ) -join [Environment]::NewLine
    [IO.File]::WriteAllText((Join-Path $root 'undying.ps1'), $stopScript, [Text.UTF8Encoding]::new($true))
    Assert-RooIndustriesValidationScript (Join-Path $root 'undying.ps1')
    $stopStart = [Diagnostics.ProcessStartInfo]::new('powershell.exe')
    $stopStart.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $root 'undying.ps1') + '"'
    $stopStart.Arguments += ' "' + $common + '" "' + $queryOnly + '"'
    $stopStart.RedirectStandardOutput = $true
    $stopStart.RedirectStandardError = $true
    $stopStart.EnvironmentVariables['ROO_INDUSTRIES_DEADLINE_RECORDS'] = Join-Path $stopFolder 'fixture.deadline'
    $stopStart.EnvironmentVariables['ROO_INDUSTRIES_DEADLINE_SIGNAL'] = $token
    $stopRun = [RooIndustriesJobChild]::Start($stopStart)
    $stopFailure = $null
    try { $stopRun.Finish(120000, 'The undying child fixture') } catch { $stopFailure = $_ } finally { Complete-Cleanup $stopFailure $stopFolder @({ $stopRun.Dispose() }) }
    Check $signal.WaitOne(0) 'Stopping a job that cannot be ended still raises the run signal'
    $ended = 'The undying child did not end (the child could not be ended: '
    $textRecord = @(Get-ChildItem -LiteralPath $stopFolder -Filter '*.txt')
    $rawRecord = @(Get-ChildItem -LiteralPath $stopFolder -Filter '*.raw')
    $text = if ($textRecord.Count -eq 1) { [IO.File]::ReadAllText($textRecord[0].FullName) } else { '' }
    $raw = ''
    if ($rawRecord.Count -eq 1) { $raw = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($rawRecord[0].FullName)) }
    Check $text.StartsWith('Deadline: ' + $ended) 'The deadline heading of a stop that could not end its job says so'
    Check $raw.StartsWith('Deadline: ' + $ended) 'The raw record of a stop that could not end its job says so'
    $why = $text.Contains('still running') -and $raw.Contains('still running')
    Check $why 'Both records carry why the job could not be ended'
    $rawSaid = [regex]::Match($raw, '(?s)Stdout bytes: (.*?)\r\nStderr bytes: ').Groups[1].Value
    $textSaid = [regex]::Match($text, '(?s)Stdout \([^)]*\): (.*?)\r\nStderr \(').Groups[1].Value
    $same = $rawSaid.Length -ge 10000 -and $rawSaid -ceq $textSaid
    Check $same "The raw and text records show the same output of a child still writing ($($rawSaid.Length), $($textSaid.Length))"
} catch { $trialFailure = $_ } finally {
    $steps = @(foreach ($folder in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
        {
            $acl = Get-Acl -LiteralPath $folder.FullName
            $null = $acl.RemoveAccessRule($deny)
            Set-Acl -LiteralPath $folder.FullName -AclObject $acl
        }.GetNewClosure()
    })
    $steps += { $signal.Dispose() }
    Complete-Cleanup $trialFailure $root $steps { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
}
Check (-not (Test-Path -LiteralPath $root)) 'The deadline report fixture is removed'
if ($script:failures -ne 0) { exit 1 }
