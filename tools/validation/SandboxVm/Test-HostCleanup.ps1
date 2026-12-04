param([Parameter(Mandatory)][string]$CacheRoot, [ValidateSet('Plant', 'Verify', 'PointInTime', 'Rebuild')][string]$Phase = 'Plant')
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
if (-not (Test-ThrowawayWindows)) { throw 'These checks make shadow copies, VMs, registry hives and mounts on purpose, so they run only on a GitHub-hosted runner.' }
Add-OwnedTreeType
$failures = New-Object System.Collections.Generic.List[string]
function Expect([bool]$Pass, [string]$Text) { if ($Pass) { Write-Host "PASS $Text" } else { Write-Host "FAIL $Text"; $failures.Add($Text) } }
function Refuses([scriptblock]$Action) { try { & $Action; return $false } catch { return $true } }
function Invoke-Native([scriptblock]$Command) { $ErrorActionPreference = 'Continue'; $text = & $Command 2>&1 | Out-String; return $text, $LASTEXITCODE }
function New-ScratchVolume([string]$File, [string]$Mount) {
    New-VHD -Path $File -SizeBytes 64MB -Dynamic | Out-Null
    $disk = Mount-VHD -Path $File -NoDriveLetter -Passthru | Get-Disk
    Initialize-Disk -Number $disk.Number -PartitionStyle GPT
    $partition = New-Partition -DiskNumber $disk.Number -UseMaximumSize
    Format-Volume -Partition $partition -FileSystem NTFS -Confirm:$false | Out-Null
    [void][IO.Directory]::CreateDirectory($Mount)
    Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber -AccessPath ($Mount.TrimEnd('\') + '\')
}
$pointInTimeList = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\Recovery\PITR\Snapshots'
function New-PointInTimeList {
    if ([Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($pointInTimeList)) { throw 'This runner keeps a point-in-time restore list of its own, so the checks that plant one cannot run.' }
    $made = @('SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\Recovery', 'SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\Recovery\PITR', $pointInTimeList) | Where-Object { -not [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($_) } | Select-Object -First 1
    [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($pointInTimeList).Dispose()
    $made
}
function Set-PointInTimeList([hashtable]$Entries) {
    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($pointInTimeList)
    $list = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($pointInTimeList)
    try { foreach ($name in $Entries.Keys) { $entry = $list.CreateSubKey($name); if ($null -ne $Entries[$name]) { $entry.SetValue('Id', $Entries[$name]) }; $entry.Dispose() } } finally { $list.Dispose() }
}
$planted = Join-Path ([IO.Path]::GetTempPath()) 'RooIndustriesPlantedCanary.txt'
$builder = Join-Path $PSScriptRoot 'New-ValidationBaseVhd.ps1'
$launcher = Join-Path $PSScriptRoot 'Invoke-IsolatedValidation.ps1'

if ($Phase -eq 'Rebuild') {
    $image = (Get-ChildItem -LiteralPath (Join-Path $CacheRoot 'base') -Directory -Force | Select-Object -First 1).FullName
    Remove-Item -LiteralPath (Join-Path $image 'ready')
    $kept = (Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = $env:SystemDrive + '\'; Context = 'ClientAccessible' }).ShadowID
    $log = Join-Path ([IO.Path]::GetTempPath()) 'RooIndustriesRebuild.log'
    $build = Start-Process -FilePath powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $builder + '"'), '-CacheRoot', $CacheRoot -RedirectStandardOutput $log -RedirectStandardError ($log + '.err') -PassThru -NoNewWindow
    $null = $build.Handle
    $deadline = (Get-Date).AddMinutes(30)
    while (-not $build.HasExited -and (Get-Date) -lt $deadline -and -not ((Get-Content -LiteralPath $log -Raw -ErrorAction SilentlyContinue) -match 'Capturing the operating system image')) { Start-Sleep -Seconds 5 }
    Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $kept } | Remove-CimInstance
    $build.WaitForExit()
    $text = (Get-Content -LiteralPath $log -Raw) + (Get-Content -LiteralPath ($log + '.err') -Raw)
    Write-Host $text
    Expect ($build.ExitCode -ne 0 -and ($text -replace '\s+', '').ToUpperInvariant().Contains($kept.ToUpperInvariant()) -and -not @(Get-ChildItem -LiteralPath (Join-Path $CacheRoot 'base') -Directory -Force | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'ready') }).Count) "a rebuild during which a shadow copy is deleted fails, names it, and leaves its image unmarked: $kept"
    if ($failures.Count) { exit 1 }
    return
}

if ($Phase -eq 'PointInTime') {
    $drive = $CacheRoot.Substring(0, 2)
    $listMade = $null; $dropped = $null; $users = @(); $liveLock = $null
    $image = (Get-ChildItem -LiteralPath (Join-Path $CacheRoot 'base') -Directory -Force | Select-Object -First 1).FullName
    try {
        foreach ($name in 'earlier-dead', 'earlier-live') {
            $old = Join-Path $CacheRoot "base\$name"
            New-OwnedFolder $old
            foreach ($file in 'builder-mark', 'ready') { Set-Content -LiteralPath (Join-Path $old $file) -Value $name }
            New-VHD -Path (Join-Path $old 'base.vhdx') -SizeBytes 64MB -Dynamic | Out-Null
            $run = Join-Path $CacheRoot ('runs\' + [Guid]::NewGuid().ToString('N'))
            New-OwnedFolder $run
            $token = [Guid]::NewGuid().ToString('N')
            $lock = [IO.File]::Open((Join-Path $run 'lock'), 'CreateNew', 'ReadWrite', 'None')
            @{ token = $token } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $run 'mark.json')
            $user = New-VM -Name ('RooIndustriesHostCheck-' + $token) -Generation 2 -NoVHD -MemoryStartupBytes 512MB -Path $run
            Set-VM -VM $user -Notes $token
            Add-VMHardDiskDrive -VM $user -Path (Join-Path $old 'base.vhdx')
            Start-VM -VM $user
            $users += $user
            if ($name -eq 'earlier-dead') { $lock.Dispose() } else { $liveLock = $lock }
        }
        $listMade = New-PointInTimeList
        Remove-Item -LiteralPath (Join-Path $image 'ready')
        $dropped = (Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = $drive + '\'; Context = 'ClientAccessible' }).ShadowID
        Set-PointInTimeList @{ $dropped = $dropped }
        $allocated = (Get-CimInstance Win32_ShadowStorage | Where-Object { $_.Volume.DeviceID -eq (Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $dropped }).VolumeName }).AllocatedSpace
        & vssadmin.exe resize shadowstorage /For=$drive /On=$drive ('/MaxSize={0}MB' -f ([math]::Ceiling($allocated / 1MB) + 512)) | Out-Host
        $log = Join-Path ([IO.Path]::GetTempPath()) 'RooIndustriesPointInTimeRebuild.log'
        $build = Start-Process -FilePath powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $builder + '"'), '-CacheRoot', $CacheRoot -RedirectStandardOutput $log -RedirectStandardError ($log + '.err') -PassThru -NoNewWindow
        $null = $build.Handle
        $deadline = (Get-Date).AddMinutes(30)
        while (-not $build.HasExited -and (Get-Date) -lt $deadline -and -not ((Get-Content -LiteralPath $log -Raw -ErrorAction SilentlyContinue) -match 'Capturing the operating system image')) { Start-Sleep -Seconds 5 }
        Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $dropped } | Remove-CimInstance
        $build.WaitForExit()
        $text = (Get-Content -LiteralPath $log -Raw) + (Get-Content -LiteralPath ($log + '.err') -Raw)
        Write-Host $text
        $flat = ($text -replace '\s+', '').ToUpperInvariant()
        Expect ($build.ExitCode -eq 0 -and $flat.Contains('THEIMAGEBUILDERGOESAHEAD') -and $flat.Contains($dropped.ToUpperInvariant()) -and -not $flat.Contains('SHADOWCOPIESWEREDELETED') -and (Test-Path -LiteralPath (Join-Path $image 'ready'))) 'a rebuild goes past a point-in-time restore copy, names it, and is marked ready once that copy is gone'
        Expect ($build.ExitCode -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $CacheRoot 'base\earlier-dead')) -and -not (Get-VM -Id $users[0].Id -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath (Join-Path $CacheRoot 'base\earlier-live\builder-mark')) -and $flat.Contains('LEAVINGANEARLIERIMAGEINPLACE') -and $flat.Contains('EARLIER-LIVE')) 'a build removes a dead run''s VM and the earlier image it used, and leaves an earlier image a live run uses in place, naming it'
        $liveLock.Dispose(); $liveLock = $null
        $again, $againCode = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $builder -CacheRoot $CacheRoot }
        Expect ($againCode -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $CacheRoot 'base\earlier-live')) -and -not (Get-VM -Id $users[1].Id -ErrorAction SilentlyContinue)) "the next start removes that run's VM and the earlier image once the run is gone: $again"
    } finally {
        foreach ($user in $users) { if (Get-VM -Id $user.Id -ErrorAction SilentlyContinue) { Stop-VM -VM $user -TurnOff -Force; Remove-VM -VM $user -Force } }
        if ($liveLock) { $liveLock.Dispose() }
        if ($dropped) { Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $dropped } | Remove-CimInstance }
        if ($listMade) { [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($listMade, $false) }
    }
    if ($failures.Count) { exit 1 }
    return
}

