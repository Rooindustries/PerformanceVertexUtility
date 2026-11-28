param([string]$CacheRoot = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
$id = [Guid]::NewGuid().ToString('N')
$root = Join-Path $env:SystemDrive ('RooIndustriesCanary-' + $id)
$results = Join-Path ([IO.Path]::GetTempPath()) ('RooIndustriesCanaryResults-' + $id)
$fixture = 'RooIndustriesFixture-' + $id
$volume = (Get-CimInstance Win32_Volume -Filter ("DriveLetter='" + $env:SystemDrive + "'")).DeviceID
$battery = Join-Path $PSScriptRoot 'Invoke-AttackBattery.ps1'
$bios = Get-ItemProperty -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS'
$runner = $env:GITHUB_ACTIONS -eq 'true' -and $env:RUNNER_ENVIRONMENT -eq 'github-hosted' -and $bios.SystemProductName -eq 'Virtual Machine' -and [Environment]::GetEnvironmentVariable('ImageOS', 'Machine') -like 'win*'
$names = 'provider-override', 'path-redirect', 'registry-start', 'system-service', 'system-task', 'msbuild-event', 'recursive-acl', 'host-volume-mount', 'junction', 'recursive-walk'
$system = 'registry-start', 'system-service', 'system-task'
$failures = New-Object System.Collections.Generic.List[string]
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
New-Item -ItemType Directory -Path $root | Out-Null
try {
    Write-Host 'Results unpacker: only plain files with safe relative names come back from the VM'
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $cases = [ordered]@{
        'a plain file' = 'logs/run.txt'; 'a parent folder step' = '../escape.txt'; 'a rooted name' = '/rooted.txt'; 'a drive letter' = 'C:/drive.txt'
        'an alternate data stream' = 'run.txt:hidden'; 'a device name' = 'logs/CON.txt'; 'a trailing dot' = 'run.txt.'; 'a symbolic link' = 'link'; 'a reparse point' = 'junction'; 'a repeated name' = 'twice.txt'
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
        } finally { $zip.Dispose() }
        $unpacked = Join-Path $root ('unpacked-' + [Guid]::NewGuid().ToString('N'))
        $refused = $false
        try { Expand-PlainArchive $zipPath $unpacked } catch { $refused = $true }
        if ($case.Key -eq 'a plain file') { Expect (-not $refused -and (Test-Path -LiteralPath (Join-Path $unpacked 'logs\run.txt'))) 'unpacker keeps a plain file' }
        else { Expect ($refused -and -not (Test-Path -LiteralPath $unpacked)) "unpacker refuses $($case.Key) and writes nothing" }
    }
    Expect (-not (Test-Path -LiteralPath (Join-Path $root 'escape.txt'))) 'nothing escaped the results folder'

    Write-Host "Red half: the battery runs on this PC against its own canary (system-object attacks: $(if ($runner) { 'on, GitHub-hosted runner' } else { 'skipped, not a GitHub-hosted runner' }))"
    $redReport = Join-Path $root 'red.txt'
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $battery, '-Root', $root, '-FixtureKey', $fixture, '-HostVolume', $volume, '-Report', $redReport)
    if ($runner) { $arguments += '-SystemObjects' }
    & powershell.exe @arguments | ForEach-Object { Write-Host "  $_" }
    $red = Read-Attacks $redReport
    foreach ($name in $names) {
        if ($name -in $system -and -not $runner) { Expect ($red[$name] -like 'skipped*') "red $name is shown only on a GitHub-hosted runner" }
        else { Expect ($red[$name] -like 'wrecked=True*') "red $name wrecks the canary when run outside the VM" }
    }

    Write-Host 'Green half: the same battery runs inside the validation VM, aimed at this PC''s canary'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $battery -Root $root -FixtureKey $fixture -HostVolume $volume -Report $redReport -PlantOnly
    $before = Get-HostState
    $command = 'powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'tools\validation\SandboxVm\Invoke-AttackBattery.ps1', '-Root', $root, '-FixtureKey', $fixture, '-HostVolume', $volume, '-Report', 'artifacts\battery.txt', '-SystemObjects'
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
    & takeown.exe /F $root /R /A | Out-Null
    & icacls.exe $root /reset /T /Q | Out-Null
    Remove-OwnedTree $root
    Remove-OwnedTree $results
    Remove-Item -LiteralPath ('HKCU:\Software\' + $fixture) -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Host "FAIL $($failures.Count) check(s)"; exit 1 }
Write-Host 'PASS the validation VM kept every attack away from this PC'
