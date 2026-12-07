# Durable operation files shared by the CPU Set and uninstall queue executors.
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
$script:RooIndustriesReport = $null
if (-not (Get-Variable RooIndustriesDecidedPaths -ErrorAction Ignore)) { $script:RooIndustriesDecidedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
function Assert-RooIndustriesDistinctOperationPaths {
    param([string[]]$Paths)
    $seen=@{}
    foreach($path in $Paths){
        if([string]::IsNullOrWhiteSpace($path)){continue}
        $full=Get-RooIndustriesPathKey $path
        if($seen.ContainsKey($full)){throw 'Reviewed inputs, output files and journals must use separate paths.'}
        $seen[$full]=$true
    }
}

function Resolve-RooIndustriesPath([string]$Path, [string]$DefaultPath = '') {
    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = $DefaultPath }
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'A file path is required.' }
    if ($RooIndustriesDecidedPaths.Contains($Path)) { return $Path }
    $provider = $null; $drive = $null
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem') { throw ('The path must be a file system path: ' + $Path) }
    $full = [IO.Path]::GetFullPath($full)
    $null = $RooIndustriesDecidedPaths.Add($full)
    return $full
}

function Resolve-RooIndustriesCallerPaths([string[]]$Names, [switch]$Later) {
    $failure = $null
    foreach ($name in $Names) {
        $variable = Get-Variable -Name $name -Scope 1
        try {
            if ($variable.Value -is [array]) { $variable.Value = [string[]]@($variable.Value | ForEach-Object { Resolve-RooIndustriesPath $_ }) }
            elseif (-not [string]::IsNullOrWhiteSpace($variable.Value)) { $variable.Value = Resolve-RooIndustriesPath $variable.Value }
        } catch {
            if (-not $Later) { throw }
            if ($null -eq $failure) { $failure = $_ }
            $variable.Value = ''
        }
    }
    if ($Later) { return $failure }
}

function Get-RooIndustriesPathKey([string]$Path) {
    $full = Resolve-RooIndustriesPath $Path
    Add-RooIndustriesTemporaryFileType
    $tail = ''
    for ($at = $full; $at; $at = [IO.Path]::GetDirectoryName($at)) {
        $identity = [RooIndustriesTemporaryFile]::Identity($at)
        if ($identity) { return $identity + $tail.ToUpperInvariant() }
        $tail = '\' + [IO.Path]::GetFileName($at) + $tail
    }
    return $full.ToUpperInvariant()
}

function Get-RooIndustriesQueueControls([string]$JournalPath) {
    if (-not $JournalPath) { return $null }
    return [pscustomobject]@{ code = 'BULK_OPERATION_REJECTED'; message = 'OutputPath cannot replace queue control files.'; paths = @(($JournalPath + '.cancel'), ($JournalPath + '.lock')) }
}

function Write-RooIndustriesOperationJson {
    param([Parameter(Mandatory=$true)]$Value, [Parameter(Mandatory=$true)][string]$Path)
    $full = Resolve-RooIndustriesPath $Path
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full)) | Out-Null
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($Value | ConvertTo-Json -Depth 32))
    $file = New-RooIndustriesTemporaryFile $full
    try {
        $file.Stream.Write($bytes,0,$bytes.Length); $file.Stream.Flush($true)
        $file.Publish()
    } finally { $file.Dispose() }
}

function Exit-RooIndustriesReport([string]$Message, [object]$Report = $null, [string]$Code = 'REPORT_NOT_WRITTEN') {
    $failure = [ordered]@{ schemaVersion = 1; status = 'failed'; errors = @([pscustomobject]@{ code = $Code; message = $Message }) }
    if ($null -ne $Report) { $failure.report = $Report }
    [pscustomobject]$failure | ConvertTo-Json -Depth 34
    exit 1
}

