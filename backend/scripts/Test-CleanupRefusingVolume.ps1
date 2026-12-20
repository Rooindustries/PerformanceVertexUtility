param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
$root = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-refusing-volume-' + [Guid]::NewGuid().ToString('N'))
$failures = 0
$disks = @()
$diskPartExit = $null
$shortestInterval = [long]::MaxValue
$temp = @($env:TMP, $env:TEMP)
function Check([bool]$Ok, [string]$Message) {
    if ($Ok) { Write-Output "PASS $Message" } else { $script:failures++; Write-Output "FAIL $Message" }
}
function Invoke-DiskPart([string[]]$Lines) {
    $script = Join-Path $root ('diskpart-' + [Guid]::NewGuid().ToString('N') + '.txt')
    [IO.File]::WriteAllLines($script, $Lines)
    if ($diskPartExit) {
        while (($remaining = 15000 - $diskPartExit.ElapsedMilliseconds) -gt 0) { Start-Sleep -Milliseconds $remaining }
        $script:shortestInterval = [Math]::Min($shortestInterval, $diskPartExit.ElapsedMilliseconds)
    }
    try { $output = diskpart /s $script }
    finally { $script:diskPartExit = [Diagnostics.Stopwatch]::StartNew() }
    if ($LASTEXITCODE) { throw ('diskpart failed: ' + ($output -join ' ')) }
}
function New-TestVolume([string]$FileSystem) {
    $letter = [char[]](70..90) | Where-Object { -not (Test-Path ([string]$_ + ':\')) } | Select-Object -First 1
    if (-not $letter) { throw 'The cleanup check needs a free drive letter.' }
    $vhd = Join-Path $root ($FileSystem + '.vhdx')
    $script:disks += $vhd
    Invoke-DiskPart @(('create vdisk file="' + $vhd + '" maximum=4096 type=expandable'), ('select vdisk file="' + $vhd + '"'), 'attach vdisk', 'create partition primary', "format fs=$FileSystem quick label=pvucleanup", "assign letter=$letter")
    if ((Get-Volume -DriveLetter $letter).FileSystem -ne $FileSystem) { throw "Expected a $FileSystem volume on $letter" }
    return [string]$letter + ':\'
}
Add-Type -Namespace RooIndustries -Name VolumeFlags -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)] public static extern bool GetVolumeInformationW(string root, System.Text.StringBuilder name, int nameSize, out uint serial, out uint length, out uint flags, System.Text.StringBuilder fileSystem, int fileSystemSize);'
function Get-VolumeFlags([string]$Volume) {
    $serial = $length = $flags = [uint32]0
    if (-not [RooIndustries.VolumeFlags]::GetVolumeInformationW($Volume, $null, 0, [ref]$serial, [ref]$length, [ref]$flags, $null, 0)) {
        throw ('GetVolumeInformationW failed for ' + $Volume + ' with Win32 ' + [Runtime.InteropServices.Marshal]::GetLastWin32Error())
    }
    return $flags
}
Add-Type -Namespace RooIndustries -Name ExtendedDelete -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)] public static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, System.IntPtr security, uint disposition, uint flags, System.IntPtr template); [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle handle, int kind, ref uint flags, int size); public static int Refusal(string path, uint flags) { using (var handle = CreateFileW(path, 0x10000, 7, System.IntPtr.Zero, 3, 0, System.IntPtr.Zero)) { if (handle.IsInvalid) throw new System.ComponentModel.Win32Exception(); return SetFileInformationByHandle(handle, 21, ref flags, 4) ? 0 : System.Runtime.InteropServices.Marshal.GetLastWin32Error(); } }'
function Get-ExtendedDeleteRefusal([string]$Folder, [uint32]$Flags) {
    $scratch = Join-Path $Folder ('scratch-' + [Guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($scratch, 'scratch')
    try { return [RooIndustries.ExtendedDelete]::Refusal($scratch, $Flags) }
    finally { if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Force } }
}
New-Item -ItemType Directory -Path $root | Out-Null
try {
    Check (((Get-VolumeFlags ($env:SystemDrive + '\')) -band 0x400) -ne 0) 'The system volume reports POSIX delete, so a volume without it can be told apart'
    $refs = New-TestVolume 'ReFS'
    $volume = if ((Get-VolumeFlags $refs) -band 0x400) { New-TestVolume 'UDF' } else { $refs }
    $flags = Get-VolumeFlags $volume
    Check (($flags -band 0x400000) -ne 0) "The cleanup test volume ($((Get-Volume -DriveLetter $volume[0]).FileSystem)) supports hard links"
    $posix = Get-ExtendedDeleteRefusal $volume 0x13
    $refused = ($flags -band 0x400) -eq 0 -and $posix -in 1, 50, 87
    Check $refused 'The cleanup test volume refuses POSIX delete'
    $refusal = Get-ExtendedDeleteRefusal $volume 0x11
    Check ($refusal -in 1, 50, 87) ('The cleanup test volume refuses the extended delete that ignores read-only, on a scratch file, with 1, 50 or 87, so the cleanup area takes its fallback: ' + $refusal)
    $refused = $refused -and $refusal -in 1, 50, 87
    if ($refused) {
        $env:TMP = $env:TEMP = (New-Item -ItemType Directory -Path (Join-Path $refs 'tmp')).FullName
        foreach ($area in 'cleanup', 'cleanup-undo', 'files') {
            $records = (New-Item -ItemType Directory -Path (Join-Path $volume $area)).FullName
            & (Join-Path $PSScriptRoot 'Test-OptimizerCore.ps1') -DotNetPath $DotNetPath -Area $area -Scenario @('--refusing-volume', $records, $root)
            Check ($LASTEXITCODE -eq 0) "The $area area passes with records on a volume that refuses POSIX delete"
            $files = @(Get-ChildItem -LiteralPath $records -Recurse -File -Force)
            Check ('.json' -in $files.Extension -and '.lock' -notin $files.Extension) "The $area area saved records and released every lock on $volume"
        }
    }
} finally {
    $env:TMP, $env:TEMP = $temp
    foreach ($vhd in $disks) {
        try { Invoke-DiskPart @(('select vdisk file="' + $vhd + '"'), 'detach vdisk') }
        catch { Check $false ('Fixture cleanup detaches ' + $vhd + ': ' + $_.Exception.Message) }
    }
    try { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
    catch { Check $false ('Fixture cleanup removes ' + $root + ': ' + $_.Exception.Message) }
}
Check (-not (Test-Path -LiteralPath $root)) 'The volume fixture is removed'
Check ($shortestInterval -ge 15000) "DiskPart scripts are at least 15 seconds apart (shortest gap $shortestInterval ms)"
if ($failures) { exit 1 }
