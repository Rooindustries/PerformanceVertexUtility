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
$mapped = $null
function Check([bool]$Ok, [string]$Message) {
    if ($Ok) { Write-Output "PASS $Message" } else { $script:failures++; Write-Output "FAIL $Message" }
}
$sectionClock = [Diagnostics.Stopwatch]::StartNew()
function Write-SectionTime([string]$Name) {
    Write-Output ('TIME ' + $Name + ' ' + [Math]::Round($script:sectionClock.Elapsed.TotalSeconds, 1) + ' s')
    $script:sectionClock.Restart()
}
function Write-TemporaryPaths([string]$Directory, [object[]]$Files) {
    $base = [IO.Path]::GetFullPath($Directory)
    if (-not $base.EndsWith([IO.Path]::DirectorySeparatorChar.ToString())) {
        $base += [IO.Path]::DirectorySeparatorChar
    }
    foreach ($file in $Files) {
        $path = [IO.Path]::GetFullPath($file.FullName)
        if ($path.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) {
            Write-Output $path.Substring($base.Length)
        } else {
            Write-Output $path
        }
    }
}
function Security([string]$Path) { [IO.File]::GetAccessControl($Path).GetSecurityDescriptorSddlForm('Owner,Access') }
function Test-SharedPublication {
    $directory = Join-Path $env:ProgramData ('publication-' + [Guid]::NewGuid().ToString('N'))
    $users = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
    $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($owner,'FullControl',$inherit,'None','Allow'))
    $readers = [Security.AccessControl.FileSystemAccessRule]::new($users,'ReadAndExecute',$inherit,'None','Allow')
    $acl.AddAccessRule($readers)
    $accounts = @()
    $writers = @()
    $gate = $null
    $cleanup = @()
    $fixture = [IO.Directory]::CreateDirectory($directory, $acl)
    try {
        Copy-Item (Join-Path $PSScriptRoot 'OperationState.Common.ps1') $directory
        Copy-Item (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1') $directory
        $publication = [IO.File]::ReadAllText((Join-Path $repo 'backend\native\Storage\RooIndustriesPublication.cs'))
        [IO.File]::WriteAllText((Join-Path $directory 'RooIndustriesPublication.cs'), "#define GOVERNOR_TEST_HOOKS`r`n" + $publication +
            "`r`nnamespace RooIndustries.Optimizer { static class PolicyRootSecurity { public static string MarkerKey { get { return RooIndustries.Storage.Publication.MarkerKey; } } } }")
        $data = Join-Path $directory 'baselines'
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users,'Modify',$inherit,'None','Allow'))
        [void][IO.Directory]::CreateDirectory($data, $acl)
        $scratch = Join-Path $directory 'scratch'
        [void][IO.Directory]::CreateDirectory($scratch, $acl)
        $worker = Join-Path $directory 'save.ps1'
        @'
