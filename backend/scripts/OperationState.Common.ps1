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

function Write-RooIndustriesOperationResult {
    param([Parameter(Mandatory=$true)]$Value, [Parameter(Mandatory=$true)][string]$Path)
    $lease = Lock-RooIndustriesOperation $Path
    try { Write-RooIndustriesOperationJson $Value $Path } finally { $lease.Dispose() }
}

function Remove-RooIndustriesOperationRecord {
    param([Parameter(Mandatory=$true)][string]$Path, [Parameter(Mandatory=$true)][IO.FileStream]$Lease)
    $full = [IO.Path]::GetFullPath($Path)
    Assert-RooIndustriesOperationLease $full $Lease
    try { $copies = @(Get-RooIndustriesOperationTemporaries $full) } catch { throw ('The copies of ' + $full + ' could not be listed, so the record stays: ' + $_.Exception.GetBaseException().Message) }
    foreach ($left in $copies) {
        try { [IO.File]::Delete($left.FullName) } catch { throw ('A copy of ' + $full + ' could not be removed, so the record stays: ' + $_.Exception.GetBaseException().Message) }
    }
    [IO.File]::Delete($full)
}

function Get-RooIndustriesOperationRecords([string]$Root, [string]$Name) {
    if (-not [IO.Directory]::Exists($Root)) { return @() }
    $folders = @(Get-Item -LiteralPath $Root -Force) + @(Get-ChildItem -LiteralPath $Root -Directory -Recurse -Force -ErrorAction SilentlyContinue)
    foreach ($folder in $folders) {
        $record = Get-RooIndustriesOperationState (Join-Path $folder.FullName $Name)
        if (Test-RooIndustriesOperationPresent $record) { [pscustomobject]@{ FullName = $record.path; LastWriteTimeUtc = $record.time; State = $record.state } }
    }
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