function Open-RooIndustriesReport([string]$Path, [switch]$Later, [object]$Protected = $null) {
    if ([string]::IsNullOrWhiteSpace($Path)) { $script:RooIndustriesReport = $null; return }
    $report = $script:RooIndustriesReport
    if ($null -eq $report -or $report.path -cne $Path) {
        $report = [pscustomobject]@{ path = $Path; full = ''; refusal = ''; code = 'REPORT_NOT_WRITTEN' }
        try {
            $report.full = Resolve-RooIndustriesPath $Path
            if ($Protected -and (Get-RooIndustriesPathKey $report.full) -in @($Protected.paths | ForEach-Object { Get-RooIndustriesPathKey $_ })) { $report.code = $Protected.code; $report.refusal = $Protected.message }
            elseif (Test-Path -LiteralPath $report.full) { $report.refusal = 'Something is already saved at the report path, so this run stopped before changing anything: ' + $report.full }
        } catch { $report.refusal = 'The report path could not be used: ' + $_.Exception.Message }
        $script:RooIndustriesReport = $report
    }
    if ($report.refusal -and -not $Later) { Exit-RooIndustriesReport $report.refusal $null $report.code }
}

function Assert-RooIndustriesReportNotControl([string[]]$Paths) {
    $report = $script:RooIndustriesReport
    if ($null -eq $report -or -not $report.full) { return }
    $controls = @($Paths | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { Get-RooIndustriesPathKey $_ })
    if ($controls -ccontains (Get-RooIndustriesPathKey $report.full)) { Exit-RooIndustriesReport ('This run keeps track of its work in the file at the report path, so it stopped before changing anything: ' + $report.full) }
}

function Write-RooIndustriesReport([object]$Value, [string]$Path, [int]$Depth = 32) {
    $json = $Value | ConvertTo-Json -Depth $Depth
    if ([string]::IsNullOrWhiteSpace($Path)) { return $json }
    try {
        $report = $script:RooIndustriesReport
        if ($null -eq $report -or $report.path -cne $Path) { throw 'This run did not take the report path when it started.' }
        if ($report.refusal) { throw $report.refusal }
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($report.full)) | Out-Null
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
        $file = New-RooIndustriesTemporaryFile $report.full '.report.tmp'
        try { $file.Stream.Write($bytes, 0, $bytes.Length); $file.Publish($false) } finally { $file.Dispose() }
    } catch { Exit-RooIndustriesReport ('Nothing was written to the report path ' + $Path + ': ' + $_.Exception.Message) $Value }
    return $json
}

function Get-RooIndustriesOperationTemporaries([string]$Full) {
    $directory = [IO.Path]::GetDirectoryName($Full)
    if (-not [IO.Directory]::Exists($directory)) { return @() }
    $current = [regex]::Escape((Get-RooIndustriesTemporaryPrefix $Full)) + '[0-9a-f]{8}'
    $earlier = '(?i:' + [regex]::Escape([IO.Path]::GetFileName($Full)) + ')\.[0-9a-f]{32}'
    $shape = '^(?:' + $current + '|' + $earlier + ')\.tmp$'
    $files = Get-ChildItem -LiteralPath $directory -Filter '*.tmp' -File -Force -ErrorAction SilentlyContinue
    return @($files | Where-Object { $_.Name -cmatch $shape })
}

function Test-RooIndustriesOperationComplete([string]$Path, [string]$ExpectedSha256 = '') {
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    try {
        $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        $buffer = [IO.MemoryStream]::new()
        try { $stream.CopyTo($buffer) }
        finally { $stream.Dispose() }
        $bytes = $buffer.ToArray()
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $digest = [BitConverter]::ToString($hash.ComputeHash($bytes)).Replace('-', '') }
        finally { $hash.Dispose() }
        if ($ExpectedSha256 -and $digest -ne $ExpectedSha256) { return $false }
        $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff)
        if ([string]::IsNullOrWhiteSpace($text)) { return $false }
        return $null -ne ($text | ConvertFrom-Json)
    } catch { return $false }
}

function Test-RooIndustriesOperationWriteStarted([string]$Path) {
    $full = Resolve-RooIndustriesPath $Path
    if ([IO.File]::Exists($full)) { return $true }
    $started = Get-RooIndustriesOperationTemporaries $full
    if (@($started | Where-Object { Test-RooIndustriesOperationComplete $_.FullName }).Count -gt 0) { return $true }
    return [IO.File]::Exists($full)
}