param([string]$Slot)
$ErrorActionPreference = 'Stop'
$env:TMP = $env:TEMP = Join-Path $PSScriptRoot 'scratch'
trap {
    $reason = Join-Path $env:TMP ($Slot + '.error')
    [IO.File]::WriteAllText($reason, $_.Exception.GetBaseException().GetType().FullName)
    exit 1
}
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 2 }
$path = Join-Path $PSScriptRoot ('baselines\' + $Slot + '.json')
Import-RooIndustriesTemporaryFile
$blocked = Join-Path $env:TMP ($Slot + '.blocked')
$step = [Action[string]]({ param($phase) if ($phase -eq 'waiting') { [IO.File]::WriteAllText($blocked, '') } }.GetNewClosure())
[RooIndustries.Storage.Publication].GetField('Step', [Reflection.BindingFlags]'NonPublic,Static').SetValue($null, $step)
[IO.File]::WriteAllText((Join-Path $env:TMP ($Slot + '.waiting')), '')
while (-not (Test-Path -LiteralPath (Join-Path $env:TMP 'go'))) { Start-Sleep -Milliseconds 50 }
Write-RooIndustriesOperationJson @{ writer = $Slot } $path
'@ | Set-Content -LiteralPath $worker -Encoding UTF8
        Import-RooIndustriesTemporaryFile
        [RooIndustries.Storage.Publication]::Record($data, $users)
        $gate = [RooIndustries.Storage.Publication]::Open([RooIndustries.Storage.Publication]::Marker($data))
        foreach ($slot in 'first','second') {
            $name = 'RooIndustries' + [Guid]::NewGuid().ToString('N').Substring(0, 7)
            $random = [byte[]]::new(32)
            $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
            try { $rng.GetBytes($random) } finally { $rng.Dispose() }
            $password = ConvertTo-SecureString ('Pv!2' + [Convert]::ToBase64String($random)) -AsPlainText -Force
            [Array]::Clear($random, 0, $random.Length)
            try {
                $account = New-LocalUser -Name $name -Password $password
                $accounts += $account
                if (-not (Get-LocalGroupMember -SID $users | Where-Object { $_.SID -eq $account.SID })) {
                    Add-LocalGroupMember -SID $users -Member $account
                }
                $login = [Management.Automation.PSCredential]::new(('.\' + $name), $password)
                $arguments = '-NoProfile -NonInteractive -File "' + $worker + '" ' + $slot
                $writers += Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $arguments `
                    -WorkingDirectory $directory -Credential $login -PassThru
            } finally { $password.Dispose() }
        }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not ((Test-Path -LiteralPath (Join-Path $scratch 'first.waiting')) -and (Test-Path -LiteralPath (Join-Path $scratch 'second.waiting'))) -and $clock.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
        [void]$gate.WaitOne()
        [IO.File]::WriteAllText((Join-Path $scratch 'go'), '')
        $blocked = { (Test-Path -LiteralPath (Join-Path $scratch 'first.blocked')) -and (Test-Path -LiteralPath (Join-Path $scratch 'second.blocked')) }
        $clock.Restart()
        while (-not (& $blocked) -and $clock.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 50 }
        $waiting = (& $blocked) -and -not (Test-Path -LiteralPath (Join-Path $data 'first.json')) -and -not (Test-Path -LiteralPath (Join-Path $data 'second.json'))
        Check $waiting 'Two standard accounts wait on the shared baseline lock while the runner holds it'
        $gate.ReleaseMutex()
        Write-RooIndustriesOperationJson @{ writer = 'runner' } (Join-Path $data 'runner.json')
        $reasons = @()
        foreach ($process in $writers) {
            if (-not $process.WaitForExit(60000)) { $reasons += 'a writer did not finish' }
        }
        foreach ($slot in 'first','second','runner') {
            $path = Join-Path $data ($slot + '.json')
            $reason = Join-Path $scratch ($slot + '.error')
            if ([IO.File]::Exists($reason)) { $reasons += $slot + ' ' + [IO.File]::ReadAllText($reason) }
            if (-not [IO.File]::Exists($path) -or (Read-RooIndustriesOperationJson $path).data.writer -cne $slot) {
                $reasons += $slot + ' not saved'
            }
        }
        $detail = if ($reasons.Count) { ': ' + ($reasons -join ', ') } else { '' }
        $label = 'Two standard accounts and the runner save into one shared baseline folder'
        Check ($reasons.Count -eq 0) ($label + $detail)
    } catch {
        $failure = $_
        $baseException = $failure.Exception.GetBaseException()
        $nativeError = ''
        if ($baseException -is [System.ComponentModel.Win32Exception]) {
            $nativeError = ', native error code ' + $baseException.NativeErrorCode
        }
        $scriptName = [IO.Path]::GetFileName($failure.InvocationInfo.ScriptName)
        $scriptLine = $failure.InvocationInfo.ScriptLineNumber
        $hresult = $baseException.HResult.ToString('X8')
        Check $false ('The shared baseline save check stopped with ' + $baseException.GetType().Name +
            ' (HResult 0x' + $hresult + $nativeError + ')' +
            ' at ' + $scriptName + ':' + $scriptLine)
    } finally {
        if ($gate) { $gate.Dispose() }
        foreach ($process in $writers) {
            try {
                if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
            } catch { $cleanup += 'writer' } finally { $process.Dispose() }
        }
        foreach ($account in $accounts) {
            try {
                $filter = "SID='" + $account.SID.Value + "'"
                $clock = [Diagnostics.Stopwatch]::StartNew()
                while (@(Get-CimInstance Win32_UserProfile -Filter $filter | Where-Object Loaded).Count -and
                    $clock.Elapsed.TotalSeconds -lt 90) { Start-Sleep -Milliseconds 500 }
                Get-CimInstance Win32_UserProfile -Filter $filter | Remove-CimInstance
            } catch { $cleanup += 'profile' }
            try { Remove-LocalUser -SID $account.SID } catch { $cleanup += 'account' }
        }
        try { $fixture.Delete($true) } catch { $cleanup += 'folder' }
        Check ($cleanup.Count -eq 0) ('The shared baseline accounts and fixture are removed' +
            $(if ($cleanup.Count) { ': ' + ($cleanup -join ', ') } else { '' }))
    }
}
function Test-UnrecordedDataRoot([Security.AccessControl.FileSystemRights]$RootRights, [string]$Label) {
    $directory = Join-Path $env:ProgramData ('data-root-' + [Guid]::NewGuid().ToString('N'))
    $root = Join-Path $directory 'data'
    $baselines = Join-Path $root 'baselines'
    $scratch = Join-Path $directory 'scratch'
    $users = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner([Security.Principal.WindowsIdentity]::GetCurrent().User)
    foreach ($type in 'LocalSystemSid', 'BuiltinAdministratorsSid') {
        $sid = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]$type, $null)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl',$inherit,'None','Allow'))
    }
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users,'ReadAndExecute',$inherit,'None','Allow'))
    $account = $null
    $run = $null
    $cleanup = @()
    $fixture = [IO.Directory]::CreateDirectory($directory, $acl)
    try {
        $acl.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users,$RootRights,$inherit,'None','Allow'))
        [void][IO.Directory]::CreateDirectory($root, $acl)
        $scripts = [IO.Directory]::CreateDirectory((Join-Path $directory 'app\backend\scripts')).FullName
        Copy-Item (Join-Path $repo 'LeanClientOptimizer.ps1') (Join-Path $directory 'app')
        foreach ($file in 'FullLanguage.Common.ps1', 'OperationState.Common.ps1', 'BrandCompatibility.Common.ps1') {
            Copy-Item (Join-Path $PSScriptRoot $file) $scripts
        }
        Copy-Item (Join-Path $repo 'backend\native\Storage\RooIndustriesPublication.cs') $scripts
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users,'Modify',$inherit,'None','Allow'))
        [void][IO.Directory]::CreateDirectory($baselines, $acl)
        [void][IO.Directory]::CreateDirectory($scratch, $acl)
        $worker = Join-Path $directory 'baseline.ps1'
        @'
param([string]$Root)
$env:TMP = $env:TEMP = Join-Path $PSScriptRoot 'scratch'
try { & (Join-Path $PSScriptRoot 'app\LeanClientOptimizer.ps1') -Action Baseline -DataRoot $Root | Out-Null; $result = 'saved' }
catch { $result = $_.Exception.GetBaseException().GetType().FullName }
[IO.File]::WriteAllText((Join-Path $env:TMP 'result'), $result)
'@ | Set-Content -LiteralPath $worker -Encoding UTF8
        Import-RooIndustriesTemporaryFile
        $boundary = [RooIndustries.Storage.Publication]::Classify($root)
        $unmet = if ($null -ne [RooIndustries.Storage.Publication]::Recorded([RooIndustries.Storage.Publication]::Marker($root))) {
            'a lock record is present'
        } elseif ($boundary.IsWellKnown([Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid)) {
            'its boundary is Administrators (Classify returned ' + $boundary.Value + ')'
        }
        Check (-not $unmet) ('The administrator-provisioned data root has no lock record and is not an administrators-only folder' +
            $(if ($unmet) { ': ' + $unmet } else { '' }))
        if ($unmet) { return }
        $name = 'RooIndustries' + [Guid]::NewGuid().ToString('N').Substring(0, 7)
        $random = [byte[]]::new(32)
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($random) } finally { $rng.Dispose() }
        $password = ConvertTo-SecureString ('Pv!2' + [Convert]::ToBase64String($random)) -AsPlainText -Force
        [Array]::Clear($random, 0, $random.Length)
        try {
            $account = New-LocalUser -Name $name -Password $password
            if (-not (Get-LocalGroupMember -SID $users | Where-Object { $_.SID -eq $account.SID })) {
                Add-LocalGroupMember -SID $users -Member $account
            }
            $login = [Management.Automation.PSCredential]::new(('.\' + $name), $password)
            $arguments = '-NoProfile -NonInteractive -File "' + $worker + '" "' + $root + '"'
            $run = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $arguments `
                -WorkingDirectory $directory -Credential $login -PassThru
        } finally { $password.Dispose() }
        $reasons = @()
        if (-not $run.WaitForExit(120000)) { $reasons += 'the save did not finish' }
        $result = Join-Path $scratch 'result'
        $message = if ([IO.File]::Exists($result)) { [IO.File]::ReadAllText($result) } else { 'no result' }
        if ($message -cne 'saved') { $reasons += $message }
        $left = @(Get-ChildItem -LiteralPath $baselines -Force)
        $saved = @($left | Where-Object { $_.Name -like 'baseline-*.json' })
        if ($saved.Count -ne 1 -or -not (Get-Content -LiteralPath $saved[0].FullName -Raw | ConvertFrom-Json)) {
            $reasons += 'no readable baseline'
        }
        if ((@(Get-ChildItem -LiteralPath $root -Force).Name -join ',') -cne 'baselines' -or $left.Count -ne 1) { $reasons += 'a lock record or temporary file was left' }
        Check ($reasons.Count -eq 0) ('A standard account saves a baseline into an administrator-provisioned data root without a lock record' + $Label +
            $(if ($reasons.Count) { ': ' + ($reasons -join ', ') } else { '' }))
    } catch {
        Check $false ('The unrecorded data root check stopped: ' + $_.Exception.GetBaseException().GetType().FullName)
    } finally {
        if ($run) {
            try { if (-not $run.HasExited) { $run.Kill(); $run.WaitForExit() } } catch { $cleanup += 'save' } finally { $run.Dispose() }
        }
        if ($account) {
            try {
                $filter = "SID='" + $account.SID.Value + "'"
                $clock = [Diagnostics.Stopwatch]::StartNew()
                while (@(Get-CimInstance Win32_UserProfile -Filter $filter | Where-Object Loaded).Count -and
                    $clock.Elapsed.TotalSeconds -lt 90) { Start-Sleep -Milliseconds 500 }
                Get-CimInstance Win32_UserProfile -Filter $filter | Remove-CimInstance
            } catch { $cleanup += 'profile' }
            try { Remove-LocalUser -SID $account.SID } catch { $cleanup += 'account' }
        }
        try { $fixture.Delete($true) } catch { $cleanup += 'folder' }
        Check ($cleanup.Count -eq 0) ('The data root account and fixture are removed' +
            $(if ($cleanup.Count) { ': ' + ($cleanup -join ', ') } else { '' }))
    }
}
function Invoke-DiskPart([string[]]$Lines) {
    $script = Join-Path $root ('diskpart-' + [Guid]::NewGuid().ToString('N') + '.txt')
    [IO.File]::WriteAllLines($script, $Lines)
    $output = diskpart /s $script
    if ($LASTEXITCODE) { throw ('diskpart failed: exit code ' + $LASTEXITCODE) }
}
function Mount-Volume([string]$FileSystem, [string]$Folder) {
    $vhd = Join-Path $root ($FileSystem + '.vhdx')
    $letter = [char[]](70..90) | Where-Object { -not (Test-Path ([string]$_ + ':\')) } | Select-Object -First 1
    $disks.Add($vhd) | Out-Null
    $size = if ($FileSystem -eq 'refs') { 16384 } else { 256 }
    $create = 'create vdisk file="' + $vhd + '" maximum=' + $size + ' type=expandable'
    $format = 'format fs=' + $FileSystem + ' quick label=pvustate'
    $select = 'select vdisk file="' + $vhd + '"'
    $assign = @("assign letter=$letter")
    if ($Folder) { $assign += 'assign mount="' + $Folder + '"' }
    Invoke-DiskPart (@($create, $select, 'attach vdisk', 'create partition primary', $format) + $assign)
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
    [IO.Directory]::SetAccessControl($folder, $own)
    $path = Join-Path $folder 'ps-state.json'
    Write-RooIndustriesOperationJson @{ number = 1 } $path
    $stale = [IO.File]::GetAccessControl($path)
    $users = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
    $stale.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users, 'Read', 'Allow'))
    [IO.File]::SetAccessControl($path, $stale)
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
    Write-SectionTime "$Label PowerShell writer"
    $permissions = if ($KeepsPermissions) { 'keeps-permissions' } else { 'any-permissions' }
    if ($Label -in 'NTFS','ReFS') {
        $arguments = @('-p:GovernorTestHooks=true', '--', '--publication', $Directory, $Label)
        & $DotNetPath run --project $project --configuration Release @arguments
        if ($LASTEXITCODE) {
            $script:failures++
            Write-Output ('FAIL ' + $Label + ' publication run exited ' + $LASTEXITCODE)
        }
        Write-SectionTime "$Label publication"
    }
    $stateVolumeBuild = Join-Path $root 'state-volume-build'
    & $DotNetPath build $project --configuration Release --nologo -v:q -clp:NoSummary --artifacts-path $stateVolumeBuild -o (Join-Path $stateVolumeBuild 'bin')
    if (-not $LASTEXITCODE) { & (Join-Path $stateVolumeBuild 'bin\OptimizerCore.exe') '--state-volume' (Join-Path $Directory 'cs') $Label $permissions }
    if ($LASTEXITCODE) {
        $script:failures++
        Write-Output ('FAIL ' + $Label + ' state-volume run exited ' + $LASTEXITCODE)
    }
    Write-SectionTime "$Label state-volume"
    if ($Label -eq 'Network share') {
        $previousPublicationContinue = [Environment]::GetEnvironmentVariable(
            'ROO_INDUSTRIES_SCENARIO_CONTINUE', 'Process')
        [Environment]::SetEnvironmentVariable('ROO_INDUSTRIES_SCENARIO_CONTINUE', '1', 'Process')
        try {
            $arguments = @(
                '-p:GovernorTestHooks=true', '--', '--publication-access',
                (Join-Path $Directory 'publication'), $governor
            )
            & $DotNetPath run --project $project --configuration Release @arguments
            if ($LASTEXITCODE) {
                $script:failures++
                Write-Output ('FAIL ' + $Label + ' refused-save retry run exited ' + $LASTEXITCODE)
            }
        } finally {
            [Environment]::SetEnvironmentVariable(
                'ROO_INDUSTRIES_SCENARIO_CONTINUE', $previousPublicationContinue, 'Process')
        }
        Write-SectionTime "$Label refused-save retry"
    }
    $cutDirectory = Join-Path (Split-Path $Directory -Parent) 'cut'
    $arguments = @('-p:GovernorTestHooks=true', '--', '--cut-writers', $cutDirectory, $Label, $PSScriptRoot, $governor, $setups)
    $cutOutput = @(& $DotNetPath run --project $project --configuration Release @arguments)
    $cutOutput | ForEach-Object { Write-Output $_ }
    if ($LASTEXITCODE) {
        $script:failures++
        Write-Output ('FAIL ' + $Label + ' cut-writer run exited ' + $LASTEXITCODE)
    }
    Write-SectionTime "$Label cut writers"
    $leftFiles = @(Get-ChildItem -LiteralPath $Directory -Recurse -Filter '*.tmp')
    Check ($leftFiles.Count -eq 0) "${Label}: no temporary file is left behind"
    if ($leftFiles.Count -gt 0) { Write-TemporaryPaths $Directory $leftFiles }
    $cutFiles = @(Get-ChildItem -LiteralPath $cutDirectory -Recurse -Filter '*.tmp')
    $knownPaths = @()
    $knownMalformed = $false
    foreach ($line in $cutOutput) {
        $text = [string]$line
        if (-not $text.StartsWith("KNOWN LIMIT $Label ", [StringComparison]::Ordinal)) { continue }
        $separator = $text.IndexOf(': ')
        if ($separator -lt 0) { $knownMalformed = $true; continue }
        $details = $text.Substring($separator + 2)
        $match = [regex]::Match($details, '^1 file\(s\): (.+)$')
        if (-not $match.Success) {
            $knownMalformed = $true
            continue
        }
        $knownPaths += $match.Groups[1].Value
    }
    $actualPaths = @(Write-TemporaryPaths $cutDirectory $cutFiles)
    $knownSorted = @($knownPaths | Sort-Object -CaseSensitive) -join "`n"
    $actualSorted = @($actualPaths | Sort-Object -CaseSensitive) -join "`n"
    if ($knownMalformed -or $knownSorted -cne $actualSorted) {
        Check $false "${Label}: every cut temporary must match one reported known limit"
        if ($cutFiles.Count -gt 0) { Write-TemporaryPaths $cutDirectory $cutFiles }
    } elseif ($knownPaths.Count -gt 0) {
        $summary = "KNOWN LIMIT " + $Label + " cut fixtures: " + $knownPaths.Count
        Write-Output ($summary + " file(s): " + ($knownPaths -join ', '))
    } else {
        Check ($cutFiles.Count -eq 0) "${Label}: no temporary file is left in the cut fixtures' directory"
    }
}
function Test-SetupRecord([string]$Label, [string]$Directory, [string]$ExpectedBoundary) {
    $folder = Join-Path $Directory ('setup-record-' + $Label)
    $appRoot = Join-Path $Directory ('setup-app-' + $Label)
    $state = Join-Path $folder 'state.json'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    New-Item -ItemType Directory -Path $appRoot -Force | Out-Null
    $shell = Join-Path $PSHOME 'powershell.exe'
    $setup = Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1'
    $null = @(& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $setup `
        -Action Suspend -AppRoot $appRoot -StatePath $state)
    $exit = $LASTEXITCODE
    $saved = $false
    if ($exit -eq 0 -and (Test-Path -LiteralPath $state -PathType Leaf)) {
        try {
            $json = Get-Content -LiteralPath $state -Raw -ErrorAction Stop
            $null = ConvertFrom-Json -InputObject $json -ErrorAction Stop
            $saved = -not [string]::IsNullOrWhiteSpace($json)
        } catch { $saved = $false }
    }
    $recorded = 'untrusted or missing'
    try {
        $sid = [RooIndustries.Storage.Publication]::Recorded(
            [RooIndustries.Storage.Publication]::Marker($folder))
        if ($sid) {
            if ($sid.IsWellKnown([Security.Principal.WellKnownSidType]::BuiltinUsersSid)) {
                $recorded = 'Users'
            } elseif ($sid.IsWellKnown([Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid)) {
                $recorded = 'Administrators'
            }
        }
    } catch { $recorded = 'untrusted or missing' }
    Check ($exit -eq 0 -and $saved -and $recorded -eq $ExpectedBoundary) `
        ("$Label setup-full Suspend saves state with a trusted lock record recorded as $ExpectedBoundary")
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
    Write-SectionTime 'governor build'
    Test-SharedPublication
    Write-SectionTime 'shared baseline accounts'
    Test-UnrecordedDataRoot 'ReadAndExecute'
    Write-SectionTime 'unrecorded data root'
    Test-UnrecordedDataRoot 'ListDirectory, ReadAttributes, ReadExtendedAttributes, Traverse, Synchronize' ', even when it cannot read the root''s permissions'
    Write-SectionTime 'unrecorded data root, list only'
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
        function Save-Record([string]$Folder) { try { [RooIndustries.Storage.Publication]::Record($Folder, [Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')); 'recorded' } catch { $_.Exception.GetBaseException().Message } }
        function Format-Saved([string]$Saved) { if ($Saved -eq 'recorded') { $Saved } else { 'refused' } }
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
    $continueChecks = [Environment]::GetEnvironmentVariable('ROO_INDUSTRIES_SCENARIO_CONTINUE', 'Process')
    [Environment]::SetEnvironmentVariable('ROO_INDUSTRIES_SCENARIO_CONTINUE', '1', 'Process')
    try {
        $arguments = @('-p:GovernorTestHooks=true', '--', '--publication-access', $root, $governor)
        & $DotNetPath run --project $project --configuration Release @arguments
        $keepRoot = $LASTEXITCODE -eq 3
        if ($keepRoot) { Check $false ('The publication-access SYSTEM task still runs, so the fixtures are kept: ' + (Split-Path -Leaf $root)) }
        elseif ($LASTEXITCODE) {
            $script:failures++
            Write-Output ('FAIL publication-access run exited ' + $LASTEXITCODE)
        }
    } finally {
        [Environment]::SetEnvironmentVariable('ROO_INDUSTRIES_SCENARIO_CONTINUE', $continueChecks, 'Process')
    }
    Write-SectionTime 'publication access'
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
    foreach ($format in @(@('FAT32', 'fat32'), @('exFAT', 'exfat'))) {
        $volume = Mount-Volume $format[1]
        Write-SectionTime ($format[0] + ' volume')
        Test-Writers $format[0] $volume $false
        if ($setups -eq 'setups') { Test-SetupRecord $format[0] $volume 'Users' }
        $folder = Join-Path $volume 'classify'
        New-Item -ItemType Directory -Path $folder | Out-Null
        $users = 'S-1-5-32-545'
        try {
            $kind = [RooIndustries.Storage.Publication]::Classify($folder).Value
            if ($kind -eq $users) {
                [RooIndustries.Storage.Publication]::Record($folder, [Security.Principal.SecurityIdentifier]::new($users))
                $kind += ', recorded ' + [RooIndustries.Storage.Publication]::Recorded([RooIndustries.Storage.Publication]::Marker($folder)).Value
            }
        } catch { $kind = $_.Exception.GetType().Name + ': ' + $_.Exception.Message }
        Check ($kind -eq "$users, recorded $users") ("$($format[0]): a folder on a volume with no permissions is recorded as shared by Users, never as one account's lock: " + ($kind -split ':')[0])
        Write-SectionTime ($format[0] + ' setup record and classify')
    }
    $share = 'pvu-state-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $shared = Join-Path $root 'share'
    New-Item -ItemType Directory -Path $shared | Out-Null
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    New-SmbShare -Name $share -Path $shared -FullAccess $user | Out-Null
    Write-SectionTime 'network share'
    Test-Writers 'Network share' ("\\localhost\$share\state") $false
    $mappedData = Join-Path $shared 'mapped-data'
    New-Item -ItemType Directory -Path $mappedData | Out-Null
    $mapDrive = [string]([char[]](70..90) | Where-Object { -not (Test-Path ([string]$_ + ':\')) } | Select-Object -First 1) + ':'
    $out = @(& net.exe use $mapDrive ("\\localhost\$share") 2>&1)
    if ($LASTEXITCODE -eq 0) {
        $mapped = $mapDrive
        $mappedSaved = Save-Record ($mapDrive + '\mapped-data')
        $mappedLeft = @(Get-ChildItem -LiteralPath $mappedData -Force).Count
        Check ($mappedSaved -like ('*The drive ' + $mapDrive + '\ is substituted or mapped and has no owner*') -and $mappedLeft -eq 0) ('A lock record saved on a drive mapped to a network share is refused naming the drive and leaves nothing on the share: ' + (Format-Saved $mappedSaved))
        $DataRoot = $mapDrive + '\mapped-data'
        Write-JsonFile @{number=5} ($DataRoot + '\harness.json')
        $mappedNames = @(Get-ChildItem -LiteralPath $mappedData -Force | ForEach-Object { $_.Name }) -join ','
        Check ($mappedNames -eq 'harness.json' -and (Get-Content -LiteralPath ($DataRoot + '\harness.json') -Raw | ConvertFrom-Json).number -eq 5 -and
            -not [RooIndustries.Storage.Publication]::SupportsLinks($DataRoot + '\harness.json')) ('A harness save under a data folder on a mapped drive is published by rename and records nothing on the share: ' + $mappedNames)
    } else { Write-Output ('SKIP mapped drive: net use could not map the fixture share (exit code ' + $LASTEXITCODE + '); the redirector prefix test in Publication.Device covers it') }
    Write-SectionTime 'mapped drive'
} finally {
    if ($mapped) {
        $out = @(& net.exe use $mapped /delete /y 2>&1)
        if ($LASTEXITCODE) { Check $false ('Fixture cleanup removes the mapped drive ' + $mapped + ': exit code ' + $LASTEXITCODE) }
    }
    if ($share) {
        try { Remove-SmbShare -Name $share -Force } catch { Check $false ('Fixture cleanup removes the share ' + $share + ': ' + $_.Exception.Message) }
    }
    foreach ($vhd in $disks) {
        try { Invoke-DiskPart @(('select vdisk file="' + $vhd + '"'), 'detach vdisk') }
        catch { Check $false ('Fixture cleanup detaches ' + (Split-Path -Leaf $vhd) + ': ' + $_.Exception.GetType().FullName) }
    }
    try { if (-not $keepRoot -and (Test-Path -LiteralPath $root)) { Remove-Item -LiteralPath $root -Recurse -Force } }
    catch { Check $false ('Fixture cleanup removes ' + (Split-Path -Leaf $root) + ': ' + $_.Exception.GetType().FullName) }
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
