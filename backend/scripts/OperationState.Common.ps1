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

function Get-RooIndustriesOperationRecoverable([string]$Full, [string]$ExpectedSha256 = '') {
    $settled = [DateTime]::UtcNow.AddSeconds(-5)
    $started = @(Get-RooIndustriesOperationTemporaries $Full)
    if (@($started | Where-Object { $_.LastWriteTimeUtc -gt $settled }).Count -gt 0) { return $null }
    return @($started | Where-Object { Test-RooIndustriesOperationComplete $_.FullName $ExpectedSha256 } | Sort-Object LastWriteTimeUtc -Descending) | Select-Object -First 1
}

function Get-RooIndustriesOperationSourceFile([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    if ([IO.File]::Exists($full)) { return Get-Item -LiteralPath $full -Force }
    return Get-RooIndustriesOperationRecoverable $full
}

function Read-RooIndustriesOperationJson {
    param([Parameter(Mandatory=$true)][string]$Path, [string]$ExpectedSha256 = '')
    $full = [IO.Path]::GetFullPath($Path)
    $source = $full
    $bytes = $null
    for ($attempt = 0; $null -eq $bytes; $attempt++) {
        try {
            $stream = [IO.FileStream]::new($source, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try { $buffer = [IO.MemoryStream]::new(); $stream.CopyTo($buffer); $bytes = $buffer.ToArray() } finally { $stream.Dispose() }
        }
        catch {
            $failure = $_.Exception
            if ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
            if ($failure -is [IO.FileNotFoundException]) {
                if ($source -ne $full) { $source = $full; continue }
                $recent = [DateTime]::UtcNow.AddSeconds(-5)
                $started = Get-RooIndustriesOperationTemporaries $full
                $pending = @($started | Where-Object { $_.LastWriteTimeUtc -gt $recent })
                $finishing = 'The last apply is still finishing. Try again in a moment.'
                if ($attempt -ge 40 -and $pending.Count -gt 0) {
                    throw [IO.FileNotFoundException]::new($finishing, $full)
                }
                $settled = $attempt -ge 2 -and $pending.Count -eq 0 -and -not [IO.File]::Exists($full)
                $candidate = if ($settled -and $attempt -lt 40) { Get-RooIndustriesOperationRecoverable $full $ExpectedSha256 } else { $null }
                if ($null -ne $candidate) { $source = $candidate.FullName; continue }
                if ($settled -and -not [IO.File]::Exists($full)) { throw }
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
    $full = [IO.Path]::GetFullPath($Path)
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full)) | Out-Null
    $wait = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            $lease = [IO.FileStream]::new($full+'.lock',[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None,4096,[IO.FileOptions]::DeleteOnClose)
            break
        } catch {
            $failure = $_.Exception
            if ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
            $busy = $failure -is [UnauthorizedAccessException] -or ($failure -is [IO.IOException] -and ($failure.HResult -band 0xffff) -eq 32)
            if (-not $busy -or $wait.ElapsedMilliseconds -ge 3000) { throw }
            Start-Sleep -Milliseconds 25
        }
    }
    $candidate = if ([IO.File]::Exists($full)) { $null } else { Get-RooIndustriesOperationRecoverable $full }
    if ($null -ne $candidate) {
        try { [IO.File]::Move($candidate.FullName, $full) } catch { if (-not [IO.File]::Exists($full)) { $lease.Dispose(); throw } }
    }
    return $lease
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
