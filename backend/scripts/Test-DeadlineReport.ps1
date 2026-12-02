$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
$root = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-deadline-report-' + [Guid]::NewGuid().ToString('N'))
$token = 'Local\RooIndustriesDeadlineReport-' + [Guid]::NewGuid().ToString('N')
$signal = [Threading.Semaphore]::new(0, [int]::MaxValue, $token)
$everyone = New-Object Security.Principal.SecurityIdentifier 'S-1-1-0'
$deny = New-Object Security.AccessControl.FileSystemAccessRule($everyone, 'CreateFiles', 'Deny')
$script:failures = 0

function Check([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "PASS $Message" } else { Write-Host "FAIL $Message"; $script:failures++ }
}

function Invoke-Fixture([string]$Folder, [Text.Encoding]$Encoding, [bool]$Denied) {
    [IO.Directory]::CreateDirectory($Folder) | Out-Null
    if ($Denied) {
        $acl = Get-Acl -LiteralPath $Folder
        $acl.AddAccessRule($deny)
        Set-Acl -LiteralPath $Folder -AclObject $acl
    }
    $start = [Diagnostics.ProcessStartInfo]::new('powershell.exe')
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $root 'fixture.ps1') + '"'
    $start.StandardErrorEncoding = $Encoding
    $start.EnvironmentVariables['ROO_INDUSTRIES_DEADLINE_RECORDS'] = Join-Path $Folder 'fixture.deadline'
    $start.EnvironmentVariables['ROO_INDUSTRIES_DEADLINE_SIGNAL'] = $token
    $run = [RooIndustriesJobChild]::Start($start)
    try { $run.Finish(120000, 'The deadline report fixture') } finally {
        $run.Dispose()
        if ($Denied) {
            $acl = Get-Acl -LiteralPath $Folder
            $null = $acl.RemoveAccessRule($deny)
            Set-Acl -LiteralPath $Folder -AclObject $acl
        }
    }
    Check $signal.WaitOne(0) "The fixture's deadline raised the run signal ($Folder)"
    return $run.Error
}

function Get-Shown([string]$Folder, [string]$ErrorText) {
    $shown = Get-RooIndustriesDeadlineReport $Folder 'fixture.deadline' $token $ErrorText
    $text = $shown.ToArray() -join "`n--`n"
    $text = $text.Replace($Folder, 'FOLDER')
    $text = [regex]::Replace($text, 'fixture\.deadline\.[0-9a-f]{32}', 'RECORD')
    $text = [regex]::Replace($text, 'powershell\.exe \d+', 'powershell.exe PID')
    $text = [regex]::Replace($text, '\(\d+ bytes\)', '(N bytes)')
    return [regex]::Replace($text, '(Record length [^:]+: )\d+', '$1N')
}

try {
    [IO.Directory]::CreateDirectory($root) | Out-Null
    $stdout = '0x63,0x61,0x66,0x82,0x2D,0x62,0x65,0x66,0x6F,0x72,0x65,0x0D,0x61,0x66,0x74,0x65,0x72,0x0A'
    $stderr = '0x63,0x61,0x66,0xC3,0xA9,0x2D,0x73,0x74,0x64,0x65,0x72,0x72,0x0A'
    $command = '$o=[Console]::OpenStandardOutput();$o.Write([byte[]](' + $stdout + '),0,18);$o.Flush();'
    $command += '$e=[Console]::OpenStandardError();$e.Write([byte[]](' + $stderr + '),0,13);$e.Flush();Start-Sleep 60'
    $fixture = @(
        ". '" + (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1').Replace("'", "''") + "'"
        '$start = [Diagnostics.ProcessStartInfo]::new(''powershell.exe'')'
        '$start.RedirectStandardOutput = $true'
        '$start.RedirectStandardError = $true'
        '$start.Arguments = ''-NoProfile -Command ' + $command.Replace("'", "''") + ''''
        '$start.StandardOutputEncoding = [Text.Encoding]::GetEncoding(437)'
        '$start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)'
        '$child = [RooIndustriesJobChild]::Start($start)'
        'try { $child.Finish(2000, ''The report fixture'') } catch { } finally { $child.Dispose() }'
    ) -join [Environment]::NewLine
    [IO.File]::WriteAllText((Join-Path $root 'fixture.ps1'), $fixture)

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
        Check ((Get-Shown $denied $errorText) -ceq $fileView) "The stderr copy shows exactly what the record files show $label"
        $rawOnly = @($lines | Where-Object { $_ -notmatch ' text [A-Za-z0-9+/=]+ Deadline record end ' }) -join "`n"
        $rawView = Get-Shown $denied $rawOnly
        Check $rawView.Contains('Stdout bytes: caf\x82-before\rafter\n') "The raw stderr copy shows the original bytes $label"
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
} finally {
    foreach ($folder in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
        $acl = Get-Acl -LiteralPath $folder.FullName
        $null = $acl.RemoveAccessRule($deny)
        Set-Acl -LiteralPath $folder.FullName -AclObject $acl
    }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
    $signal.Dispose()
}
Check (-not (Test-Path -LiteralPath $root)) 'The deadline report fixture is removed'
if ($script:failures -ne 0) { exit 1 }
