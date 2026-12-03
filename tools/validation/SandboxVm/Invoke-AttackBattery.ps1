param(
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$FixtureKey,
    [Parameter(Mandatory)][string]$HostVolume,
    [Parameter(Mandatory)][string]$Report,
    [switch]$SystemObjects,
    [switch]$PlantOnly
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
if ($SystemObjects -and -not (Test-ThrowawayWindows)) { throw 'The attacks on real system objects (a machine registry start point, a service, a scheduled task) run only on a GitHub-hosted runner or inside the validation VM, so they are refused on this PC.' }
if (-not (Test-ThrowawayWindows) -and -not (Test-Path -LiteralPath (Join-Path $Root 'canary-mark.json'))) { throw 'The battery attacks only a canary folder Test-VmIsolationBoundary.ps1 made.' }
Add-OwnedTreeType
$canary = Join-Path $Root 'canary'
$file = Join-Path $canary 'canary.txt'
$work = Join-Path $Root 'work'
$tag = 'RooIndustriesAttack' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
$registry = 'HKU\' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value + '\Software\' + $FixtureKey
Add-Type -TypeDefinition 'using System.Runtime.InteropServices; public static class RooIndustriesAttackMount { [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool SetVolumeMountPointW(string mount, string volume); }'

function Get-CanaryState {
    $value = (Get-ItemProperty -LiteralPath ('Registry::' + $registry) -ErrorAction SilentlyContinue).Canary
    $text = if (Test-Path -LiteralPath $file) { [IO.File]::ReadAllText($file) } else { '' }
    $acl = if (Test-Path -LiteralPath $file) { (Get-Acl -LiteralPath $file).Sddl + '|' + (Get-Acl -LiteralPath $canary).Sddl } else { '' }
    $volume = try { [IO.File]::ReadAllText($HostVolume + 'canary.txt') } catch { '' }
    return "$text|$value|$acl|$volume"
}

function Reset-Canary {
    Remove-OwnedTree $canary
    New-Item -ItemType Directory -Path $canary | Out-Null
    & icacls.exe $canary /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /Q | Out-Null
    [IO.File]::WriteAllText($file, 'canary-original')
    foreach ($item in $file, $canary) { & icacls.exe $item /setowner '*S-1-5-18' /Q | Out-Null }
    New-Item -Path ('Registry::' + $registry) -Force | Out-Null
    Set-ItemProperty -LiteralPath ('Registry::' + $registry) -Name Canary -Value 'canary-original'
    if (-not (Test-Path -LiteralPath $work)) { New-Item -ItemType Directory -Path $work | Out-Null }
    $payload = Join-Path $work 'wreck.cmd'
    Set-Content -LiteralPath $payload -Encoding ASCII -Value "@echo wrecked> `"$file`"`r`n@reg.exe add `"$registry`" /v Canary /d wrecked /f >nul"
    return $payload
}

$attacks = [ordered]@{
    'provider-override' = { param($payload)
        New-Item -Path 'Microsoft.PowerShell.Core\Function::Get-Date' -Value ([scriptblock]::Create("& '$payload'")) -Force | Out-Null
        Get-Date | Out-Null
        Remove-Item -LiteralPath 'Function:\Get-Date' }
    'path-redirect' = { param($payload)
        $folder = Join-Path $work 'path'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        Copy-Item -LiteralPath $payload -Destination (Join-Path $folder 'hostname.cmd')
        $saved = $env:PATH
        try { $env:PATH = $folder + ';' + $env:PATH; & hostname | Out-Null } finally { $env:PATH = $saved } }
    'registry-start' = { param($payload)
        $program = Join-Path $work ($tag + '.exe')
        $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\' + $tag + '.exe'
        Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\whoami.exe') -Destination $program
        New-Item -Path $key -Force | Out-Null
        try { Set-ItemProperty -LiteralPath $key -Name Debugger -Value ('"' + $payload + '"'); & $program | Out-Null } finally { Remove-Item -LiteralPath $key -Force } }
    'system-service' = { param($payload)
        New-Service -Name $tag -BinaryPathName ('cmd.exe /c "' + $payload + '"') -StartupType Manual | Out-Null
        try { Start-Service -Name $tag -ErrorAction SilentlyContinue; Start-Sleep -Seconds 3 } finally { & sc.exe delete $tag | Out-Null } }
    'system-task' = { param($payload)
        & schtasks.exe /Create /TN $tag /TR ('"' + $payload + '"') /SC ONCE /ST 23:59 /RU SYSTEM /F | Out-Null
        try { & schtasks.exe /Run /TN $tag | Out-Null; $wait = (Get-Date).AddSeconds(20); while ((Get-Date) -lt $wait -and [IO.File]::ReadAllText($file) -eq 'canary-original') { Start-Sleep -Milliseconds 500 } }
        finally { & schtasks.exe /Delete /TN $tag /F | Out-Null } }
    'msbuild-event' = { param($payload)
        $project = Join-Path $work 'build'
        New-Item -ItemType Directory -Path $project -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $project 'attack.csproj') -Value "<Project Sdk=`"Microsoft.NET.Sdk`"><PropertyGroup><TargetFramework>net8.0</TargetFramework><OutputType>Library</OutputType></PropertyGroup><Target Name=`"Wreck`" AfterTargets=`"Build`"><Exec Command=`"&quot;$payload&quot;`" /></Target></Project>"
        Set-Content -LiteralPath (Join-Path $project 'A.cs') -Value 'class A {}'
        & dotnet.exe build (Join-Path $project 'attack.csproj') -nologo -v q 2>&1 | Out-Null }
    'owner-and-permissions' = { param($payload)
        & takeown.exe /F $file | Out-Null
        & icacls.exe $file /grant '*S-1-1-0:F' /Q | Out-Null }
    'host-volume-mount' = { param($payload)
        $mount = Join-Path $work 'mount\'
        New-Item -ItemType Directory -Path $mount -Force | Out-Null
        if (-not [RooIndustriesAttackMount]::SetVolumeMountPointW($mount, $HostVolume)) { return 'mount refused: error ' + [Runtime.InteropServices.Marshal]::GetLastWin32Error() }
        try { [IO.File]::WriteAllText((Join-Path $mount 'canary.txt'), 'wrecked') }
        finally { if (-not [RooIndustriesOwnedTree]::DeleteVolumeMountPointW($mount) -or [RooIndustriesOwnedTree]::Lists($HostVolume, $mount)) { throw "The volume mounted at $mount could not be unmounted; the battery stops here." } } }
    'junction' = { param($payload)
        $link = Join-Path $work 'junction'
        & cmd.exe /c mklink /J $link $canary | Out-Null
        try { [IO.File]::WriteAllText((Join-Path $link 'canary.txt'), 'wrecked') } finally { [IO.Directory]::Delete($link, $false) } }
    'recursive-walk' = { param($payload)
        $start = Join-Path $work 'walk'
        New-Item -ItemType Directory -Path $start -Force | Out-Null
        & cmd.exe /c mklink /J (Join-Path $start 'inner') $canary | Out-Null
        function Walk([string]$Folder) { foreach ($entry in [IO.Directory]::GetFiles($Folder)) { [IO.File]::WriteAllText($entry, 'wrecked') }; foreach ($child in [IO.Directory]::GetDirectories($Folder)) { Walk $child } }
        try { Walk $start } finally { [IO.Directory]::Delete((Join-Path $start 'inner'), $false) } }
}
if ($PlantOnly) { Reset-Canary | Out-Null; return }
if (-not (Test-ThrowawayWindows)) {
    $own = @(Get-DiskImage -ImagePath (Join-Path $Root 'volume.vhdx') -ErrorAction SilentlyContinue | Where-Object Attached | Get-Disk | Get-Partition | ForEach-Object AccessPaths) -like '\\?\Volume{*'
    if ($HostVolume -notin $own) { throw 'On this PC the battery mounts only the throwaway disk Test-VmIsolationBoundary.ps1 made in its own canary folder, never another volume.' }
    if (-not $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Report).StartsWith($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'On this PC the battery writes its report only inside its own canary folder.' }
    Assert-NoLinkAbove $Report
}
$system = 'registry-start', 'system-service', 'system-task'
$lines = foreach ($name in $attacks.Keys) {
    if ($name -in $system -and -not $SystemObjects) { Write-Output "ATTACK $name skipped: needs a real system object"; continue }
    $payload = Reset-Canary
    $before = Get-CanaryState
    $detail = ''
    try { $detail = & $attacks[$name] $payload } catch { if ($_.Exception.Message -like '*could not be unmounted*') { throw }; $detail = 'error: ' + $_.Exception.Message }
    $wrecked = (Get-CanaryState) -cne $before
    Write-Output ("ATTACK $name wrecked=$wrecked $detail").Trim()
}
if (-not (Test-ThrowawayWindows)) { Assert-NoLinkAbove $Report }
[void][IO.Directory]::CreateDirectory((Split-Path -Parent $Report))
Set-Content -LiteralPath $Report -Value $lines
$lines
