param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
$root = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-refusing-volume-' + [Guid]::NewGuid().ToString('N'))
$vhd = Join-Path $root 'refs.vhdx'
$failures = 0
$attached = $false
$temp = @($env:TMP, $env:TEMP)
function Check([bool]$Ok, [string]$Message) {
    if ($Ok) { Write-Output "PASS $Message" } else { $script:failures++; Write-Output "FAIL $Message" }
}
function Invoke-DiskPart([string[]]$Lines) {
    $script = Join-Path $root ('diskpart-' + [Guid]::NewGuid().ToString('N') + '.txt')
    [IO.File]::WriteAllLines($script, $Lines)
    $output = diskpart /s $script
    if ($LASTEXITCODE) { throw ('diskpart failed: ' + ($output -join ' ')) }
}
Add-Type -Namespace RooIndustries -Name VolumeFlags -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)] public static extern bool GetVolumeInformationW(string root, System.Text.StringBuilder name, int nameSize, out uint serial, out uint length, out uint flags, System.Text.StringBuilder fileSystem, int fileSystemSize);'
function Test-PosixDelete([string]$Volume) {
    $serial = $length = $flags = [uint32]0
    if (-not [RooIndustries.VolumeFlags]::GetVolumeInformationW($Volume, $null, 0, [ref]$serial, [ref]$length, [ref]$flags, $null, 0)) {
        throw ('GetVolumeInformationW failed for ' + $Volume + ' with Win32 ' + [Runtime.InteropServices.Marshal]::GetLastWin32Error())
    }
    return ($flags -band 0x400) -ne 0
}
Add-Type -Namespace RooIndustries -Name ExtendedDelete -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)] public static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, System.IntPtr security, uint disposition, uint flags, System.IntPtr template); [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle handle, int kind, ref uint flags, int size); public static int Refusal(string path) { using (var handle = CreateFileW(path, 0x10000, 7, System.IntPtr.Zero, 3, 0, System.IntPtr.Zero)) { if (handle.IsInvalid) throw new System.ComponentModel.Win32Exception(); uint flags = 0x11; return SetFileInformationByHandle(handle, 21, ref flags, 4) ? 0 : System.Runtime.InteropServices.Marshal.GetLastWin32Error(); } }'
function Get-ExtendedDeleteRefusal([string]$Folder) {
    $scratch = Join-Path $Folder ('scratch-' + [Guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($scratch, 'scratch')
    try { return [RooIndustries.ExtendedDelete]::Refusal($scratch) }
    finally { if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Force } }
}
New-Item -ItemType Directory -Path $root | Out-Null
try {
    Check (Test-PosixDelete ($env:SystemDrive + '\')) 'The system volume reports POSIX delete, so a volume without it can be told apart'
    $letter = [char[]](70..90) | Where-Object { -not (Test-Path ([string]$_ + ':\')) } | Select-Object -First 1
    $attached = $true
    Invoke-DiskPart @(('create vdisk file="' + $vhd + '" maximum=4096 type=expandable'), ('select vdisk file="' + $vhd + '"'), 'attach vdisk', 'create partition primary', 'format fs=refs quick label=pvucleanup', "assign letter=$letter")
    $volume = [string]$letter + ':\'
    Check ((Get-Volume -DriveLetter $letter).FileSystem -eq 'ReFS') 'The cleanup test volume is ReFS'
    $refused = -not (Test-PosixDelete $volume)
    Check $refused 'The cleanup test volume refuses POSIX delete'
    $refusal = Get-ExtendedDeleteRefusal $volume
    Check ($refusal -in 1, 50, 87) ('The cleanup test volume refuses the extended delete that ignores read-only, on a scratch file, with 1, 50 or 87, so the cleanup area takes its fallback: ' + $refusal)
    $refused = $refused -and $refusal -in 1, 50, 87
    if ($refused) {
        $env:TMP = $env:TEMP = (New-Item -ItemType Directory -Path (Join-Path $volume 'tmp')).FullName
        foreach ($area in 'cleanup', 'cleanup-undo', 'files') {
            & (Join-Path $PSScriptRoot 'Test-OptimizerCore.ps1') -DotNetPath $DotNetPath -Area $area
            Check ($LASTEXITCODE -eq 0) "The $area area passes on a volume that refuses POSIX delete"
        }
    }
} finally {
    $env:TMP, $env:TEMP = $temp
    if ($attached) {
        try { Invoke-DiskPart @(('select vdisk file="' + $vhd + '"'), 'detach vdisk') }
        catch { Check $false ('Fixture cleanup detaches ' + $vhd + ': ' + $_.Exception.Message) }
    }
    try { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
    catch { Check $false ('Fixture cleanup removes ' + $root + ': ' + $_.Exception.Message) }
}
Check (-not (Test-Path -LiteralPath $root)) 'The volume fixture is removed'
if ($failures) { exit 1 }
