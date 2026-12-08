$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-elevated-delete-' + [guid]::NewGuid().ToString('N'))
$canary = Join-Path $tempRoot 'canary'
function Assert([bool]$Condition, [string]$Message, [string]$Detail = '') {
    if (-not $Condition) { throw ($Message + $(if ($Detail) { ': ' + $Detail })) }
    Write-Host "PASS $Message"
}
function New-Tree([string]$Path) {
    New-Item -ItemType Directory -Path (Join-Path $Path 'a') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $Path 'a\x.txt'), 'x')
    [IO.File]::WriteAllText((Join-Path $Path 'b.txt'), 'b')
    return $Path
}
function Test-Refused([scriptblock]$Delete) {
    try { & $Delete; return $false } catch { return $_.Exception.Message -match 'A link replaced a path ancestor|NTSTATUS 0xC0000022' }
}
$hostShimSource = @'
using System;
using System.IO;
public static class RooIndustriesHostShim {
    public static int Main(string[] args) {
        using (Stream input = Console.OpenStandardInput())
        using (FileStream output = File.Create(System.Reflection.Assembly.GetEntryAssembly().Location + ".request")) { input.CopyTo(output); }
        Console.WriteLine("{\"status\":\"completed\",\"data\":{\"deleted\":true}}");
        return 0;
    }
}
'@
$shimSource = @'
using System;
using System.Diagnostics;
using System.IO;
public static class RooIndustriesProbeShim {
    public static int Main(string[] args) {
        if (args.Length == 3 && args[0] == "-exportProfile") {
            File.WriteAllText(args[2], "export");
            string link = Path.Combine(Path.GetDirectoryName(args[2]), "link");
            ProcessStartInfo start = new ProcessStartInfo("cmd.exe", "/d /c mklink /J \"" + link + "\" \"" + Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_CANARY") + "\"");
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            using (Process child = Process.Start(start)) { child.WaitForExit(); }
        }
        return 0;
    }
}
'@
try {
    if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'This check runs elevated, the way cleanup runs.' }
    New-RooIndustriesFixtureFolder $tempRoot
    New-RooIndustriesAdminCanary $canary

    $target = Join-Path $tempRoot 'target-link'
    New-RooIndustriesJunction $target $canary
    Remove-RooIndustriesTree $target
    Assert ((Test-RooIndustriesAdminCanary $canary) -and -not [IO.Directory]::Exists($target)) 'A link at the target is removed as a link'

    $tree = New-Tree (Join-Path $tempRoot 'child-link')
    New-RooIndustriesJunction (Join-Path $tree 'a\link') $canary
    Remove-RooIndustriesTree $tree
    Assert ((Test-RooIndustriesAdminCanary $canary) -and -not [IO.Directory]::Exists($tree)) 'A tree holding a link is removed and the link target is kept'

    $ancestor = Join-Path $tempRoot 'ancestor-link'
    New-RooIndustriesJunction $ancestor $canary
    $refused = Test-Refused { Remove-RooIndustriesTree (Join-Path $ancestor 'keep.txt') }
    Assert (Test-RooIndustriesAdminCanary $canary) 'A path under a link never reaches the link target'
    Assert $refused 'A path under a link is refused'

    $named = New-Tree (Join-Path $tempRoot ('caf' + [char]0xE9 + ' O' + [char]0x2019 + 'Neil ' + [char]0x6587))
    Remove-RooIndustriesTree $named
    Assert (-not [IO.Directory]::Exists($named)) 'A tree whose name has accented, curly-quote and CJK characters is removed'

    $install = Join-Path $tempRoot 'install'
    $bundled = Join-Path $install 'backend\bin\optimizer'
    New-Item -ItemType Directory -Path (Join-Path $install 'backend\scripts'), $bundled, (Join-Path $tempRoot 'override'), ($callerHost = Join-Path $tempRoot 'caller-host') | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1') -Destination (Join-Path $install 'backend\scripts')
    [IO.File]::WriteAllText((Join-Path $bundled 'hostpolicy.dll'), '')
    Add-Type -TypeDefinition $hostShimSource -OutputAssembly (Join-Path $bundled 'Optimizer.Host.exe') -OutputType ConsoleApplication
    $override = Join-Path $tempRoot 'override\dotnet.exe'
    Copy-Item -LiteralPath (Join-Path $bundled 'Optimizer.Host.exe') -Destination $override
    Copy-Item -LiteralPath (Join-Path $bundled 'Optimizer.Host.exe'), (Join-Path $bundled 'hostpolicy.dll') -Destination $callerHost
    $requested = Join-Path $tempRoot ('r' + [char]0xE9 + 'sum' + [char]0xE9 + ' ' + [char]0x2018 + [char]0x6587 + [char]0x2019)
    $savedDotNet = $env:ROO_INDUSTRIES_DOTNET_EXE
    try {
        $env:ROO_INDUSTRIES_DOTNET_EXE = $override
        & { . (Join-Path $install 'backend\scripts\BrandCompatibility.Common.ps1'); Remove-RooIndustriesTree $requested $callerHost $override }
    } finally { $env:ROO_INDUSTRIES_DOTNET_EXE = $savedDotNet }
    Assert ([IO.File]::Exists((Join-Path $bundled 'Optimizer.Host.exe.request')) -and -not [IO.File]::Exists($override + '.request') -and -not [IO.File]::Exists((Join-Path $callerHost 'Optimizer.Host.exe.request'))) 'An installed copy starts its bundled host even when an inherited setting or its caller names another program'
    $sent = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes((Join-Path $bundled 'Optimizer.Host.exe.request'))) | ConvertFrom-Json
    Assert ($sent.repoRoot -eq $install -and $sent.confirm -eq $true) 'The delete request names the install it came from'
    Assert (@($sent.fileTargets).Count -eq 1 -and $sent.fileTargets[0] -ceq $requested) 'The delete request carries the exact path, non-ASCII characters included'

    $checkout = Join-Path $tempRoot 'checkout'
    New-Item -ItemType Directory -Path (Join-Path $checkout 'backend\scripts') | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1') -Destination (Join-Path $checkout 'backend\scripts')
    & { . (Join-Path $checkout 'backend\scripts\BrandCompatibility.Common.ps1'); Remove-RooIndustriesTree (Join-Path $tempRoot 'checkout-target') $callerHost '' }
    Assert ([IO.File]::Exists((Join-Path $callerHost 'Optimizer.Host.exe.request'))) 'A source checkout without a built host deletes through the host its caller was given'

    $walled = New-RooIndustriesWalledLink (Join-Path $tempRoot 'walled') $canary
    Assert ((Test-Refused { Remove-RooIndustriesTree (Join-Path $walled 'keep.txt') }) -and (Test-RooIndustriesAdminCanary $canary)) 'A path under a link the elevated check cannot read is refused'

    $shim = Join-Path $tempRoot 'nvpi-shim.exe'
    Add-Type -TypeDefinition $shimSource -OutputAssembly $shim -OutputType ConsoleApplication
    $probeTemp = Join-Path $tempRoot 'probe-temp'
    New-Item -ItemType Directory -Path $probeTemp | Out-Null
    $savedTemp = $env:TEMP; $savedTmp = $env:TMP
    try {
        $env:TEMP = $probeTemp; $env:TMP = $probeTemp; $env:ROO_INDUSTRIES_TEST_CANARY = $canary
        & (Join-Path $PSScriptRoot 'Invoke-NvidiaNipCapabilityProbe.ps1') -NvpiExecutablePath $shim -AllowReadOnlyNvpiProbe | Out-Null
    } finally { $env:TEMP = $savedTemp; $env:TMP = $savedTmp; Remove-Item -LiteralPath 'Env:\ROO_INDUSTRIES_TEST_CANARY' -ErrorAction SilentlyContinue }
    Assert (Test-RooIndustriesAdminCanary $canary) 'The probe cleanup never reaches the target of a link left in its temp folder'
    Assert (@([IO.Directory]::GetFileSystemEntries($probeTemp)).Count -eq 0) 'The probe still removes its temp folder'

    $artifacts = Join-Path $tempRoot 'artifacts'
    $artifact = New-Tree (Join-Path $artifacts ('roo-industries-stutter-' + [guid]::NewGuid().ToString('N')))
    New-RooIndustriesJunction (Join-Path $artifact 'a\link') $canary
    & (Join-Path $PSScriptRoot 'Get-RooIndustriesValidationTempArtifacts.ps1') -ArtifactRoot $artifacts -MinimumAgeMinutes 0 -Cleanup | Out-Null
    Assert (Test-RooIndustriesAdminCanary $canary) 'The validation temp cleanup never reaches the target of a link inside an artifact'
    Assert (-not [IO.Directory]::Exists($artifact)) 'The validation temp cleanup still removes the artifact'

    $artifactCanary = Join-Path $tempRoot ('artifact-target\roo-industries-stutter-' + [guid]::NewGuid().ToString('N'))
    New-RooIndustriesAdminCanary $artifactCanary
    $linkedArtifacts = Join-Path $tempRoot 'artifact-link'
    New-RooIndustriesJunction $linkedArtifacts (Split-Path $artifactCanary -Parent)
    & (Join-Path $PSScriptRoot 'Get-RooIndustriesValidationTempArtifacts.ps1') -ArtifactRoot $linkedArtifacts -MinimumAgeMinutes 0 -Cleanup | Out-Null
    Assert (Test-RooIndustriesAdminCanary $artifactCanary) 'The validation temp cleanup never reaches through a linked artifact folder'

    $executionCanary = Join-Path $tempRoot 'execution-canary'
    New-RooIndustriesAdminCanary $executionCanary
    $executionRoot = New-RooIndustriesWalledLink (Join-Path $tempRoot 'execution-wall') $executionCanary
    $official = Join-Path $tempRoot 'official-preview.json'
    $manifest = Join-Path $tempRoot 'cleanup-manifest.json'
    ([pscustomobject]@{
        actionId = 'apps.previewOfficialUninstall'; schemaVersion = 1; productName = 'Roo Industries Optimization Suite'; dryRun = $true; status = 'preview'
        commands = @([pscustomobject]@{ appId = 'fixture:linked-app'; displayName = 'Linked Fixture'; rawCommand = 'preview only'; executable = 'preview.exe'; arguments = @(); protected = $false; blocked = $false; executionAllowed = $false })
        summary = [pscustomobject]@{ commandPreviewCount = 1; willRunUninstallers = $false }; warnings = @(); errors = @(); logs = @()
    } | ConvertTo-Json -Depth 12) | Set-Content -LiteralPath $official -Encoding UTF8
    ([pscustomobject]@{
        manifestId = 'linked-fixture-manifest'; productName = 'Roo Industries Optimization Suite'; schemaVersion = 1; appId = 'fixture:linked-app'; displayName = 'Linked Fixture'; dryRun = $true
        items = @([pscustomobject]@{ itemId = 'linked-file'; type = 'file'; target = (Join-Path $executionRoot 'keep.txt'); protected = $false; defaultSelected = $true })
        rollback = [pscustomobject]@{ backupRoot = (Join-Path $tempRoot 'execution-backup'); rollbackSupported = $true }
        summary = [pscustomobject]@{ itemCount = 1; willDeleteOnApply = $false; dryRunWritesState = $false }; warnings = @(); errors = @()
    } | ConvertTo-Json -Depth 12) | Set-Content -LiteralPath $manifest -Encoding UTF8
    $execution = (& (Join-Path $PSScriptRoot 'Invoke-UninstallCleanupExecution.ps1') -OfficialPreviewPath $official -CleanupManifestPath $manifest -FixtureRoot $executionRoot -BackupRoot (Join-Path $tempRoot 'execution-backup') -ConfirmApply -AllowDisposableFixtureApply -OfficialUninstallCommandApproved -CleanupDeletionManifestApproved) -join [Environment]::NewLine | ConvertFrom-Json
    Assert ((Test-RooIndustriesAdminCanary $executionCanary) -and $execution.status -eq 'blocked' -and -not (Test-Path -LiteralPath (Join-Path $tempRoot 'execution-backup'))) 'Uninstall cleanup refuses a fixture reached through a link the elevated check cannot read, before it copies anything' ('canary intact ' + (Test-RooIndustriesAdminCanary $executionCanary) + ', backup made ' + (Test-Path -LiteralPath (Join-Path $tempRoot 'execution-backup')) + ', result ' + ($execution | ConvertTo-Json -Depth 8 -Compress))

    $stutterCanary = Join-Path $tempRoot 'stutter-canary'
    New-RooIndustriesAdminCanary $stutterCanary
    $stutterRoot = New-RooIndustriesWalledLink (Join-Path $tempRoot 'stutter-wall') $stutterCanary
    $stutter = (& (Join-Path $PSScriptRoot 'Invoke-StutterOptimization.ps1') -OptimizationId shader-cache-cleanup -ShaderCacheRoot $stutterRoot -BackupRoot (Join-Path $tempRoot 'stutter-backup') -ConfirmApply -AllowDisposableFixtureApply) -join [Environment]::NewLine | ConvertFrom-Json
    Assert ((Test-RooIndustriesAdminCanary $stutterCanary) -and $stutter.status -eq 'blocked' -and -not (Test-Path -LiteralPath (Join-Path $tempRoot 'stutter-backup'))) 'Shader cache cleanup refuses a cache reached through a link the elevated check cannot read, before it copies anything' ('canary intact ' + (Test-RooIndustriesAdminCanary $stutterCanary) + ', backup made ' + (Test-Path -LiteralPath (Join-Path $tempRoot 'stutter-backup')) + ', result ' + ($stutter | ConvertTo-Json -Depth 8 -Compress))
} finally {
    Remove-RooIndustriesFixtureLinks $tempRoot
    if ([IO.Directory]::Exists($tempRoot)) { Remove-Item -LiteralPath $tempRoot -Recurse -Force }
}
