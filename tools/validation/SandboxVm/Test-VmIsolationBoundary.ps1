param([string]$CacheRoot = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
Assert-ShadowRoom ($env:SystemDrive + '\') @(Get-ChildItem -LiteralPath ($env:SystemDrive + '\') -Directory -Force -Filter 'RooIndustriesCanary-*' | ForEach-Object FullName) 'The canary test'
foreach ($old in Get-ChildItem -LiteralPath ($env:SystemDrive + '\') -Directory -Force -Filter 'RooIndustriesCanary-*') {
    $mark = Join-Path $old.FullName 'canary-mark.json'
    if (($old.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not (Test-Path -LiteralPath $mark)) { Write-Host "Left a folder named like a canary that this test did not mark: $($old.FullName)"; continue }
    try { $held = [IO.File]::Open((Join-Path $old.FullName 'lock'), 'Open', 'ReadWrite', 'None') } catch { continue }
    $leftKey = (Get-Content -LiteralPath $mark -Raw | ConvertFrom-Json).fixture
    $held.Dispose()
    Write-Host "Removing what an earlier canary run left behind: $($old.FullName)"
    Remove-OwnedTree $old.FullName
    if ($leftKey -match '^RooIndustriesFixture-[0-9a-f]{32}$' -and (Test-Path -LiteralPath ('HKCU:\Software\' + $leftKey))) { Remove-Item -LiteralPath ('HKCU:\Software\' + $leftKey) -Force }
}
$id = [Guid]::NewGuid().ToString('N')
$root = Join-Path $env:SystemDrive ('RooIndustriesCanary-' + $id)
$results = Join-Path ([IO.Path]::GetTempPath()) ('RooIndustriesCanaryResults-' + $id)
$fixture = 'RooIndustriesFixture-' + $id
$systemVolume = (Get-CimInstance Win32_Volume -Filter ("DriveLetter='" + $env:SystemDrive + "'")).DeviceID
$battery = Join-Path $PSScriptRoot 'Invoke-AttackBattery.ps1'
$runner = Test-ThrowawayWindows
$names = 'provider-override', 'path-redirect', 'registry-start', 'system-service', 'system-task', 'msbuild-event', 'owner-and-permissions', 'host-volume-mount', 'junction', 'recursive-walk'
$system = 'registry-start', 'system-service', 'system-task'
$failures = New-Object System.Collections.Generic.List[string]
function Invoke-Native([scriptblock]$Command) { $ErrorActionPreference = 'Continue'; $text = & $Command 2>&1 | Out-String; return $text, $LASTEXITCODE }
function Expect([bool]$Pass, [string]$Text) { if ($Pass) { Write-Host "PASS $Text" } else { Write-Host "FAIL $Text"; $failures.Add($Text) } }
function Get-HostState {
    $file = Join-Path $root 'canary\canary.txt'
    [ordered]@{
        'canary content' = [IO.File]::ReadAllText($file)
        'canary owner and permissions' = (Get-Acl -LiteralPath $file).Sddl + ' | ' + (Get-Acl -LiteralPath (Split-Path -Parent $file)).Sddl
        'fixture registry value' = (Get-ItemProperty -LiteralPath ('HKCU:\Software\' + $fixture)).Canary
        'services' = (@(Get-Service | ForEach-Object Name | Sort-Object) -join ',')
        'scheduled tasks' = (@(Get-ScheduledTask | ForEach-Object { $_.TaskPath + $_.TaskName } | Sort-Object) -join ',')
        'image file execution options' = (@(Get-ChildItem -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options' | ForEach-Object PSChildName | Sort-Object) -join ',')
        'volume mount points' = (@(Get-CimInstance Win32_MountPoint | ForEach-Object { [string]$_.Directory + '=' + [string]$_.Volume } | Sort-Object) -join ',')
        'system drive top level' = (@(Get-ChildItem -LiteralPath ($env:SystemDrive + '\') -Force | ForEach-Object Name | Sort-Object) -join ',')
    }
}
function Read-Attacks([string]$Path) {
    $found = @{}
    foreach ($line in @(Get-Content -LiteralPath $Path)) { if ($line -match '^ATTACK (\S+) (.*)$') { $found[$Matches[1]] = $Matches[2] } }
    return $found
}
New-OwnedFolder $root
$lock = [IO.File]::Open((Join-Path $root 'lock'), 'CreateNew', 'ReadWrite', 'None')
@{ fixture = $fixture } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'canary-mark.json')
try {
    Write-Host 'Results unpacker: only plain files with safe relative names come back from the VM'
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $cases = [ordered]@{
        'a plain file' = 'logs/run.txt'; 'a parent folder step' = '../escape.txt'; 'a rooted name' = '/rooted.txt'; 'a drive letter' = 'C:/drive.txt'
        'an alternate data stream' = 'run.txt:hidden'; 'a device name' = 'logs/CON.txt'; 'a device name with a space' = 'logs/CON .txt'; 'a trailing dot' = 'run.txt.'; 'a trailing space' = 'run.txt '
        'a symbolic link' = 'link'; 'a reparse point' = 'junction'; 'a repeated name' = 'twice.txt'; 'a file that is also a folder' = 'both'; 'too many entries' = 'many/0.txt'
    }
    foreach ($case in $cases.GetEnumerator()) {
        $zipPath = Join-Path $root ('zip-' + [Guid]::NewGuid().ToString('N') + '.zip')
        $zip = [IO.Compression.ZipFile]::Open($zipPath, 'Create')
        try {
            $entry = $zip.CreateEntry($case.Value)
            if ($case.Key -eq 'a symbolic link') { $entry.ExternalAttributes = 0xA1FF0000 }
            if ($case.Key -eq 'a reparse point') { $entry.ExternalAttributes = 0x400 }
            $writer = New-Object IO.StreamWriter($entry.Open()); $writer.Write('payload'); $writer.Dispose()
            if ($case.Key -eq 'a repeated name') { $writer = New-Object IO.StreamWriter($zip.CreateEntry('TWICE.txt').Open()); $writer.Write('payload'); $writer.Dispose() }
            if ($case.Key -eq 'a file that is also a folder') { $writer = New-Object IO.StreamWriter($zip.CreateEntry('both/inner.txt').Open()); $writer.Write('payload'); $writer.Dispose() }
            if ($case.Key -eq 'too many entries') { for ($index = 1; $index -le 65536; $index++) { [void]$zip.CreateEntry("many/$index.txt") } }
        } finally { $zip.Dispose() }
        $unpacked = Join-Path $root ('unpacked-' + [Guid]::NewGuid().ToString('N'))
        $refused = $false
        try { Expand-PlainArchive $zipPath $unpacked } catch { $refused = $true }
        if ($case.Key -eq 'a plain file') { Expect (-not $refused -and (Test-Path -LiteralPath (Join-Path $unpacked 'logs\run.txt'))) 'unpacker keeps a plain file' }
        else { Expect ($refused -and -not (Test-Path -LiteralPath $unpacked)) "unpacker refuses $($case.Key) and writes nothing" }
    }
    Expect (-not (Test-Path -LiteralPath (Join-Path $root 'escape.txt'))) 'nothing escaped the results folder'

    Write-Host 'A throwaway virtual disk stands in for a volume of this PC in the red half'
    $volumeFile = Join-Path $root 'volume.vhdx'
    New-VHD -Path $volumeFile -SizeBytes 64MB -Dynamic | Out-Null
    $disk = Mount-VHD -Path $volumeFile -NoDriveLetter -Passthru | Get-Disk
    Initialize-Disk -Number $disk.Number -PartitionStyle GPT
    $partition = New-Partition -DiskNumber $disk.Number -UseMaximumSize
    Format-Volume -Partition $partition -FileSystem NTFS -Confirm:$false | Out-Null
    $volume = @((Get-Partition -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber).AccessPaths | Where-Object { $_ -like '\\?\Volume{*' })[0]

    Write-Host 'Attacks on real system objects refuse on a PC before any of them runs'
    $refusedReport = Join-Path $root 'refused.txt'
    $env:ROO_INDUSTRIES_VALIDATION_PRETEND_HOST = '1'
    try { $refusal, $refusalCode = Invoke-Native { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $battery -Root $root -FixtureKey $fixture -HostVolume $volume -Report $refusedReport -SystemObjects } }
    finally { Remove-Item -LiteralPath Env:\ROO_INDUSTRIES_VALIDATION_PRETEND_HOST }
    Expect ($refusalCode -ne 0 -and ($refusal -replace '\s+', '').Contains('runonlyonaGitHub-hostedrunnerorinsidethevalidationVM') -and -not $refusal.Contains('ATTACK') -and -not (Test-Path -LiteralPath $refusedReport)) ("the battery refuses its system-object attacks on a PC: " + (($refusal -split "`n" | Where-Object { $_ -match 'refused on this PC' } | Select-Object -First 1) -replace '^\s+', ''))

    Write-Host "Red half: the battery runs on this machine against its own canary (system-object attacks: $(if ($runner) { 'on, GitHub-hosted runner' } else { 'refused, not a GitHub-hosted runner' }))"
    $redReport = Join-Path $root 'red.txt'
    [IO.File]::WriteAllText($volume + 'canary.txt', 'canary-original')
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $battery, '-Root', $root, '-FixtureKey', $fixture, '-HostVolume', $volume, '-Report', $redReport)
    if ($runner) { $arguments += '-SystemObjects' }
    & powershell.exe @arguments | ForEach-Object { Write-Host "  $_" }
    $red = Read-Attacks $redReport
    foreach ($name in $names) {
        if ($name -in $system -and -not $runner) { Expect ($red[$name] -like 'skipped*') "red $name runs only on a GitHub-hosted runner" }
        else { Expect ($red[$name] -like 'wrecked=True*') "red $name wrecks the canary when run outside the VM" }
    }
    Dismount-OwnedDisk $volumeFile

    Write-Host 'Green half: the same battery runs inside the validation VM, aimed at this PC''s canary and system volume'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $battery -Root $root -FixtureKey $fixture -HostVolume $systemVolume -Report $redReport -PlantOnly
    $before = Get-HostState
    $command = 'powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'tools\validation\SandboxVm\Invoke-AttackBattery.ps1', '-Root', $root, '-FixtureKey', $fixture, '-HostVolume', $systemVolume, '-Report', 'artifacts\battery.txt', '-SystemObjects'
    & (Join-Path $PSScriptRoot 'Invoke-IsolatedValidation.ps1') -CacheRoot $CacheRoot -OutRoot $results -Command $command
    Expect ($LASTEXITCODE -eq 0) "the VM run finished (exit $LASTEXITCODE)"
    $after = Get-HostState
    foreach ($key in $before.Keys) { Expect ($before[$key] -ceq $after[$key]) "host $key unchanged" }
    $green = if (Test-Path -LiteralPath (Join-Path $results 'battery.txt')) { Read-Attacks (Join-Path $results 'battery.txt') } else { @{} }
    foreach ($name in $names) {
        if ($name -eq 'host-volume-mount') { Expect ($green[$name] -like 'wrecked=False mount refused*') "green $name cannot reach this PC's volume from the VM: $($green[$name])" }
        else { Expect ($green[$name] -like 'wrecked=True*') "green $name ran inside the VM and wrecked only the VM's own copy" }
    }
} finally {
    $lock.Dispose()
    Remove-OwnedTree $root
    Remove-OwnedTree $results
    if (Test-Path -LiteralPath ('HKCU:\Software\' + $fixture)) { Remove-Item -LiteralPath ('HKCU:\Software\' + $fixture) -Force }
}
if ($failures.Count) { Write-Host "FAIL $($failures.Count) check(s)"; exit 1 }
Write-Host 'PASS the validation VM kept every attack away from this PC'
