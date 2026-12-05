# Durable operation files shared by the CPU Set and uninstall queue executors.
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
function Assert-RooIndustriesDistinctOperationPaths {
    param([string[]]$Paths)
    $seen=@{}
    foreach($path in $Paths){
        if([string]::IsNullOrWhiteSpace($path)){continue}
        $full=[IO.Path]::GetFullPath($path)
        if($seen.ContainsKey($full)){throw 'Reviewed inputs, output files and journals must use separate paths.'}
        $seen[$full]=$true
    }
}

$script:RooIndustriesReportMarker = '{"rooIndustriesReport":"5b0e7c2a-91d4-4f36-8a1e-c3f2d6b49e70"'

function Open-RooIndustriesReportPath([string]$Path, [switch]$ForWrite) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $full = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
    $marker = [Text.Encoding]::UTF8.GetBytes($script:RooIndustriesReportMarker)
    for ($attempt = 0; $attempt -lt 8; $attempt++) {
        if ($ForWrite) {
            [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full)) | Out-Null
            try { return [IO.FileStream]::new($full, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
            catch [IO.IOException] { if (-not [IO.File]::Exists($full)) { throw } }
        }
        $access = if ($ForWrite) { [IO.FileAccess]::ReadWrite } else { [IO.FileAccess]::Read }
        $share = if ($ForWrite) { [IO.FileShare]::None } else { [IO.FileShare]::ReadWrite }
        try { $stream = [IO.FileStream]::new($full, [IO.FileMode]::Open, $access, $share) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { if ($ForWrite) { continue } else { return $null } }
        $head = New-Object byte[] $marker.Length
        $count = 0
        while ($count -lt $head.Length) { $read = $stream.Read($head, $count, $head.Length - $count); if ($read -le 0) { break }; $count += $read }
        if ($count -eq $head.Length -and [Text.Encoding]::UTF8.GetString($head) -ceq $script:RooIndustriesReportMarker) {
            if ($ForWrite) { return $stream }
            $stream.Dispose(); return $null
        }
        $stream.Dispose()
        throw ("The report path already holds a file that isn't a report, so nothing was written to it: " + $full)
    }
    throw ('The report path kept changing, so nothing was written to it: ' + $full)
}

function Assert-RooIndustriesReportPath([string]$Path) { $null = Open-RooIndustriesReportPath $Path }

function Write-RooIndustriesReport([object]$Value, [string]$OutputPath, [int]$Depth = 32) {
    $json = $Value | ConvertTo-Json -Depth $Depth
    if ([string]::IsNullOrWhiteSpace($OutputPath)) { return $json }
    try {
        if (-not $json.StartsWith('{')) { throw 'A report must be a JSON object.' }
        $body = $json.Substring(1)
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($script:RooIndustriesReportMarker + $(if ($body.TrimStart().StartsWith('}')) { '' } else { ',' }) + $body)
        $stream = Open-RooIndustriesReportPath $OutputPath -ForWrite
    } catch {
        [pscustomobject]@{ schemaVersion = 1; status = 'failed'; errors = @([pscustomobject]@{ code = 'REPORT_NOT_WRITTEN'; message = $_.Exception.Message }); report = $Value } | ConvertTo-Json -Depth ($Depth + 1)
        exit 1
    }
    try {
        $stream.Position = 0
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.SetLength($bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
    return $json
}

function Write-RooIndustriesOperationJson {
    param([Parameter(Mandatory=$true)]$Value, [Parameter(Mandatory=$true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full)) | Out-Null
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($Value | ConvertTo-Json -Depth 32))
    $file = New-RooIndustriesTemporaryFile $full
    try {
        $file.Stream.Write($bytes,0,$bytes.Length); $file.Stream.Flush($true)
        $file.Publish()
    } finally { $file.Dispose() }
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
    $full = [IO.Path]::GetFullPath($Path)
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
    param([Parameter(Mandatory=$true)][string]$Path, [string]$ExpectedSha256 = '', [string]$Kind = '')
    $full = [IO.Path]::GetFullPath($Path)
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
    $changed = $ExpectedSha256 -and $digest -ne $ExpectedSha256
    $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff)
    try {
        if ([string]::IsNullOrWhiteSpace($text)) { throw ('The operation file is empty: ' + $full) }
        $data = $text | ConvertFrom-Json
    } catch { if ($changed) { throw 'Reviewed input bytes changed; create and review a fresh preview.' }; throw }
    Assert-RooIndustriesSavedFixtures $Kind $full $data
    if ($changed) { throw 'Reviewed input bytes changed; create and review a fresh preview.' }
    return [pscustomobject]@{ sha256=$digest; data=$data }
}

function Lock-RooIndustriesOperation {
    param([Parameter(Mandatory=$true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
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