if ($Phase -eq 'Verify') {
    $root = Get-Content -LiteralPath $planted
    Expect (-not (Test-Path -LiteralPath $root) -and -not @(Get-DiskImage -ImagePath (Join-Path $root 'volume.vhdx') -ErrorAction SilentlyContinue | Where-Object Attached).Count) "the canary's start unmounted, detached and removed what a killed canary run left: $root"
    Remove-OwnedTree $planted
    if ($failures.Count) { exit 1 }
    return
}

$scratch = Join-Path $env:SystemDrive ('RooIndustriesHostCheck-' + [Guid]::NewGuid().ToString('N'))
New-OwnedFolder $scratch
$work = $null; $vm = $null; $shadowId = $null; $heldCopy = $null; $leftover = $null; $unmarked = $null; $later = $null; $sessions = @(); $spareShadow = $null; $spareToken = $null; $heldSpare = $null; $inUse = $null; $listMade = $null
try {
    Write-Host 'The image leaves out the files, scheduled tasks, services and program registrations of this machine that are not Windows'' own'
    $listing = @(Get-Content -LiteralPath (Join-Path (Get-ChildItem -LiteralPath (Join-Path $CacheRoot 'base') -Directory -Force | Select-Object -First 1).FullName 'listing.txt'))
    foreach ($name in 'public-folder', 'task-files', 'driver-packages', 'scheduled-tasks', 'services', 'program-registrations', 'program-starts', 'executables', 'progids', 'shell-verbs', 'file-associations') { Expect (@($listing -like "CHECK PASS $name *").Count -eq 1) "the image listing passes $name" }
    Expect ((Test-Path -LiteralPath 'C:\Windows\System32\RooIndustriesSeeded.exe') -and @($listing -ceq 'LEFT OUT \Windows\System32\RooIndustriesSeeded.exe').Count -and @($listing -ceq 'LEFT OUT \Windows\SysWOW64\RooIndustriesSeeded.dat').Count -and @($listing -like 'CHECK PASS progids *RooIndustriesSeeded.File*').Count -and @($listing -like 'CHECK PASS shell-verbs *RooIndustriesSeeded*').Count -and @($listing -like 'CHECK PASS file-associations *.rooindustriesseeded RooIndustriesSeeded.File*').Count -and @($listing -like 'CHECK PASS file-associations *.txt RooIndustriesSeeded.File*').Count) 'the unsigned executables planted in System32 and SysWOW64, and the file type, file association and shell verb pointing at them, are not in the image'
    Expect (@($listing -ceq 'LEFT OUT \Python\DLLs\RooIndustriesSeeded.pyd').Count -and @($listing -ceq 'LEFT OUT \Program Files\dotnet\RooIndustriesSeeded.dll').Count -and @($listing -match '^CHECK PASS python .*needs: .*\bPyYAML\b.*; left out of site-packages: .*\brooindustriesseeded\b').Count) 'an unsigned executable in Python''s own folder or next to dotnet, and a package requirements.txt does not name, are not in the image, and a needed package''s file list naming a file outside site-packages is passed over'
    Expect (@($listing -like 'CHECK PASS shell-verbs *RooIndustriesSeededBare*').Count -and -not @($listing -like 'CHECK PASS shell-verbs *RooIndustriesSeededKept*').Count -and @($listing -like 'CHECK PASS progids *RooIndustriesSeededDenied*').Count) 'a verb naming a bare program the image lacks is removed, one the image finds through App Paths is kept, and a file type administrators may not read is still judged'
    Expect ((Test-Path -LiteralPath 'C:\Users\Public\RooIndustriesSeeded.txt') -and @($listing -like 'CHECK PASS scheduled-tasks *RooIndustriesSeededTask*').Count -and @($listing -like 'CHECK PASS services *RooIndustriesSeededService*').Count) 'the file, scheduled task and service planted on this runner before the build are not in the image'

    Write-Host 'Owned folders'
    $open = Join-Path $scratch 'open'
    [void][IO.Directory]::CreateDirectory($open)
    & icacls.exe $open /grant '*S-1-5-32-545:(OI)(CI)M' | Out-Null
    Expect (Refuses { New-OwnedFolder $open }) 'a folder another account can write to is refused, not trusted'
    [void][IO.Directory]::CreateDirectory((Join-Path $scratch 'target\inner'))
    & cmd.exe /c mklink /J (Join-Path $scratch 'linked') (Join-Path $scratch 'target') | Out-Null
    Expect (Refuses { New-OwnedFolder (Join-Path $scratch 'linked\inner\child') }) 'a folder with a link anywhere above it is refused'
    $fresh = Join-Path $scratch 'fresh'
    New-OwnedFolder $fresh
    $acl = Get-Acl -LiteralPath $fresh
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    $others = @($rules | Where-Object { $_.AccessControlType -ne 'Allow' -or $_.IdentityReference.Value -notin 'S-1-5-18', 'S-1-5-32-544' -or $_.FileSystemRights -ne 'FullControl' })
    Expect ($acl.AreAccessRulesProtected -and $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' -and $rules.Count -eq 2 -and -not $others.Count) ('a new folder is made for SYSTEM and administrators only, from the start: ' + $acl.GetSecurityDescriptorSddlForm('Owner, Access'))

    Write-Host 'The cache keeps one entry of its own in the list of files shadow copies leave out'
    $list = 'HKLM:\SYSTEM\CurrentControlSet\Control\BackupRestore\FilesNotToSnapshot'
    $cache = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CacheRoot).TrimEnd('\')
    $gone = Join-Path $scratch 'removed-cache'
    New-ItemProperty -LiteralPath $list -Name ('RooIndustriesValidationVm ' + $gone) -PropertyType MultiString -Value ($gone + '\* /s') -Force | Out-Null
    $entries = { $key = Get-Item -LiteralPath $list; @($key.GetValueNames() | Sort-Object | ForEach-Object { $_ + '=' + (@($key.GetValue($_)) -join '|') }) }
    $othersBefore = @(& $entries | Where-Object { $_ -notlike 'RooIndustriesValidationVm *' })
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $builder -CacheRoot $CacheRoot | Out-Null
    $after = @(& $entries)
    Expect ($after -contains "RooIndustriesValidationVm $cache=$cache\* /s") "the cache's entry is there once the builder has run: RooIndustriesValidationVm $cache"
    Expect ($after -notcontains "RooIndustriesValidationVm $gone=$gone\* /s") 'an entry left for a folder that is gone is removed on the next run'
    Expect ((@($after | Where-Object { $_ -notlike 'RooIndustriesValidationVm *' }) -join "`n") -ceq ($othersBefore -join "`n")) "every other entry in the list is untouched ($($othersBefore.Count) entries)"
    $spare = Join-Path $scratch 'spare-cache'
    New-ValidationCache $spare
    $made = @(& $entries) -contains "RooIndustriesValidationVm $spare=$spare\* /s"
    & $launcher -CacheRoot $spare -RemoveCache | Out-Host
    Expect ($made -and -not (Test-Path -LiteralPath $spare) -and -not (@(& $entries) -like "RooIndustriesValidationVm $spare=*").Count) 'removing a cache removes its folder and its entry'
    $output, $code = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $launcher -CacheRoot $fresh -RemoveCache }
    Expect ($code -ne 0 -and (Test-Path -LiteralPath $fresh)) 'a folder that is not a cache the tool made is not removed'
    $adopted = Join-Path $scratch 'adopted'
    New-OwnedFolder $adopted
    Set-Content -LiteralPath (Join-Path $adopted 'notes.txt') -Value 'kept'
    Expect ((Refuses { New-ValidationCache $adopted }) -and (Test-Path -LiteralPath (Join-Path $adopted 'notes.txt')) -and -not (@(& $entries) -like "RooIndustriesValidationVm $adopted=*").Count) 'a folder that already holds files the tool did not make is not taken as a cache, and gets no entry'

    Write-Host '-RemoveCache removes only what the tool can show is its own, through the paths the builder and launcher use'
    $spare = Join-Path $scratch 'spare-killed'
    New-ValidationCache $spare
    $killed = Join-Path $spare ('work-' + [Guid]::NewGuid().ToString('N'))
    New-OwnedFolder $killed
    $spareToken = [Guid]::NewGuid().ToString('N')
    $spareShadow = (Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = $env:SystemDrive + '\'; Context = 'ClientAccessible' }).ShadowID
    @{ token = $spareToken; shadows = @($spareShadow) } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $killed 'build-mark.json')
    [void][IO.Directory]::CreateDirectory((Join-Path $killed 'hives'))
    & reg.exe save 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' (Join-Path $killed 'hives\SOFTWARE') /y | Out-Null
    & reg.exe load "HKLM\RooIndustriesVm-$spareToken-SOFTWARE" (Join-Path $killed 'hives\SOFTWARE') | Out-Null
    $leftOver = { ([Microsoft.Win32.Registry]::LocalMachine.GetSubKeyNames() -contains "RooIndustriesVm-$spareToken-SOFTWARE") -and [bool](Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $spareShadow }) -and (Test-Path -LiteralPath (Join-Path $killed 'build-mark.json')) }
    Set-Content -LiteralPath (Join-Path $spare 'notes.txt') -Value 'not the tool''s'
    [void][IO.Directory]::CreateDirectory((Join-Path $spare 'transfer\ordinary\reports'))
    Set-Content -LiteralPath (Join-Path $spare 'transfer\ordinary\reports\notes.txt') -Value 'not the tool''s'
    & cmd.exe /c mklink (Join-Path $spare 'build.lock') (Join-Path $env:SystemRoot 'win.ini') | Out-Null
    $stale = 'RooIndustriesValidationVm ' + (Join-Path $scratch 'stale-cache')
    New-ItemProperty -LiteralPath $list -Name $stale -PropertyType MultiString -Value ((Join-Path $scratch 'stale-cache') + '\* /s') -Force | Out-Null
    $output, $code = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $launcher -CacheRoot $spare -RemoveCache }
    $flat = $output -replace '\s+', ''
    Expect ($code -ne 0 -and $flat.Contains("$spare\notes.txt".Replace(' ', '')) -and $flat.Contains('transfer\ordinary\reports\notes.txt') -and $flat.Contains("$spare\build.lock".Replace(' ', '')) -and (& $leftOver)) "-RemoveCache refuses a cache holding something the tool did not make, at any depth or as a link with a mark's name, names each, and changes nothing: $output"
    Remove-OwnedTree (Join-Path $spare 'notes.txt'); Remove-OwnedTree (Join-Path $spare 'transfer'); [IO.File]::Delete((Join-Path $spare 'build.lock'))
    $busyRun = Join-Path $spare ('runs\' + [Guid]::NewGuid().ToString('N'))
    New-OwnedFolder (Join-Path $spare 'runs'); New-OwnedFolder $busyRun
    '{}' | Set-Content -LiteralPath (Join-Path $busyRun 'mark.json')
    $running = [IO.File]::Open((Join-Path $busyRun 'lock'), 'CreateNew', 'ReadWrite', 'None')
    try { $output, $code = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $launcher -CacheRoot $spare -RemoveCache } } finally { $running.Dispose() }
    Expect ($code -ne 0 -and ($output -replace '\s+', '').Contains('isrunning') -and (& $leftOver) -and (Test-Path -LiteralPath (Join-Path $busyRun 'mark.json')) -and (@(& $entries) -like "$stale=*").Count) '-RemoveCache refuses while a validation run uses the cache, and changes nothing, in the registry either'
    $output, $code = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $launcher -CacheRoot $spare -RemoveCache }
    Expect ($code -eq 0 -and -not (Test-Path -LiteralPath $spare) -and -not ([Microsoft.Win32.Registry]::LocalMachine.GetSubKeyNames() -contains "RooIndustriesVm-$spareToken-SOFTWARE") -and -not (Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $spareShadow })) "-RemoveCache unloads a killed build's hive and deletes its recorded shadow copy before it removes the cache: $output"

    Write-Host 'The remover undoes and checks every mount and disk before it deletes anything, and deletes marks last'
    $pinned = Join-Path $scratch 'pinned'
    New-OwnedFolder $pinned
    '{}' | Set-Content -LiteralPath (Join-Path $pinned 'mark.json')
    Set-Content -LiteralPath (Join-Path $pinned 'other.txt') -Value 'kept'
    & cmd.exe /c mklink /J (Join-Path $pinned 'a-link') $fresh | Out-Null
    $hold = [IO.File]::Open((Join-Path $pinned 'z-disk.vhdx'), 'CreateNew', 'ReadWrite', 'Read')
    try { $refused = Refuses { Remove-OwnedTree $pinned } } finally { $hold.Dispose() }
    Expect ($refused -and @('mark.json', 'other.txt', 'a-link', 'z-disk.vhdx' | Where-Object { Test-Path -LiteralPath (Join-Path $pinned $_) }).Count -eq 4) 'a disk the remover cannot show is detached and unused stops it before it deletes anything, links included'
    Remove-OwnedTree $pinned
    $sweepCache = Join-Path $scratch 'sweep-cache'
    $partial = Join-Path $sweepCache 'runs\partial'
    $markOnly = Join-Path $sweepCache 'runs\mark-only'
    foreach ($folder in $partial, $markOnly) { New-OwnedFolder $folder; '{}' | Set-Content -LiteralPath (Join-Path $folder 'mark.json') }
    foreach ($name in 'lock', 'a.bin', 'z.bin') { Set-Content -LiteralPath (Join-Path $partial $name) -Value $name }
    $hold = [IO.File]::Open((Join-Path $partial 'z.bin'), 'Open', 'Read', 'None')
    try { $null = Refuses { Remove-OwnedTree $partial } } finally { $hold.Dispose() }
    $left = @(Get-ChildItem -LiteralPath $partial -Force | ForEach-Object Name)
    Remove-DeadRuns $sweepCache
    Expect ($left -contains 'lock' -and $left -contains 'mark.json' -and -not (Test-Path -LiteralPath $partial) -and -not (Test-Path -LiteralPath $markOnly)) "a run removal that stops part-way keeps the lock and mark the sweep reads ($($left -join ', ')), and the next sweep removes it, as it does a run folder left with only its mark"
    $nearToken = [Guid]::NewGuid().ToString('N')
    $near = New-VM -Name ('RooIndustriesHostCheck-' + $nearToken) -Generation 2 -NoVHD -MemoryStartupBytes 512MB -Path (Join-Path $scratch 'run-10')
    Set-VM -VM $near -Notes $nearToken
    try { Expect (-not (Get-MarkedVm (Join-Path $scratch 'run-1') $nearToken).Count -and (Get-MarkedVm (Join-Path $scratch 'run-10') $nearToken).Count) 'a VM whose files are in run-10 is not taken for one in run-1' } finally { Remove-VM -VM $near -Force }

    Write-Host 'A run refuses before it deletes or rewrites cache files that shadow copies hold more of than their storage has room for'
    $drive = $cache.Substring(0, 2)
    $leftover = Join-Path $CacheRoot ('work-' + [Guid]::NewGuid().ToString('N'))
    $unmarked = Join-Path $CacheRoot ('runs\' + [Guid]::NewGuid().ToString('N'))
    $later = Join-Path $CacheRoot ('runs\' + [Guid]::NewGuid().ToString('N'))
    $write = { param($Folder, $Mark) New-OwnedFolder $Folder; '{}' | Set-Content -LiteralPath (Join-Path $Folder $Mark); $stream = [IO.File]::Create((Join-Path $Folder 'held.bin')); try { $buffer = New-Object byte[] 4MB; for ($index = 0; $index -lt 512; $index++) { $stream.Write($buffer, 0, $buffer.Length) } } finally { $stream.Dispose() } }
    & $write $leftover 'build-mark.json'
    & $write $unmarked 'mark.json'
    [IO.File]::Create((Join-Path $unmarked 'lock')).Dispose()
    $heldSpare = Join-Path ($drive + '\') ('RooIndustriesHostCheck-' + [Guid]::NewGuid().ToString('N'))
    New-ValidationCache $heldSpare
    & $write (Join-Path $heldSpare ('runs\' + [Guid]::NewGuid().ToString('N'))) 'mark.json'
    foreach ($folder in $CacheRoot, $heldSpare) { Set-CacheSnapshotExclusion $folder -Remove }
    try { $heldCopy = (Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = $drive + '\'; Context = 'ClientAccessible' }).ShadowID } finally { foreach ($folder in $CacheRoot, $heldSpare) { Set-CacheSnapshotExclusion $folder } }
    $device = (Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $heldCopy }).DeviceObject
    $present = { [bool](Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $heldCopy }) }
    $allocated = (Get-CimInstance Win32_ShadowStorage | Where-Object { $_.Volume.DeviceID -eq (Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $heldCopy }).VolumeName }).AllocatedSpace
    & vssadmin.exe resize shadowstorage /For=$drive /On=$drive ('/MaxSize={0}MB' -f ([math]::Ceiling($allocated / 1MB) + 512)) | Out-Host
    & vssadmin.exe list shadowstorage /For=$drive | Out-Host
    Expect ((& $present) -and [IO.File]::Exists($device + $leftover.Substring(2) + '\held.bin') -and [IO.File]::Exists($device + $unmarked.Substring(2) + '\held.bin')) 'a shadow copy made before the cache had its entry holds the cache files'
    & $write $later 'mark.json'
    Expect (-not (Refuses { Assert-ShadowRoom $CacheRoot @($later) 'A check' })) 'files written after the shadow copy do not count as held'
    Remove-OwnedTree $later
    $names = { param($Text) (($Text -replace '\s+', '').ToUpperInvariant()).Contains($heldCopy.ToUpperInvariant()) }
    $output, $code = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $builder -CacheRoot $CacheRoot }
    Expect ((& $present) -and $code -ne 0 -and ($output -replace '\s+', '').Contains('Theimagebuilderwoulddeleteorrewrite') -and (& $names $output) -and (Test-Path -LiteralPath (Join-Path $leftover 'held.bin'))) 'the image builder refuses, naming the shadow copy at risk, and leaves the files'
    Remove-OwnedTree $leftover
    $refusal = try { & $launcher -CacheRoot $CacheRoot -Minutes 5 -Command 'cmd.exe', '/c', 'exit' | Out-Host; '' } catch { $_.Exception.Message }
    Expect ((& $present) -and $refusal.StartsWith('The image builder would delete or rewrite') -and (& $names $refusal) -and -not @(Get-VM -Name 'RooIndustriesValidation-*').Count -and (Test-Path -LiteralPath (Join-Path $unmarked 'held.bin'))) "the launcher refuses before it starts a VM: $refusal"
    $output, $code = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $launcher -CacheRoot $heldSpare -RemoveCache }
    Expect ((& $present) -and $code -ne 0 -and ($output -replace '\s+', '').Contains('RemovingthevalidationVMcachewoulddeleteorrewrite') -and (& $names $output) -and @(Get-ChildItem -LiteralPath (Join-Path $heldSpare 'runs') -Recurse -Filter 'held.bin').Count) 'removing a cache whose files a shadow copy holds refuses too, naming the shadow copy, before it deletes anything'
    Write-Host 'Only shadow copies on the list of point-in-time restore copies Windows keeps may go, and only while that list has its usual shape'
    $listMade = New-PointInTimeList
    $stale = '{' + [Guid]::NewGuid().ToString().ToUpperInvariant() + '}'
    $refused = { Refuses { Assert-ShadowRoom $CacheRoot @($unmarked) 'A check' } }
    Set-PointInTimeList @{ $stale = $stale }
    Expect (& $refused) 'a shadow copy missing from the list is protected, though the list keeps a stale ID'
    Set-PointInTimeList @{ $heldCopy = $stale }
    Expect (& $refused) 'an entry whose Id is not its own name makes every shadow copy protected'
    Set-PointInTimeList @{ $heldCopy = $null }
    Expect (& $refused) 'an entry without an Id makes every shadow copy protected'
    Set-PointInTimeList @{ $heldCopy = $heldCopy; $stale = $stale }
    $said = @(& { Assert-ShadowRoom $CacheRoot @($unmarked) 'A check' } 6>&1)
    $message = (@($said | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData }) -join ' ')
    $returned = @($said | Where-Object { $_ -is [string] })
    Expect ((& $present) -and $message.StartsWith('A check goes ahead') -and (& $names $message) -and $returned.Count -eq 1 -and $returned[0] -eq $heldCopy) "a shadow copy on the list lets the check go ahead, naming it as one Windows may drop: $message"
    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($listMade)
    $listMade = $null
    $copies = @(Get-CimInstance Win32_ShadowCopy)
    Expect ((& $present) -and -not (Refuses { Assert-ShadowCopiesKept $copies 'the check ran' })) 'the after-build check passes while every shadow copy is still there'
    Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $heldCopy } | Remove-CimInstance
    $loss = try { Assert-ShadowCopiesKept $copies 'the check ran'; '' } catch { $_.Exception.Message }
    Expect (& $names $loss) "the after-build check fails loudly, naming the shadow copy that is gone: $loss"
    Remove-OwnedTree $unmarked

    Write-Host 'One image build at a time on this machine, whatever cache it uses, and the lock comes before the cache is touched'
    $decoy = Join-Path $CacheRoot 'base\0.0-decoy0000'
    New-OwnedFolder $decoy
    Set-Content -LiteralPath (Join-Path $decoy 'builder-mark') -Value '0.0-decoy0000'
    Set-Content -LiteralPath (Join-Path $decoy 'guest.key') -Value 'decoy'
    $workBefore = @(Get-ChildItem -LiteralPath $CacheRoot -Directory -Force -Filter 'work-*').Count
    $other = Join-Path $scratch 'other-cache'
    $held = Enter-BuildLock
    try {
        $output, $code = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $builder -CacheRoot $CacheRoot }
        $otherOutput, $otherCode = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $builder -CacheRoot $other }
        $removal, $removalCode = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $launcher -CacheRoot $heldSpare -RemoveCache }
    } finally { Exit-BuildLock $held }
    Expect ($code -ne 0 -and ($output -replace '\s+', '').Contains('Avalidationimagebuildorcacheremovalisrunning') -and (Test-Path -LiteralPath (Join-Path $decoy 'guest.key')) -and @(Get-ChildItem -LiteralPath $CacheRoot -Directory -Force -Filter 'work-*').Count -eq $workBefore) 'a second build refuses while the first holds the lock, and leaves the cache as it was'
    Expect ($otherCode -ne 0 -and ($otherOutput -replace '\s+', '').Contains('Avalidationimagebuildorcacheremovalisrunning') -and -not (Test-Path -LiteralPath $other) -and -not (@(& $entries) -like "RooIndustriesValidationVm $other=*").Count) 'a build in another cache refuses too, before it makes that cache or its entry'
    Expect ($removalCode -ne 0 -and (Test-Path -LiteralPath (Join-Path $heldSpare 'runs'))) 'removing a cache refuses while an image build holds the lock'
    Remove-OwnedTree $decoy
    & $launcher -CacheRoot $heldSpare -RemoveCache | Out-Host
    Expect (-not (Test-Path -LiteralPath $heldSpare)) 'removing a cache with a dead run in it removes the run and the cache once nothing holds the lock'

    Write-Host 'Results never go through a link or mount at or above their folder'
    $elsewhere = Join-Path $scratch 'elsewhere'
    [void][IO.Directory]::CreateDirectory((Join-Path $scratch 'zipped'))
    Set-Content -LiteralPath (Join-Path $scratch 'zipped\result.txt') -Value 'result'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $scratch 'zipped'), (Join-Path $scratch 'results.zip'))
    [void][IO.Directory]::CreateDirectory($elsewhere)
    & cmd.exe /c mklink /J (Join-Path $scratch 'results-link') $elsewhere | Out-Null
    Expect ((Refuses { Expand-PlainArchive (Join-Path $scratch 'results.zip') (Join-Path $scratch 'results-link\out') }) -and -not (Test-Path -LiteralPath (Join-Path $elsewhere 'out'))) 'the unpacker refuses a destination with a link above it and writes nothing'
    $refusal = try { & $launcher -CacheRoot $CacheRoot -Minutes 5 -OutRoot (Join-Path $scratch 'results-link\run') -Command 'cmd.exe', '/c', 'exit' | Out-Host; '' } catch { $_.Exception.Message }
    Expect ($refusal.StartsWith('Refusing a path through a link or mount') -and -not (Test-Path -LiteralPath (Join-Path $elsewhere 'run')) -and -not @(Get-VM -Name 'RooIndustriesValidation-*').Count) "the launcher refuses an -OutRoot with a link above it before it starts a VM: $refusal"
    Add-Type -Path (Join-Path $PSScriptRoot 'CloudFolder.cs')
    $cloud = Join-Path $scratch 'cloud'
    [void][IO.Directory]::CreateDirectory((Join-Path $cloud 'owned\synced'))
    Set-Content -LiteralPath (Join-Path $cloud 'owned\synced\file.txt') -Value 'synced'
    [RooIndustriesCloudFolder]::Register($cloud)
    try {
        foreach ($synced in 'owned\synced', 'owned\synced\file.txt') { [RooIndustriesCloudFolder]::Convert((Join-Path $cloud $synced)) }
        $placed = @($cloud, (Join-Path $cloud 'owned\synced'), (Join-Path $cloud 'owned\synced\file.txt') | Where-Object { [IO.File]::GetAttributes($_) -band [IO.FileAttributes]::ReparsePoint }).Count -eq 3
        Expect ($placed -and -not (Refuses { Expand-PlainArchive (Join-Path $scratch 'results.zip') (Join-Path $cloud 'out') }) -and (Test-Path -LiteralPath (Join-Path $cloud 'out\result.txt'))) 'the unpacker writes below a cloud-file folder, a reparse point that leads nowhere else'
        Expect ($placed -and -not (Refuses { Remove-OwnedTree (Join-Path $cloud 'owned') }) -and -not (Test-Path -LiteralPath (Join-Path $cloud 'owned'))) 'a folder holding cloud-file placeholders is walked and removed like a plain one'
    } finally { [RooIndustriesCloudFolder]::Unregister($cloud) }

    Write-Host 'Host tools started directly where they do not belong refuse before doing anything'
    $env:ROO_INDUSTRIES_VALIDATION_PRETEND_HOST = '1'
    try {
        $guestInit, $guestInitCode = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'validation-guest-init.ps1') }
        $stray = Join-Path $scratch 'stray-root'
        $battery, $batteryCode = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Invoke-AttackBattery.ps1') -Root $stray -FixtureKey 'RooIndustriesFixture-stray' -HostVolume 'none' -Report (Join-Path $stray 'report.txt') }
        $marked = Join-Path $scratch 'marked-root'
        New-OwnedFolder $marked
        '{}' | Set-Content -LiteralPath (Join-Path $marked 'canary-mark.json')
        $dVolume = (Get-CimInstance Win32_Volume -Filter "DriveLetter='D:'").DeviceID
        $foreign, $foreignCode = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Invoke-AttackBattery.ps1') -Root $marked -FixtureKey ('RooIndustriesFixture-' + [Guid]::NewGuid().ToString('N')) -HostVolume $dVolume -Report (Join-Path $marked 'report.txt') }
        New-ScratchVolume (Join-Path $marked 'volume.vhdx') (Join-Path $marked 'volume')
        $own = @(Get-DiskImage -ImagePath (Join-Path $marked 'volume.vhdx') | Get-Disk | Get-Partition | ForEach-Object AccessPaths) -like '\\?\Volume{*'
        $outside, $outsideCode = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Invoke-AttackBattery.ps1') -Root $marked -FixtureKey ('RooIndustriesFixture-' + [Guid]::NewGuid().ToString('N')) -HostVolume $own[0] -Report (Join-Path $scratch 'outside-report.txt') }
        & cmd.exe /c mklink /J (Join-Path $marked 'linked') $elsewhere | Out-Null
        $through, $throughCode = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Invoke-AttackBattery.ps1') -Root $marked -FixtureKey ('RooIndustriesFixture-' + [Guid]::NewGuid().ToString('N')) -HostVolume $own[0] -Report (Join-Path $marked 'linked\report.txt') }
    } finally { Remove-Item -LiteralPath Env:\ROO_INDUSTRIES_VALIDATION_PRETEND_HOST }
    Expect ($guestInitCode -ne 0 -and ($guestInit -replace '\s+', '').Contains('runsonlyinsidethevalidationimage')) 'the guest first-start script refuses outside the image'
    Expect ($batteryCode -ne 0 -and ($battery -replace '\s+', '').Contains('attacksonlyacanaryfolder') -and -not (Test-Path -LiteralPath $stray)) 'the attack battery refuses a folder the canary did not make, and writes nothing'
    Expect ($foreignCode -ne 0 -and ($foreign -replace '\s+', '').Contains('mountsonlythethrowawaydisk') -and -not (Test-Path -LiteralPath 'D:\canary.txt')) 'the attack battery started by hand refuses to mount a volume that is not its own throwaway disk, and writes nothing on it'
    Expect ($outsideCode -ne 0 -and ($outside -replace '\s+', '').Contains('writesitsreportonlyinside') -and -not (Test-Path -LiteralPath (Join-Path $scratch 'outside-report.txt'))) 'the attack battery started by hand refuses a report path outside its canary folder'
    Expect ($throughCode -ne 0 -and ($through -replace '\s+', '').Contains('Refusingapaththroughalinkormount') -and -not (Test-Path -LiteralPath (Join-Path $elsewhere 'report.txt'))) 'the attack battery started by hand refuses a report path through a link inside its canary folder, and writes nothing there'

    Write-Host 'The next build removes what a killed build left: its VM, loaded hive, shadow copy and work folder'
    $work = Join-Path $CacheRoot ('work-' + [Guid]::NewGuid().ToString('N'))
    New-OwnedFolder $work
    $token = [Guid]::NewGuid().ToString('N')
    $shadow = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = $env:SystemDrive + '\'; Context = 'ClientAccessible' }
    $shadowId = $shadow.ShadowID
    @{ token = $token; shadows = @($shadowId) } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $work 'build-mark.json')
    & cmd.exe /c mklink /D (Join-Path $work 'snap') ((Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $shadowId }).DeviceObject + '\') | Out-Null
    $vm = New-VM -Name ('RooIndustriesValidationBuild-' + $token) -Generation 2 -NoVHD -MemoryStartupBytes 512MB -Path $work
    Set-VM -VM $vm -Notes $token
    [void][IO.Directory]::CreateDirectory((Join-Path $work 'hives'))
    & reg.exe save 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' (Join-Path $work 'hives\SOFTWARE') /y | Out-Null
    & reg.exe load "HKLM\RooIndustriesVm-$token-SOFTWARE" (Join-Path $work 'hives\SOFTWARE') | Out-Null
    $leftBefore = ([Microsoft.Win32.Registry]::LocalMachine.GetSubKeyNames() -contains "RooIndustriesVm-$token-SOFTWARE") -and [bool](Get-VM -Id $vm.Id -ErrorAction SilentlyContinue) -and [bool](Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $shadowId })
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $builder -CacheRoot $CacheRoot | ForEach-Object { Write-Host "  $_" }
    Expect ($leftBefore -and $LASTEXITCODE -eq 0 -and -not (Test-Path -LiteralPath $work) -and -not (Get-VM -Id $vm.Id -ErrorAction SilentlyContinue) -and -not ([Microsoft.Win32.Registry]::LocalMachine.GetSubKeyNames() -contains "RooIndustriesVm-$token-SOFTWARE") -and -not (Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $shadowId })) 'the next build start removed the killed build''s VM, hive, shadow copy and work folder'

    Write-Host 'A session no command has used for an hour is removed by the next run start'
    $base = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $builder -CacheRoot $CacheRoot | Select-Object -Last 1
    $sessions = 'check-idle', 'check-copy'
    & $launcher -CacheRoot $CacheRoot -StartSession 'check-idle' | Out-Host
    [IO.File]::SetLastWriteTimeUtc((Join-Path $CacheRoot 'sessions\check-idle\mark.json'), [DateTime]::UtcNow.AddHours(-2))
    Stop-VM -Name 'RooIndustriesValidation-check-idle' -TurnOff -Force
    & $launcher -CacheRoot $CacheRoot -StartSession 'check-copy' | Out-Host
    Expect (-not (Test-Path -LiteralPath (Join-Path $CacheRoot 'sessions\check-idle')) -and -not @(Get-VM -Name 'RooIndustriesValidation-check-idle' -ErrorAction SilentlyContinue).Count) 'the idle session and its VM are gone after the next run start'

    Write-Host 'Files come out of the VM only up to their limit, and a VM starts only with room for its disk'
    $found = Get-ValidationSessionVm $CacheRoot 'check-copy'
    $session = New-PSSession -VMId $found.Vm[0].Id -Credential (Get-GuestCredential $found.Base)
    try {
        Invoke-Command -Session $session -ScriptBlock { [IO.File]::WriteAllBytes('C:\big.bin', (New-Object byte[] 3MB)); [IO.File]::WriteAllBytes('C:\fits.bin', (New-Object byte[] 9MB)) }
        Expect ((Refuses { Copy-BoundedFromSession $session 'C:\big.bin' (Join-Path $scratch 'big.bin') 1MB }) -and -not (Test-Path -LiteralPath (Join-Path $scratch 'big.bin'))) 'a file over the limit is refused before anything is written on this PC'
        Copy-BoundedFromSession $session 'C:\fits.bin' (Join-Path $scratch 'fits.bin') 10MB
        Expect ((Get-Item -LiteralPath (Join-Path $scratch 'fits.bin')).Length -eq 9MB) 'a file within the limit comes out whole, in pieces'
    } finally { Remove-PSSession -Session $session }
    New-ScratchVolume (Join-Path $scratch 'small.vhdx') (Join-Path $scratch 'small')
    Expect (Refuses { Assert-RoomForVm (Join-Path $scratch 'small') $base }) 'a VM does not start where its disk cannot grow to full size'
    Expect (-not (Refuses { Assert-RoomForVm $CacheRoot $base })) 'a VM starts where its disk has room'
    $inUse = Join-Path $scratch 'image-in-use'
    New-OwnedFolder $inUse
    foreach ($name in 'builder-mark', 'guest.key', 'listing.txt', 'ready') { Set-Content -LiteralPath (Join-Path $inUse $name) -Value $name }
    New-VHD -Path (Join-Path $inUse 'base.vhdx') -SizeBytes 64MB -Dynamic | Out-Null
    $inUseVm = New-VM -Name ('RooIndustriesHostCheck-' + [Guid]::NewGuid().ToString('N')) -Generation 2 -NoVHD -MemoryStartupBytes 512MB -Path (Join-Path $scratch 'image-user')
    Add-VMHardDiskDrive -VM $inUseVm -Path (Join-Path $inUse 'base.vhdx')
    Start-VM -VM $inUseVm
    try { Expect ((Refuses { Remove-OwnedTree $inUse }) -and @(Get-ChildItem -LiteralPath $inUse -Force).Count -eq 5) "an image folder whose disk a running VM uses is left whole, its marks and key included: $(@(Get-ChildItem -LiteralPath $inUse -Force | ForEach-Object Name) -join ', ')" }
    finally { Stop-VM -VM $inUseVm -TurnOff -Force; Remove-VM -VM $inUseVm -Force }

    Write-Host 'A killed canary run leaves a mounted volume in its folder for the next canary start to remove'
    $root = Join-Path $env:SystemDrive ('RooIndustriesCanary-' + [Guid]::NewGuid().ToString('N'))
    New-OwnedFolder $root
    [IO.File]::Create((Join-Path $root 'lock')).Dispose()
    @{ fixture = 'RooIndustriesFixture-' + [Guid]::NewGuid().ToString('N') } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'canary-mark.json')
    New-ScratchVolume (Join-Path $root 'volume.vhdx') (Join-Path $root 'work\mount')
    [IO.File]::WriteAllText((Join-Path $root 'work\mount\kept.txt'), 'volume')
    Set-Content -LiteralPath $planted -Value $root
} finally {
    foreach ($name in $sessions) { Stop-ValidationSession $CacheRoot $name }
    if ($vm -and (Get-VM -Id $vm.Id -ErrorAction SilentlyContinue)) { Remove-VM -VM $vm -Force }
    foreach ($name in @([Microsoft.Win32.Registry]::LocalMachine.GetSubKeyNames() -like 'RooIndustriesVm-*')) { [GC]::Collect(); & reg.exe unload "HKLM\$name" | Out-Null }
    if ($listMade) { [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($listMade, $false) }
    foreach ($id in $shadowId, $heldCopy, $spareShadow) { if ($id) { Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $id } | Remove-CimInstance } }
    foreach ($folder in $leftover, $unmarked, $later, $inUse) { if ($folder) { Remove-OwnedTree $folder } }
    if ($heldSpare -and (Test-Path -LiteralPath $heldSpare)) { Remove-OwnedTree $heldSpare; Set-CacheSnapshotExclusion $heldSpare -Remove }
    if ($work) { Remove-OwnedTree $work }
    Remove-OwnedTree $scratch
}
if ($failures.Count) { Write-Host "FAIL $($failures.Count) check(s)"; exit 1 }
Write-Host 'PASS host tools remove only what they marked, verify every unmount first, and refuse what they cannot trust'
