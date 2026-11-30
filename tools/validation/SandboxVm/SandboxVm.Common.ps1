function Assert-ValidationVmHost {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this from an administrator PowerShell.' }
    $service = Get-Service -Name vmms -ErrorAction SilentlyContinue
    if (-not (Get-Command New-VM -ErrorAction SilentlyContinue) -or -not $service -or $service.Status -ne 'Running') {
        throw 'Hyper-V is not available on this PC, so validation cannot run in its VM. Windows Home has no Hyper-V. On Pro, Enterprise, Education or Server run Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All as administrator and restart.'
    }
    if (-not (Get-CimInstance Win32_ComputerSystem).HypervisorPresent) {
        throw 'This PC was started with the hypervisor off, so the validation VM cannot start. Run tools\validation\SandboxVm\Switch-HypervisorBoot.ps1 -On and restart.'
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

function Expand-PlainArchive([string]$Archive, [string]$Destination) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $Destination) { throw "The results folder already exists: $Destination" }
    $device = '^(con|prn|aux|nul|com[0-9\u00b9\u00b2\u00b3]|lpt[0-9\u00b9\u00b2\u00b3]|conin\$|conout\$)$'
    $budget = 2GB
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
            $budget -= $entry.Length
            if ($budget -lt 0) { throw 'Refusing results larger than the size limit.' }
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

function Get-GuestCredential([string]$Base) {
    Add-Type -AssemblyName System.Security
    $secret = New-Object Security.SecureString
    foreach ($character in [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes((Join-Path $Base 'guest.key')), $null, 'LocalMachine')).ToCharArray()) { $secret.AppendChar($character) }
    New-Object Management.Automation.PSCredential('ValidationGuest', $secret)
}

function Get-ValidationSessionVm([string]$CacheRoot, [string]$Name) {
    $folder = Join-Path $CacheRoot "sessions\$Name"
    $mark = Get-Content -LiteralPath (Join-Path $folder 'mark.json') -Raw | ConvertFrom-Json
    [pscustomobject]@{ Folder = $folder; Base = $mark.base; Vm = @(Get-VM | Where-Object { $mark.token -and $_.Notes -ceq $mark.token -and $_.Path.StartsWith($folder, [StringComparison]::OrdinalIgnoreCase) }) }
}

function Stop-ValidationSession([string]$CacheRoot, [string]$Name) {
    $folder = Join-Path $CacheRoot "sessions\$Name"
    if (-not (Test-Path -LiteralPath (Join-Path $folder 'mark.json'))) { return }
    foreach ($vm in (Get-ValidationSessionVm $CacheRoot $Name).Vm) { Stop-VM -VM $vm -TurnOff -Force; Remove-VM -VM $vm -Force }
    Remove-OwnedTree $folder
    Write-Host "Validation VM session removed: $Name"
}

function Enter-ValidationSession([string]$Name) {
    $found = Get-ValidationSessionVm (Join-Path $env:ProgramData 'RooIndustriesValidationVm') $Name
    if ($found.Vm.Count -ne 1 -or $found.Vm[0].State -ne 'Running') { throw "No running validation VM session named $Name; start one with windows_ssh.py vm-start." }
    New-PSSession -VMId $found.Vm[0].Id -Credential (Get-GuestCredential $found.Base)
}

function Invoke-InValidationSession([string]$Name, [string]$Packed) {
    $session = Enter-ValidationSession $Name
    try {
        $stream = New-Object IO.Compression.GZipStream((New-Object IO.MemoryStream(, [Convert]::FromBase64String($Packed))), [IO.Compression.CompressionMode]::Decompress)
        $text = (New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)).ReadToEnd()
        $code = 1
        Invoke-Command -Session $session -ArgumentList $text -ScriptBlock {
            param([string]$Text)
            $file = Join-Path ([IO.Path]::GetTempPath()) ('relay-' + [Guid]::NewGuid().ToString('N') + '.ps1')
            [IO.File]::WriteAllText($file, $Text, (New-Object Text.UTF8Encoding($true)))
            try { & powershell.exe -NoProfile -NonInteractive -OutputFormat Text -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { [string]$_ }; 'RooIndustriesRelayExit=' + $LASTEXITCODE } finally { [IO.File]::Delete($file) }
        } | ForEach-Object { if ($_ -match '^RooIndustriesRelayExit=(-?\d+)$') { $code = [int]$Matches[1] } else { $_ } }
        exit $code
    } finally { Remove-PSSession -Session $session }
}

function Copy-IntoValidationSession([string]$Name, [string]$Transfer, [string]$Remote) {
    $session = Enter-ValidationSession $Name
    try {
        $item = @(Get-ChildItem -LiteralPath $Transfer -Force)[0]
        Invoke-Command -Session $session -ArgumentList $Remote -ScriptBlock { param($Remote) [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Remote.Replace('/', '\'))) }
        Copy-Item -ToSession $session -LiteralPath $item.FullName -Destination $Remote.Replace('/', '\') -Recurse
    } finally { Remove-PSSession -Session $session }
}

function Copy-FromValidationSession([string]$Name, [string]$Remote, [string]$Transfer) {
    $session = Enter-ValidationSession $Name
    try {
        $packed = Invoke-Command -Session $session -ArgumentList $Remote -ScriptBlock {
            param($Remote)
            Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
            $path = $Remote.Replace('/', '\').TrimEnd('\')
            $zip = Join-Path ([IO.Path]::GetTempPath()) ('relay-' + [Guid]::NewGuid().ToString('N') + '.zip')
            if (Test-Path -LiteralPath $path -PathType Container) { [IO.Compression.ZipFile]::CreateFromDirectory($path, $zip, [IO.Compression.CompressionLevel]::Fastest, $true) }
            else { $archive = [IO.Compression.ZipFile]::Open($zip, 'Create'); try { [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $path, [IO.Path]::GetFileName($path)) } finally { $archive.Dispose() } }
            $zip
        }
        [void][IO.Directory]::CreateDirectory($Transfer)
        Copy-Item -FromSession $session -LiteralPath $packed -Destination (Join-Path $Transfer 'relay.zip')
        Invoke-Command -Session $session -ArgumentList $packed -ScriptBlock { param($Packed) [IO.File]::Delete($Packed) }
        Expand-PlainArchive (Join-Path $Transfer 'relay.zip') (Join-Path $Transfer 'out')
    } finally { Remove-PSSession -Session $session }
}
