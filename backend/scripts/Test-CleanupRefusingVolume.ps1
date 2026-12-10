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
    if ($refused) {
        $env:TMP = $env:TEMP = (New-Item -ItemType Directory -Path (Join-Path $volume 'tmp')).FullName
        & (Join-Path $PSScriptRoot 'Test-OptimizerCore.ps1') -DotNetPath $DotNetPath -Area cleanup
        Check ($LASTEXITCODE -eq 0) 'The cleanup area passes on a volume that refuses POSIX delete'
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
