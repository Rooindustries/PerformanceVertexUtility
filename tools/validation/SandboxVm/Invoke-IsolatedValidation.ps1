param(
    [string[]]$Command = @(),
    [string]$Source = '',
    [string]$SourceZip = '',
    [string]$CacheRoot = '',
    [string]$OutRoot = '',
    [ValidateRange(1, 1440)][int]$Minutes = 240,
    [ValidatePattern('^$|^[A-Za-z0-9-]{1,40}$')][string]$StartSession = '',
    [ValidatePattern('^$|^[A-Za-z0-9-]{1,40}$')][string]$StopSession = '',
    [switch]$RemoveCache
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$env:PATH = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User') + ';' + $env:PATH
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
if (-not $Source) { $Source = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path }
if (-not $CacheRoot) { $CacheRoot = Join-Path $env:ProgramData 'RooIndustriesValidationVm' }
if ($StopSession) { Stop-ValidationSession $CacheRoot $StopSession; exit 0 }
if ($RemoveCache) {
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CacheRoot).TrimEnd('\')
    if (Test-Path -LiteralPath $full) {
        if (-not (Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\BackupRestore\FilesNotToSnapshot').GetValue('RooIndustriesValidationVm ' + $full)) { throw "Not a validation VM cache this tool made, so it stays: $full" }
        New-OwnedFolder $full
        try { $building = [IO.File]::Open((Join-Path $full 'build.lock'), 'OpenOrCreate', 'ReadWrite', 'None') } catch [IO.IOException] { throw 'A validation image build is running, so the cache stays.' }
        try {
            foreach ($vm in @(Get-VM | Where-Object { $_.Path.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase) })) { Stop-VM -VM $vm -TurnOff -Force; Remove-VM -VM $vm -Force }
            foreach ($item in @(Get-ChildItem -LiteralPath $full -Force | Where-Object Name -ne 'build.lock')) { Remove-OwnedTree $item.FullName }
        } finally { $building.Dispose() }
        Remove-OwnedTree $full
    }
    Set-CacheSnapshotExclusion $full -Remove
    Write-Host "Validation VM cache removed: $full"
    exit 0
}
if (-not $StartSession -and -not $Command.Count) { throw 'Give -Command, -StartSession, -StopSession or -RemoveCache.' }
$base = & (Join-Path $PSScriptRoot 'New-ValidationBaseVhd.ps1') -CacheRoot $CacheRoot | Select-Object -Last 1
$runs = Join-Path $CacheRoot 'runs'
Assert-ShadowRoom $CacheRoot @($runs, (Join-Path $CacheRoot 'sessions')) 'This validation run'
New-OwnedFolder $runs

foreach ($old in Get-ChildItem -LiteralPath $runs -Directory -Force) {
    $mark = Join-Path $old.FullName 'mark.json'
    if (($old.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not (Test-Path -LiteralPath $mark)) { continue }
    try { $held = [IO.File]::Open((Join-Path $old.FullName 'lock'), 'Open', 'ReadWrite', 'None') } catch { continue }
    try {
        $token = (Get-Content -LiteralPath $mark -Raw | ConvertFrom-Json).token
        $left = { @(Get-VM | Where-Object { $token -and $_.Notes -ceq $token -and $_.Path.StartsWith($old.FullName, [StringComparison]::OrdinalIgnoreCase) }) }
        foreach ($vm in & $left) {
            Write-Host "Removing a VM an earlier run left behind: $($vm.Name)"
            Stop-VM -VM $vm -TurnOff -Force
            Remove-VM -VM $vm -Force
        }
        if ((& $left).Count) { throw "A VM an earlier run left behind could not be removed, so its folder is kept: $($old.FullName)" }
    } finally { $held.Dispose() }
    Remove-OwnedTree $old.FullName
}
Remove-IdleValidationSessions $CacheRoot

$id = [Guid]::NewGuid().ToString('N')
if ($StartSession) {
    New-OwnedFolder (Join-Path $CacheRoot 'sessions')
    if (Test-Path -LiteralPath (Join-Path $CacheRoot "sessions\$StartSession")) { Stop-ValidationSession $CacheRoot $StartSession }
    $run = Join-Path $CacheRoot "sessions\$StartSession"
    New-OwnedFolder $run
    $lock = $null
} else {
    $run = Join-Path $runs $id
    New-OwnedFolder $run
    $lock = [IO.File]::Open((Join-Path $run 'lock'), 'CreateNew', 'ReadWrite', 'None')
}
$token = [Guid]::NewGuid().ToString('N')
@{ token = $token; base = $base } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $run 'mark.json')
if (-not $OutRoot) { $OutRoot = Join-Path $Source ('artifacts\vm-' + $id) }
$vm = $null
$session = $null
$job = $null
$exitCode = 1
$ready = $false
try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if ($SourceZip) { Copy-Item -LiteralPath $SourceZip -Destination (Join-Path $run 'source.zip') }
    else {
        $revision = (& git.exe -C $Source stash create)
        if (-not $revision) { $revision = 'HEAD' }
        & git.exe -C $Source archive --format=zip -o (Join-Path $run 'source.zip') $revision
        if ($LASTEXITCODE -ne 0) { throw "Could not snapshot $Source; it must be a git checkout." }
    }

    $packages = @{}
    $identifiers = New-Object System.Collections.Generic.HashSet[string]
    $zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $run 'source.zip'))
    $projects = foreach ($entry in @($zip.Entries | Where-Object { $_.FullName -like '*.csproj' })) {
        $reader = New-Object IO.StreamReader($entry.Open())
        try { [pscustomobject]@{ Name = $entry.FullName; Text = $reader.ReadToEnd() } } finally { $reader.Dispose() }
    }
    $zip.Dispose()
    foreach ($item in @($projects)) {
        $relative = $item.Name
        $project = [xml]$item.Text
        $frameworks = @($project.SelectNodes('//TargetFramework | //TargetFrameworks') | ForEach-Object { $_.InnerText -split ';' } | Where-Object { $_ })
        foreach ($rid in @($project.SelectNodes('//RuntimeIdentifiers | //RuntimeIdentifier') | ForEach-Object { $_.InnerText -split ';' } | Where-Object { $_ })) {
            if ($rid -notmatch '^[a-z0-9-]+$') { throw "Unexpected runtime identifier in ${relative}: $rid" }
            [void]$identifiers.Add($rid)
        }
        foreach ($reference in @($project.SelectNodes('//PackageReference[@Include and @Version]'))) {
            $name = $reference.GetAttribute('Include'); $version = $reference.GetAttribute('Version')
            if ($name -notmatch '^[A-Za-z0-9_.-]+$' -or $version -notmatch '^[A-Za-z0-9_.+-]+$') { throw "Unexpected package reference in ${relative}: $name $version" }
            foreach ($framework in $frameworks) {
                if ($framework -notmatch '^net[0-9.]+(-windows[0-9.]*)?$') { throw "Unexpected target framework in ${relative}: $framework" }
                if (-not $packages[$framework]) { $packages[$framework] = @{} }
                $packages[$framework]["$name|$version"] = $true
            }
        }
    }
    if ($packages.Count) {
        $restore = Join-Path $run 'restore'
        New-Item -ItemType Directory -Path $restore | Out-Null
        $groups = foreach ($framework in $packages.Keys) {
            "<ItemGroup Condition=`"'`$(TargetFramework)' == '$framework'`">" + (($packages[$framework].Keys | ForEach-Object { $p = $_ -split '\|'; "<PackageReference Include=`"$($p[0])`" Version=`"$($p[1])`" />" }) -join '') + '</ItemGroup>'
        }
        Set-Content -LiteralPath (Join-Path $restore 'restore.csproj') -Value ('<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFrameworks>' + ($packages.Keys -join ';') + '</TargetFrameworks><RuntimeIdentifiers>' + (@($identifiers) -join ';') + '</RuntimeIdentifiers></PropertyGroup>' + ($groups -join '') + '</Project>')
        Set-Content -LiteralPath (Join-Path $restore 'nuget.config') -Value '<?xml version="1.0" encoding="utf-8"?><configuration><packageSources><clear /><add key="nuget.org" value="https://api.nuget.org/v3/index.json" /></packageSources></configuration>'
        foreach ($sdk in @('dotnet.exe') + @(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe' | Where-Object { Test-Path -LiteralPath $_ })) {
            & $sdk restore (Join-Path $restore 'restore.csproj') --packages (Join-Path $run 'packages') --configfile (Join-Path $restore 'nuget.config') -p:ImportDirectoryBuildProps=false -p:ImportDirectoryBuildTargets=false -p:ImportDirectoryPackagesProps=false -nologo | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "Fetching the NuGet packages the repository references failed with $sdk." }
        }
        [IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $run 'packages'), (Join-Path $run 'packages.zip'), [IO.Compression.CompressionLevel]::Fastest, $false)
        Remove-OwnedTree (Join-Path $run 'packages')
    }

    $disk = Join-Path $run 'run.vhdx'
    Assert-RoomForVm $run $base
    New-VHD -Path $disk -ParentPath (Join-Path $base 'base.vhdx') -Differencing | Out-Null
    $memory = [long][math]::Min(16GB, [math]::Max(4GB, [math]::Floor((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 2GB) * 1GB))
    $vm = New-VM -Name ('RooIndustriesValidation-' + $(if ($StartSession) { $StartSession } else { $id })) -Generation 2 -MemoryStartupBytes $memory -VHDPath $disk -Path $run
    Set-VM -VM $vm -Notes $token -StaticMemory -ProcessorCount ([Environment]::ProcessorCount) -AutomaticCheckpointsEnabled $false -CheckpointType Disabled
    Get-VMNetworkAdapter -VM $vm | Remove-VMNetworkAdapter
    Set-VMFirmware -VM $vm -EnableSecureBoot Off
    Set-VMVideo -VM $vm -HorizontalResolution 1920 -VerticalResolution 1080 -ResolutionType Single
    $kept = '84EAAE65-2F2E-45F5-9BB5-0E857DC8EB47', '9F8233AC-BE49-4C79-8EE3-E7E1985B2077', '2497F4DE-E9FA-4204-80E4-4B75C46419C0'
    Get-VMIntegrationService -VM $vm | Where-Object { $_.Id.Split('\')[-1] -notin $kept } | Disable-VMIntegrationService
    $drives = @(Get-VMHardDiskDrive -VM $vm)
    $enabled = @(Get-VMIntegrationService -VM $vm | Where-Object { $_.Enabled -and $_.Id.Split('\')[-1] -notin $kept })
    if (@(Get-VMNetworkAdapter -VM $vm).Count -or $drives.Count -ne 1 -or $drives[0].Path -ne $disk -or @(Get-VMDvdDrive -VM $vm).Count -or $enabled.Count -or @(Get-VMComPort -VM $vm | Where-Object Path).Count) {
        throw 'The validation VM is not isolated; refusing to start it.'
    }
    Write-Host 'Validation VM: no network adapter, one disk (this run''s differencing disk), no DVD, no serial pipe, no file copy or data exchange service; PowerShell Direct only.'

    $credential = Get-GuestCredential $base
    Start-VM -VM $vm
    $deadline = (Get-Date).AddMinutes(10)
    while (-not $session) {
        try { $session = New-PSSession -VMId $vm.Id -Credential $credential -ErrorAction Stop }
        catch { if ((Get-Date) -gt $deadline) { throw 'The validation VM did not answer within 10 minutes.' }; Start-Sleep -Seconds 5 }
    }
    Copy-Item -ToSession $session -LiteralPath (Join-Path $run 'source.zip') -Destination 'C:\source.zip'
    if ($packages.Count) { Copy-Item -ToSession $session -LiteralPath (Join-Path $run 'packages.zip') -Destination 'C:\packages.zip' }
    $wrapper = {
        $log = 'C:\run\output.log'
        filter Write-Log { [IO.File]::AppendAllText($log, [string]$_ + [Environment]::NewLine) }
        Set-Location -LiteralPath 'C:\repo'
        $command = [string[]](Get-Content -LiteralPath 'C:\run\command.json' -Raw | ConvertFrom-Json)
        $global:LASTEXITCODE = 70
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'C:\repo\tools\scripts\Initialize-CiDataFolder.ps1' 2>&1 | Write-Log
        $code = $LASTEXITCODE
        if ($code -eq 0 -and $command.Count) {
            try {
                $program = (Get-Command -Name $command[0] -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
                $global:LASTEXITCODE = 71
                & $program @($command | Select-Object -Skip 1) 2>&1 | Write-Log
                $code = $LASTEXITCODE
            } catch { $_ | Write-Log; $code = 71 }
        }
        Set-Content -LiteralPath 'C:\run\exit.txt' -Value $code
    }
    $job = Invoke-Command -Session $session -AsJob -ArgumentList $wrapper.ToString(), $Command -ScriptBlock {
        param([string]$Wrapper, [string[]]$Command)
        $ErrorActionPreference = 'Stop'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        New-Item -ItemType Directory -Path 'C:\repo' | Out-Null
        & icacls.exe 'C:\repo' /grant ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value.Insert(0, '*') + ':(OI)(CI)F') | Out-Null
        [IO.Compression.ZipFile]::ExtractToDirectory('C:\source.zip', 'C:\repo')
        New-Item -ItemType Directory -Path 'C:\RooBuild' | Out-Null
        & icacls.exe 'C:\RooBuild' /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
        if (Test-Path -LiteralPath 'C:\packages.zip') { [IO.Compression.ZipFile]::ExtractToDirectory('C:\packages.zip', 'C:\packages'); [Environment]::SetEnvironmentVariable('NUGET_PACKAGES', 'C:\packages', 'Machine') }
        $deadline = (Get-Date).AddMinutes(5)
        while (-not (Get-Process -Name explorer -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like '*\ValidationGuest' })) {
            if ((Get-Date) -gt $deadline) { throw 'The guest administrator did not reach its desktop.' }
            Start-Sleep -Seconds 2
        }
        New-Item -ItemType Directory -Path 'C:\run' | Out-Null
        Set-Content -LiteralPath 'C:\run\run.ps1' -Value $Wrapper
        ConvertTo-Json -InputObject ([string[]]$Command) | Set-Content -LiteralPath 'C:\run\command.json'
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\run\run.ps1' -WorkingDirectory 'C:\repo'
        $principal = New-ScheduledTaskPrincipal -UserId 'ValidationGuest' -LogonType Interactive -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName 'RooIndustriesValidationRun' -Action $action -Principal $principal -Settings $settings | Out-Null
        Start-ScheduledTask -TaskName 'RooIndustriesValidationRun'
        $position = 0
        do {
            $finished = Test-Path -LiteralPath 'C:\run\exit.txt'
            if (Test-Path -LiteralPath 'C:\run\output.log') {
                $stream = [IO.File]::Open('C:\run\output.log', 'Open', 'Read', 'ReadWrite')
                try { [void]$stream.Seek($position, 'Begin'); $text = (New-Object IO.StreamReader($stream)).ReadToEnd(); $position = $stream.Position } finally { $stream.Dispose() }
                if ($text) { Write-Host -NoNewline $text }
            }
            if (-not $finished) { Start-Sleep -Seconds 2 }
        } until ($finished)
        if (Test-Path -LiteralPath 'C:\repo\artifacts') { [IO.Compression.ZipFile]::CreateFromDirectory('C:\repo\artifacts', 'C:\results.zip') }
        [int](Get-Content -LiteralPath 'C:\run\exit.txt')
    }
    $stop = (Get-Date).AddMinutes($Minutes)
    $results = @()
    while ($job.State -eq 'Running' -and (Get-Date) -lt $stop) { $results += @(Receive-Job -Job $job); [void](Wait-Job -Job $job -Timeout 5) }
    $results += @(Receive-Job -Job $job)
    if ($job.State -eq 'Running') { throw "The validation run did not finish within $Minutes minutes." }
    if ($job.State -ne 'Completed') { throw "The validation run ended in state $($job.State)." }
    $exitCode = [int]($results | Select-Object -Last 1)
    if ($StartSession) {
        if ($exitCode -ne 0) { throw "The validation VM session could not be prepared (exit $exitCode)." }
        $ready = $true
        Write-Host "Validation VM session ready: $StartSession"
        exit 0
    }
    if (Invoke-Command -Session $session -ScriptBlock { Test-Path -LiteralPath 'C:\results.zip' }) {
        Copy-BoundedFromSession $session 'C:\results.zip' (Join-Path $run 'results.zip')
        Expand-PlainArchive (Join-Path $run 'results.zip') $OutRoot
        Write-Host "Results: $OutRoot"
    }
    Write-Host "Validation VM exit code: $exitCode"
} finally {
    if ($job) { Stop-Job -Job $job -ErrorAction SilentlyContinue; Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
    if ($session) { Remove-PSSession -Session $session -ErrorAction SilentlyContinue }
    if (-not $ready) {
        $kept = $null
        if ($vm) { Stop-VM -VM $vm -TurnOff -Force -ErrorAction SilentlyContinue; try { Remove-VM -VM $vm -Force } catch { $kept = $_ } }
        if ($lock) { $lock.Dispose() }
        if ($kept) { Write-Warning "This run's VM could not be removed yet ($kept). Its marked folder stays for the next launcher run to sweep: $run" } else { Remove-OwnedTree $run }
    }
}
exit $exitCode
