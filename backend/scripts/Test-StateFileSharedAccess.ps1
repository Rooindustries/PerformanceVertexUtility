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
$share = $null
$mapped = $null
function Check([bool]$Ok, [string]$Message) {
    if ($Ok) { Write-Output "PASS $Message" } else { $script:failures++; Write-Output "FAIL $Message" }
}
$sectionClock = [Diagnostics.Stopwatch]::StartNew()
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
                $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $worker + '" ' + $slot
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
            $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $worker + '" "' + $root + '"'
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
try {
    New-Item -ItemType Directory -Path $root | Out-Null
    $governor = Join-Path $root 'governor\RooIndustriesProcessGovernor.exe'
    $build = & (Join-Path $PSScriptRoot 'Build-NativeProcessGovernor.ps1') -OutputPath $governor -Force | ConvertFrom-Json
    Check ($build.status -eq 'built') 'The governor builds for the cut checks'
    if ($build.status -ne 'built') { throw 'The governor does not build, so the cut checks cannot run' }
    $setups = 'no-setups'
    try {
        $tasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskName -like '*OptimizationSuite.ProcessRules.*' }).Count
        $listed = @(schtasks.exe /Query /FO CSV /NH 2>$null)
        if ($LASTEXITCODE) { throw ('schtasks could not list the scheduled tasks (exit ' + $LASTEXITCODE + ')') }
        $tasks += @($listed | Where-Object { $_ -match 'OptimizationSuite\.ProcessRules\.' }).Count
        if ($tasks -eq 0) { $setups = 'setups' }
    } catch { Write-Output ('SKIP setup writers: the scheduled task list could not be read: ' + $_.Exception.Message) }
    Write-SectionTime 'governor build'
    $hookedExe = Build-OptimizerCoreFlavor 'hooks' @('-p:GovernorTestHooks=true', '--use-current-runtime', '--self-contained')
    Write-SectionTime 'OptimizerCore builds'
    Test-SharedPublication
    Write-SectionTime 'shared baseline accounts'
    Test-UnrecordedDataRoot 'ReadAndExecute'
    Write-SectionTime 'unrecorded data root'
    Test-UnrecordedDataRoot 'ListDirectory, ReadAttributes, ReadExtendedAttributes, Traverse, Synchronize' ', even when it cannot read the root''s permissions'
    Write-SectionTime 'unrecorded data root, list only'
    $continueChecks = [Environment]::GetEnvironmentVariable('ROO_INDUSTRIES_SCENARIO_CONTINUE', 'Process')
    [Environment]::SetEnvironmentVariable('ROO_INDUSTRIES_SCENARIO_CONTINUE', '1', 'Process')
    try {
        & $hookedExe '--publication-access' $root $governor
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
    $shareName = 'pvu-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $shared = Join-Path $root 'share'
    New-Item -ItemType Directory -Path $shared | Out-Null
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $share = (New-SmbShare -Name $shareName -Path $shared -FullAccess $user -Temporary).Name
    Write-SectionTime 'network share'
    Test-Writers 'Network share' ("\\localhost\$share\state") $false
    $ast = [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $repo 'LeanClientOptimizer.ps1'), [ref]$null, [ref]$null)
    $functions = $ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -in 'Register-DataRoot','Write-JsonFile'
    }, $true)
    . ([scriptblock]::Create(($functions.Extent.Text -join [Environment]::NewLine)))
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
