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

$script:RooIndustriesSavedFixtureFields = @{
    'optimizer-request' = @{ fixtureRoot = 'presence'; allowFixtureExecution = 'presence'; inventoryPath = 'presence'; timeoutSeconds = 'presence' }
    'bulk-plan' = @{ 'data.fixtureRoot' = 'value'; 'data.fixtureUninstallKey' = 'presence' }
    'bulk-journal' = @{ 'plan.fixtureRoot' = 'value'; 'plan.fixtureUninstallKey' = 'presence' }
    'cleanup-rollback' = @{ fixtureRoot = 'value' }
    'stutter-rollback' = @{ fixtureRoot = 'presence' }
}
$script:RooIndustriesPlacedFixtureKinds = @('optimizer-request', 'bulk-plan', 'bulk-journal')

function Assert-RooIndustriesSavedFixtures([string]$Kind, [string]$Path, $Saved) {
    if (-not $Kind) { return }
    $fields = $script:RooIndustriesSavedFixtureFields[$Kind]
    if ($null -eq $fields) { throw ('Unknown saved document kind: ' + $Kind) }
    $supplied = @(foreach ($name in $fields.Keys) {
        $value = $Saved
        foreach ($part in $name.Split('.')) { $property = if ($null -ne $value) { $value.PSObject.Properties[$part] }; $value = if ($property) { $property.Value } }
        if ($property -and ($fields[$name] -eq 'presence' -or [string]$value)) { $name }
    })
    if ($Kind -in $script:RooIndustriesPlacedFixtureKinds) { Assert-RooIndustriesFixtureSource $Path $supplied } else { Assert-RooIndustriesFixtureBuild -Data $supplied }
}

function Get-RooIndustriesOperationState([string]$Path, [string]$ExpectedSha256 = '') {
    $full = [IO.Path]::GetFullPath($Path)
    if ([IO.File]::Exists($full)) { return [pscustomobject]@{ path=$full; state='Live'; source=$full } }
    $left = @(Get-RooIndustriesOperationTemporaries $full | Sort-Object LastWriteTimeUtc -Descending)
    if (@($left | Where-Object { $_.LastWriteTimeUtc -gt [DateTime]::UtcNow.AddSeconds(-5) }).Count) { return [pscustomobject]@{ path=$full; state='Finishing'; source=$null } }
    foreach ($candidate in $left) { if (Test-RooIndustriesOperationComplete $candidate.FullName $ExpectedSha256) { return [pscustomobject]@{ path=$full; state='Recoverable'; source=$candidate.FullName } } }
    if ([IO.File]::Exists($full)) { return [pscustomobject]@{ path=$full; state='Live'; source=$full } }
    return [pscustomobject]@{ path=$full; state=$(if ($left.Count) { 'Corrupt' } else { 'Missing' }); source=$null }
}

function Publish-RooIndustriesOperationBytes([string]$Full, [string]$Source, [byte[]]$Bytes) {
    $temporary = New-RooIndustriesTemporaryPath $Full
    $stream = [IO.FileStream]::new($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try { $stream.Write($Bytes, 0, $Bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
    try { [IO.File]::Move($temporary, $Full) }
    catch { [IO.File]::Delete($temporary); if ([IO.File]::Exists($Full)) { return $false }; throw }
    try { [IO.File]::Delete($Source) } catch { $null = $_ }
    return $true
}

function Read-RooIndustriesOperationJson {
    param([Parameter(Mandatory=$true)][string]$Path, [string]$ExpectedSha256 = '', [string]$Kind = '', [switch]$Optional)
    $full = [IO.Path]::GetFullPath($Path)
    $bytes = $null
    for ($attempt = 0; $null -eq $bytes; $attempt++) {
        $record = Get-RooIndustriesOperationState $full $ExpectedSha256
        if ($null -eq $record.source) {
            if ($record.state -eq 'Finishing' -and $attempt -ge 40) { throw [IO.FileNotFoundException]::new('The last apply is still finishing. Try again in a moment.', $full) }
            if ($record.state -ne 'Finishing' -and $attempt -ge 2) { if ($Optional) { return $null }; throw [IO.FileNotFoundException]::new(('Could not find file ''' + $full + '''.'), $full) }
            Start-Sleep -Milliseconds 5; continue
        }
        try {
            $stream = [IO.FileStream]::new($record.source, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try { $buffer = [IO.MemoryStream]::new(); $stream.CopyTo($buffer); $bytes = $buffer.ToArray() } finally { $stream.Dispose() }
        }
        catch {
            $failure = $_.Exception
            if ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
            if ($failure -is [IO.FileNotFoundException]) {
                if ($attempt -ge 40) { throw }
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
    $data = $text | ConvertFrom-Json; $recovered = $record.source -ne $full
    try { Assert-RooIndustriesSavedFixtures $Kind $full $data }
    catch { if ($recovered -and [IO.File]::Exists($full)) { return Read-RooIndustriesOperationJson @PSBoundParameters }; throw }
    if ($recovered -and -not (Publish-RooIndustriesOperationBytes $full $record.source $bytes)) { return Read-RooIndustriesOperationJson @PSBoundParameters }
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
