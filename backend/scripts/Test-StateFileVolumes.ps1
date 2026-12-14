param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots = @(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure = $null
$governorRootsCleanupProblems = 0
$suiteExitCode = 0
try {
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
$env:DOTNET_ROOT = Split-Path $DotNetPath -Parent
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$project = Join-Path $repo 'tools\validation\OptimizerCore\OptimizerCore.csproj'
$root = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-state-volumes-' + [Guid]::NewGuid().ToString('N'))
$failures = 0
$disks = New-Object System.Collections.Generic.List[string]
$share = $null
function Check([bool]$Ok, [string]$Message) {
    if ($Ok) { Write-Output "PASS $Message" } else { $script:failures++; Write-Output "FAIL $Message" }
}
function Security([string]$Path) { (Get-Acl -LiteralPath $Path).GetSecurityDescriptorSddlForm('Owner,Access') }
function Invoke-DiskPart([string[]]$Lines) {
    $script = Join-Path $root ('diskpart-' + [Guid]::NewGuid().ToString('N') + '.txt')
    [IO.File]::WriteAllLines($script, $Lines)
    $output = diskpart /s $script
    if ($LASTEXITCODE) { throw ('diskpart failed: ' + ($output -join ' ')) }
}
function Mount-Volume([string]$FileSystem) {
    $vhd = Join-Path $root ($FileSystem + '.vhdx')
    $letter = [char[]](70..90) | Where-Object { -not (Test-Path ([string]$_ + ':\')) } | Select-Object -First 1
    $disks.Add($vhd) | Out-Null
    $create = 'create vdisk file="' + $vhd + '" maximum=256 type=expandable'
    $format = 'format fs=' + $FileSystem + ' quick label=pvustate'
    $select = 'select vdisk file="' + $vhd + '"'
    Invoke-DiskPart @($create, $select, 'attach vdisk', 'create partition primary', $format, "assign letter=$letter")
    return [string]$letter + ':\state'
}
function Test-FolderPermissions([string]$Parent) {
    $folder = Join-Path $Parent 'ps-permissions'
    New-Item -ItemType Directory -Path $folder | Out-Null
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    $own = New-Object Security.AccessControl.DirectorySecurity
    $own.SetAccessRuleProtection($true, $false)
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $own.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($me, 'FullControl', $inherit, 'None', 'Allow'))
    $readers = [Security.Principal.SecurityIdentifier]::new('S-1-5-11')
    $own.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($readers, 'ReadAndExecute', $inherit, 'None', 'Allow'))
    Set-Acl -LiteralPath $folder -AclObject $own
    $path = Join-Path $folder 'ps-state.json'
    Write-RooIndustriesOperationJson @{ number = 1 } $path
    $stale = Get-Acl -LiteralPath $path
    $users = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
    $stale.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users, 'Read', 'Allow'))
    Set-Acl -LiteralPath $path -AclObject $stale
    Write-RooIndustriesOperationJson @{ number = 2 } $path
    [IO.File]::WriteAllText((Join-Path $folder 'reference.json'), '{}')
    [IO.File]::WriteAllText((Join-Path $Parent 'reference.json'), '{}')
    $expected = Security (Join-Path $folder 'reference.json')
    return (Security $path) -eq $expected -and $expected -ne (Security (Join-Path $Parent 'reference.json'))
}
function Test-Writers([string]$Label, [string]$Directory, [bool]$KeepsPermissions) {
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $path = Join-Path $Directory 'ps-state.json'
    Write-RooIndustriesOperationJson @{ number = 1 } $path
    $created = [IO.File]::GetCreationTimeUtc($path)
    Start-Sleep -Milliseconds 1100
    Write-RooIndustriesOperationJson @{ number = 2 } $path
    $kept = [IO.File]::GetCreationTimeUtc($path) -eq $created
    $replaced = (Read-RooIndustriesOperationJson $path).data.number -eq 2
    Check ($replaced -and $kept) "${Label}: the PowerShell writer replaces a saved file and keeps its creation time"
    if ($KeepsPermissions) {
        Check (Test-FolderPermissions $Directory) "${Label}: a PowerShell rewrite takes its folder's permissions, not a per-file or its parent's"
    }
    $sharing = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $reader = [IO.FileStream]::new($path, 'Open', 'Read', $sharing)
    try { Write-RooIndustriesOperationJson @{ number = 3 } $path } finally { $reader.Dispose() }
    $latest = (Read-RooIndustriesOperationJson $path).data.number -eq 3
    Check $latest "${Label}: a PowerShell rewrite succeeds while a reader holds the file"
    $permissions = if ($KeepsPermissions) { 'keeps-permissions' } else { 'any-permissions' }
    $arguments = @('--state-volume', (Join-Path $Directory 'cs'), $Label, $permissions)
    & $DotNetPath run --project $project --configuration Release -- @arguments
    if ($LASTEXITCODE) { $script:failures++ }
    $arguments = @('--cut-writers', (Join-Path (Split-Path $Directory -Parent) 'cut'), $Label, $PSScriptRoot, $governor, $setups)
    & $DotNetPath run --project $project --configuration Release -- @arguments
    if ($LASTEXITCODE) { $script:failures++ }
    $left = @(Get-ChildItem -LiteralPath $Directory -Recurse -Filter '*.tmp').Count
    Check ($left -eq 0) "${Label}: no temporary file is left behind"
}
try {
    New-Item -ItemType Directory -Path $root | Out-Null
    $governor = Join-Path $root 'governor\RooIndustriesProcessGovernor.exe'
    $build = & (Join-Path $PSScriptRoot 'Build-NativeProcessGovernor.ps1') -OutputPath $governor -Force | ConvertFrom-Json
    Check ($build.status -eq 'built') 'The governor builds for the cut checks'
    $setups = 'no-setups'
    try {
        $tasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskName -like '*OptimizationSuite.ProcessRules.*' }).Count
        $listed = @(schtasks.exe /Query /FO CSV /NH 2>$null)
        if ($LASTEXITCODE) { throw ('schtasks could not list the scheduled tasks (exit ' + $LASTEXITCODE + ')') }
        $tasks += @($listed | Where-Object { $_ -match 'OptimizationSuite\.ProcessRules\.' }).Count
        if ($tasks -eq 0) { $setups = 'setups' }
    } catch { Write-Output ('SKIP setup writers: the scheduled task list could not be read: ' + $_.Exception.Message) }
    Test-Writers 'NTFS' (Join-Path $root 'ntfs') $true
    Test-Writers 'FAT32' (Mount-Volume 'fat32') $false
    Test-Writers 'exFAT' (Mount-Volume 'exfat') $false
    $share = 'pvu-state-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $shared = Join-Path $root 'share'
    New-Item -ItemType Directory -Path $shared | Out-Null
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    New-SmbShare -Name $share -Path $shared -FullAccess $user | Out-Null
    Test-Writers 'Network share' ("\\localhost\$share\state") $false
} finally {
    if ($share) {
        try { Remove-SmbShare -Name $share -Force } catch { Check $false ('Fixture cleanup removes the share ' + $share + ': ' + $_.Exception.Message) }
    }
    foreach ($vhd in $disks) {
        try { Invoke-DiskPart @(('select vdisk file="' + $vhd + '"'), 'detach vdisk') }
        catch { Check $false ('Fixture cleanup detaches ' + $vhd + ': ' + $_.Exception.Message) }
    }
    try { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
    catch { Check $false ('Fixture cleanup removes ' + $root + ': ' + $_.Exception.Message) }
}
Check (-not (Test-Path -LiteralPath $root)) 'The volume fixtures are removed'
if ($failures) { $suiteExitCode = 1 }
} catch { $governorRootsFailure = $_; $suiteExitCode = 1 } finally {
    try {
        Remove-RooIndustriesGovernorRootsCreatedLevels $createdGovernorRoots
        foreach($level in $createdGovernorRoots){$key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($level);if($key){try{if(($key.ValueCount+$key.SubKeyCount) -gt 0){$governorRootsCleanupProblems++}}finally{$key.Dispose()}}}
    } catch { $governorRootsCleanupProblems = [Math]::Max(1, $governorRootsCleanupProblems) }
    if ($governorRootsCleanupProblems -gt 0) { Write-Output ('FAIL GovernorRoots cleanup count=' + $governorRootsCleanupProblems); if ($suiteExitCode -eq 0) { $suiteExitCode = 1 } }
}
if ($governorRootsFailure) { throw $governorRootsFailure }
exit $suiteExitCode
