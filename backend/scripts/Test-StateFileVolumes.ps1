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
$optimizerBuilds = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-state-volume-builds-' + [Guid]::NewGuid().ToString('N'))
$failures = 0
$disks = New-Object System.Collections.Generic.List[string]
function Check([bool]$Ok, [string]$Message) {
    if ($Ok) { Write-Output "PASS $Message" } else { $script:failures++; Write-Output "FAIL $Message" }
}
$sectionClock = [Diagnostics.Stopwatch]::StartNew()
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
    Write-SectionTime 'governor build'
    $hookedExe = Build-OptimizerCoreFlavor 'hooks' '-p:GovernorTestHooks=true'
    $plainExe = Build-OptimizerCoreFlavor 'plain'
    Write-SectionTime 'OptimizerCore builds'
    $recordTarget = Join-Path $root 'record-target'
    $recordData = Join-Path $recordTarget 'data'
    $recordLink = Join-Path $root ('record-link-' + [Guid]::NewGuid().ToString('N'))
    $folderLink = Join-Path $root ('record-folder-link-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $recordData | Out-Null
    New-Item -ItemType Junction -Path $recordLink -Target $recordTarget | Out-Null
    New-Item -ItemType Junction -Path $folderLink -Target $recordData | Out-Null
    try {
        Import-RooIndustriesTemporaryFile
        Add-Type -TypeDefinition 'using System;using System.ComponentModel;using System.Runtime.InteropServices;using System.Security.Principal;using Microsoft.Win32.SafeHandles;public static class RooIndustriesLinkOwner{[DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]static extern SafeFileHandle CreateFileW(string name,uint access,int share,IntPtr security,int mode,int flags,IntPtr template);[DllImport("advapi32.dll")]static extern int GetSecurityInfo(SafeHandle handle,int type,int information,out IntPtr owner,IntPtr group,IntPtr dacl,IntPtr sacl,out IntPtr security);[DllImport("kernel32.dll")]static extern IntPtr LocalFree(IntPtr block);public static string Of(string link){using(var handle=CreateFileW(link,0x20000,7,IntPtr.Zero,3,0x02200000,IntPtr.Zero)){if(handle.IsInvalid)throw new Win32Exception();IntPtr owner,security;int error=GetSecurityInfo(handle,1,1,out owner,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,out security);if(error!=0)throw new Win32Exception(error);try{return new SecurityIdentifier(owner).Value;}finally{LocalFree(security);}}}}'
        function Set-LinkOwner([string]$Link, [string]$Sid) {
            $out = @(& icacls.exe $Link /setowner ('*' + $Sid) /L 2>&1)
            if ($LASTEXITCODE -ne 0) { throw ('The fixture link ' + (Split-Path -Leaf $Link) + ' could not be given to ' + $Sid + ': exit code ' + $LASTEXITCODE) }
            $owner = [RooIndustriesLinkOwner]::Of($Link)
            if ($owner -ne $Sid) { throw ('The fixture link ' + (Split-Path -Leaf $Link) + ' itself is owned by ' + $owner + ', not ' + $Sid) }
        }
        function Get-Left { @(Get-ChildItem -LiteralPath $recordData -Force | ForEach-Object { $_.Name }) -join ',' }
        Set-LinkOwner $recordLink ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
        $userOwned = Save-Record (Join-Path $recordLink 'data'); $userLeft = Get-Left
        Set-LinkOwner $folderLink 'S-1-5-32-544'
        $atFolder = Save-Record $folderLink; $folderLeft = Get-Left
        Set-LinkOwner $recordLink 'S-1-5-32-544'
        $adminOwned = Save-Record (Join-Path $recordLink 'data'); $adminLeft = Get-Left
        Check ($userOwned -like ('*The link ' + $recordLink + ' is owned by an account other than SYSTEM, Administrators or TrustedInstaller*') -and $userLeft -eq '') ('A lock record saved through a link above its folder that this user owns is refused naming the link and leaves no record or temporary file there: ' + (Format-Saved $userOwned) + ' ' + $userLeft)
        Check ($atFolder -like ('*The link ' + $folderLink + ' is at or inside the folder it protects*') -and $folderLeft -eq '') ('A lock record saved into a folder that is itself a link Administrators own is refused naming the link and leaves nothing there: ' + (Format-Saved $atFolder) + ' ' + $folderLeft)
        Check ($adminOwned -eq 'recorded' -and $adminLeft -eq 'lock-boundary.sid') ('A lock record saved through a link above its folder that Administrators own lands in the linked folder and nowhere else: ' + (Format-Saved $adminOwned) + ' ' + $adminLeft)
    } finally { [IO.Directory]::Delete($recordLink, $false); [IO.Directory]::Delete($folderLink, $false) }
    Write-SectionTime 'link-owned lock records'
    Test-Writers 'NTFS' (Join-Path $root 'ntfs') $true
    if ($setups -eq 'setups') {
        Test-SetupRecord 'NTFS' (Join-Path $root 'ntfs') 'Administrators'
        Write-SectionTime 'NTFS setup record'
    }
    $refs = Mount-Volume 'refs'
    Write-SectionTime 'ReFS volume'
    Test-Writers 'ReFS' $refs $true
    $drive = [IO.Path]::GetPathRoot($refs)
    $ast = [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $repo 'LeanClientOptimizer.ps1'), [ref]$null, [ref]$null)
    $functions = $ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -in 'Register-DataRoot','Write-JsonFile'
    }, $true)
    . ([scriptblock]::Create(($functions.Extent.Text -join [Environment]::NewLine)))
    $fixture = Join-Path $drive 'writer'
    $name = 'Writer' + [Guid]::NewGuid().ToString('N')
    $boundary = [RooIndustries.Storage.Publication]::RecordFile
    $driveMarker = Join-Path $drive $boundary
    $driveOutput = Join-Path $drive 'harness.json'
    New-Item -ItemType Directory -Path $fixture | Out-Null
    Push-Location $fixture
    try {
        New-PSDrive -Name $name -PSProvider FileSystem -Root $fixture | Out-Null
        try {
            foreach ($folder in 'Data','Data2','Mapped') {
                New-Item -ItemType Directory -Path $folder | Out-Null
            }
            $DataRoot = 'Data'
            Write-JsonFile @{number=1} 'Data2\saved.json'
            Check ((Test-Path 'Data2\saved.json') -and !(Test-Path "Data\$boundary")) 'A neighbor stays outside'
            Write-JsonFile @{number=2} 'Data\saved.json'
            Check ((Test-Path 'Data\saved.json') -and (Test-Path "Data\$boundary")) 'A relative root is recorded'
            $DataRoot = "${name}:\Mapped"
            Write-JsonFile @{number=3} "$DataRoot\saved.json"
            Check ((Test-Path 'Mapped\saved.json') -and (Test-Path "Mapped\$boundary")) 'A PSDrive root is recorded'
            Set-Location $repo
            $DataRoot = $drive
            Write-JsonFile @{number=4} $driveOutput
            Check ((Test-Path $driveOutput) -and (Test-Path $driveMarker)) 'A drive root keeps its separator'
        } finally { Remove-PSDrive -Name $name }
    } finally {
        Pop-Location
        foreach ($item in $fixture,$driveOutput,$driveMarker) {
            if (Test-Path -LiteralPath $item) { Remove-Item -LiteralPath $item -Force -Recurse }
        }
    }
    $driveFile = Join-Path $drive 'root-state.json'
    Write-RooIndustriesOperationJson @{ number = 1 } $driveFile
    Write-RooIndustriesOperationJson @{ number = 2 } $driveFile
    $saved = (Read-RooIndustriesOperationJson $driveFile).data.number -eq 2
    $marker = [RooIndustries.Storage.Publication]::Marker($drive)
    Check ($saved -and $marker -ceq $drive.ToUpperInvariant()) 'A drive-root save keeps its absolute folder marker'
    $driveRecord = Join-Path $drive 'record'
    New-Item -ItemType Directory -Path $driveRecord | Out-Null
    $driveSaved = Save-Record $driveRecord
    $driveLeft = @(Get-ChildItem -LiteralPath $driveRecord -Force | ForEach-Object { $_.Name }) -join ','
    Check ($driveSaved -eq 'recorded' -and $driveLeft -eq 'lock-boundary.sid') ('A lock record saved by its drive-letter path lands there: ' + (Format-Saved $driveSaved) + ' ' + $driveLeft)
    Write-SectionTime 'drive-root saves'
    $mountFolder = Join-Path $root 'mounted'
    New-Item -ItemType Directory -Path $mountFolder | Out-Null
    $mountedData = Join-Path ([IO.Path]::GetPathRoot((Mount-Volume 'ntfs' $mountFolder))) 'data'
    try {
        New-Item -ItemType Directory -Path $mountedData | Out-Null
        function Get-MountedLeft { @(Get-ChildItem -LiteralPath $mountedData -Force | ForEach-Object { $_.Name }) -join ',' }
        Set-LinkOwner $mountFolder ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
        $userMount = Save-Record (Join-Path $mountFolder 'data'); $userMountLeft = Get-MountedLeft
        Set-LinkOwner $mountFolder 'S-1-5-32-544'
        $adminMount = Save-Record (Join-Path $mountFolder 'data'); $adminMountLeft = Get-MountedLeft
    } finally {
        $out = @(& mountvol.exe ($mountFolder + '\') /D 2>&1)
        if ($LASTEXITCODE) { Check $false ('Fixture cleanup removes the mount point ' + (Split-Path -Leaf $mountFolder) + ': exit code ' + $LASTEXITCODE) }
    }
    Check ($userMount -like ('*The link ' + $mountFolder + ' is owned by an account other than SYSTEM, Administrators or TrustedInstaller*') -and $userMountLeft -eq '') ('A lock record saved through a folder-mounted volume this user owns is refused naming the mount folder and leaves nothing on the volume: ' + (Format-Saved $userMount) + ' ' + $userMountLeft)
    Check ($adminMount -eq 'recorded' -and $adminMountLeft -eq 'lock-boundary.sid') ('A lock record saved through a folder-mounted volume Administrators own lands on that volume: ' + (Format-Saved $adminMount) + ' ' + $adminMountLeft)
    Write-SectionTime 'folder-mounted volume'
    $substData = Join-Path $root 'subst-target\data'
    New-Item -ItemType Directory -Path $substData | Out-Null
    $substDrive = [string]([char[]](70..90) | Where-Object { -not (Test-Path ([string]$_ + ':\')) } | Select-Object -First 1) + ':'
    $out = @(& subst.exe $substDrive (Split-Path $substData -Parent) 2>&1)
    if ($LASTEXITCODE) { throw ('subst could not create ' + $substDrive + ': exit code ' + $LASTEXITCODE) }
    try { $substed = Save-Record ($substDrive + '\data'); $substLeft = @(Get-ChildItem -LiteralPath $substData -Force).Count }
    finally {
        $out = @(& subst.exe $substDrive /D 2>&1)
        if ($LASTEXITCODE) { Check $false ('Fixture cleanup removes the substituted drive ' + $substDrive + ': exit code ' + $LASTEXITCODE) }
    }
    Check ($substed -like ('*The drive ' + $substDrive + '\ is substituted or mapped and has no owner*') -and $substLeft -eq 0) ('A lock record saved on a substituted drive is refused naming the drive and leaves nothing in its folder: ' + (Format-Saved $substed))
    Write-SectionTime 'substituted drive'
} finally {
    foreach ($vhd in $disks) {
        try { Invoke-DiskPart @(('select vdisk file="' + $vhd + '"'), 'detach vdisk') }
        catch { Check $false ('Fixture cleanup detaches ' + (Split-Path -Leaf $vhd) + ': ' + $_.Exception.GetType().FullName) }
    }
    try { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
    catch { Check $false ('Fixture cleanup removes ' + (Split-Path -Leaf $root) + ': ' + $_.Exception.GetType().FullName) }
    try { if (Test-Path -LiteralPath $optimizerBuilds) { Remove-Item -LiteralPath $optimizerBuilds -Recurse -Force } }
    catch { Check $false ('Fixture cleanup removes ' + (Split-Path -Leaf $optimizerBuilds) + ': ' + $_.Exception.GetType().FullName) }
    Write-SectionTime 'cleanup'
}
Check (-not (Test-Path -LiteralPath $root)) 'The volume fixtures are removed'
if ($failures) { $suiteExitCode = 1 }
} catch { $governorRootsFailure = $_; $suiteExitCode = 1 } finally {
    $governorRootsCleanupProblems = Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if ($governorRootsCleanupProblems -gt 0) { Write-Output ('FAIL GovernorRoots cleanup count=' + $governorRootsCleanupProblems); if ($suiteExitCode -eq 0) { $suiteExitCode = 1 } }
}
if ($governorRootsFailure) { throw $governorRootsFailure }
exit $suiteExitCode
