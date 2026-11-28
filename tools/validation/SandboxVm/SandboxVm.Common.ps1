function Assert-ValidationVmHost {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this from an administrator PowerShell.' }
    $service = Get-Service -Name vmms -ErrorAction SilentlyContinue
    if (-not (Get-Command New-VM -ErrorAction SilentlyContinue) -or -not $service -or $service.Status -ne 'Running') {
        throw 'Hyper-V is not available on this PC, so validation cannot run in its VM. Windows Home has no Hyper-V. On Pro, Enterprise, Education or Server run Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All as administrator and restart.'
    }
    if (-not (Get-CimInstance Win32_ComputerSystem).HypervisorPresent) {
        throw 'This PC was started with the hypervisor off, so the validation VM cannot start. Restart without the one-time hypervisor-off start.'
    }
}

function New-OwnedFolder([string]$Path) {
    $parent = Split-Path -Parent $Path
    if ((Test-Path -LiteralPath $parent) -and ((Get-Item -LiteralPath $parent -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Refusing a folder under a link: $parent" }
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path | Out-Null
        & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not limit access to $Path" }
    }
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Refusing a link: $Path" }
}

function Remove-OwnedTree([string]$Path) {
    try { $attributes = [IO.File]::GetAttributes($Path) } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return }
    $folder = $attributes -band [IO.FileAttributes]::Directory
    if ($attributes -band [IO.FileAttributes]::ReparsePoint) { if ($folder) { [IO.Directory]::Delete($Path, $false) } else { [IO.File]::Delete($Path) }; return }
    if (-not $folder) { [IO.File]::SetAttributes($Path, [IO.FileAttributes]::Normal); [IO.File]::Delete($Path); return }
    foreach ($child in [IO.Directory]::GetFileSystemEntries($Path)) { Remove-OwnedTree $child }
    [IO.File]::SetAttributes($Path, [IO.FileAttributes]::Directory)
    [IO.Directory]::Delete($Path, $false)
}

function Expand-PlainArchive([string]$Archive, [string]$Destination, [long]$MaxBytes = 2GB) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $Destination) { throw "The results folder already exists: $Destination" }
    $device = '^(con|prn|aux|nul|com[0-9\u00b9\u00b2\u00b3]|lpt[0-9\u00b9\u00b2\u00b3]|conin\$|conout\$)$'
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $plan = foreach ($entry in $zip.Entries) {
            $parts = $entry.FullName -split '[\\/]'
            $folder = $entry.FullName -match '[\\/]$'
            if ($folder) { $parts = $parts[0..($parts.Count - 2)] }
            $kind = ($entry.ExternalAttributes -shr 16) -band 0xF000
            if (($entry.ExternalAttributes -band 0x400) -or $kind -notin 0, 0x4000, 0x8000) { throw "Refusing a link in the results: $($entry.FullName)" }
            foreach ($part in $parts) {
                if ($part -in '', '.', '..' -or $part -match '[\x00-\x1f<>:"|?*]' -or $part -match '[. ]$' -or ($part -split '\.')[0] -match $device) { throw "Refusing an unsafe name in the results: $($entry.FullName)" }
            }
            $relative = $parts -join '\'
            if (-not $seen.Add($relative)) { throw "Refusing a repeated name in the results: $($entry.FullName)" }
            $MaxBytes -= $entry.Length
            if ($MaxBytes -lt 0) { throw 'Refusing results larger than the size limit.' }
            [pscustomobject]@{ Entry = $entry; Relative = $relative; Folder = $folder }
        }
        [void][IO.Directory]::CreateDirectory($Destination)
        foreach ($item in $plan) {
            $target = Join-Path $Destination $item.Relative
            if ($item.Folder) { [void][IO.Directory]::CreateDirectory($target); continue }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $target))
            $output = [IO.File]::Open($target, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $source = $item.Entry.Open()
            try {
                $buffer = New-Object byte[] 81920
                $left = $item.Entry.Length
                while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $left -= $read
                    if ($left -lt 0) { throw "Refusing an entry longer than it declares: $($item.Relative)" }
                    $output.Write($buffer, 0, $read)
                }
            } finally { $source.Dispose(); $output.Dispose() }
        }
    } finally { $zip.Dispose() }
}