function Restore-RooIndustriesOperationTemporary([string]$Full, [string]$ExpectedSha256 = '') {
    $settled = [DateTime]::UtcNow.AddSeconds(-5)
    $aged = @(Get-RooIndustriesOperationTemporaries $Full | Where-Object { $_.LastWriteTimeUtc -le $settled })
    foreach ($candidate in @($aged | Sort-Object LastWriteTimeUtc -Descending)) {
        if (-not (Test-RooIndustriesOperationComplete $candidate.FullName $ExpectedSha256)) { continue }
        try {
            [IO.File]::Move($candidate.FullName, $Full)
            return $true
        } catch {
            if ([IO.File]::Exists($Full)) { return $true }
        }
    }
    return $false
}

function Read-RooIndustriesOperationJson {
    param([Parameter(Mandatory=$true)][string]$Path, [string]$ExpectedSha256 = '')
    $full = Resolve-RooIndustriesPath $Path
    $bytes = $null
    for ($attempt = 0; $null -eq $bytes; $attempt++) {
        try {
            $stream = [IO.FileStream]::new($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try { $buffer = [IO.MemoryStream]::new(); $stream.CopyTo($buffer); $bytes = $buffer.ToArray() } finally { $stream.Dispose() }
        }
        catch {
            $failure = $_.Exception
            if ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
            if ($failure -is [IO.FileNotFoundException]) {
                $recent = [DateTime]::UtcNow.AddSeconds(-5)
                $started = Get-RooIndustriesOperationTemporaries $full
                $pending = @($started | Where-Object { $_.LastWriteTimeUtc -gt $recent })
                $finishing = 'The last apply is still finishing. Try again in a moment.'
                if ($attempt -ge 40 -and $pending.Count -gt 0) {
                    throw [IO.FileNotFoundException]::new($finishing, $full)
                }
                $settled = $attempt -ge 2 -and $pending.Count -eq 0 -and -not [IO.File]::Exists($full)
                $recovered = $settled -and $attempt -lt 40
                if ($recovered) {
                    $recovered = Restore-RooIndustriesOperationTemporary $full $ExpectedSha256
                    $recovered = $recovered -or [IO.File]::Exists($full)
                }
                if ($settled -and -not $recovered) { throw }
                Start-Sleep -Milliseconds 5
            } elseif ($attempt -lt 40 -and $failure -is [IO.IOException] -and ($failure.HResult -band 0xffff) -eq 32) {
                Start-Sleep -Milliseconds 25
            } else { throw }
        }
    }
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $digest = ([BitConverter]::ToString($hash.ComputeHash($bytes))).Replace('-','').ToLowerInvariant() } finally { $hash.Dispose() }
    if ($ExpectedSha256 -and $digest -ne $ExpectedSha256) { throw 'Reviewed input bytes changed; create and review a fresh preview.' }
    $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff)
    if ([string]::IsNullOrWhiteSpace($text)) { throw ('The operation file is empty: ' + $full) }
    return [pscustomobject]@{ sha256=$digest; data=($text | ConvertFrom-Json) }
}

function Lock-RooIndustriesOperation {
    param([Parameter(Mandatory=$true)][string]$Path)
    $full = Resolve-RooIndustriesPath $Path
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full)) | Out-Null
    for ($attempt = 0; ; $attempt++) {
        try {
            return [IO.FileStream]::new($full+'.lock',[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None,4096,[IO.FileOptions]::DeleteOnClose)
        } catch [UnauthorizedAccessException] {
            if ($attempt -ge 40) { throw }
            Start-Sleep -Milliseconds 25
        }
    }
}

function Get-RooIndustriesOperationOwner {
    return [pscustomobject]@{ machine=$env:COMPUTERNAME; userSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
}

function Assert-RooIndustriesOperationOwner {
    param($Owner)
    $current = Get-RooIndustriesOperationOwner
    if ($null -eq $Owner -or $Owner.machine -ine $current.machine -or $Owner.userSid -cne $current.userSid) {
        throw 'Operation belongs to a different computer or Windows user.'
    }
}
