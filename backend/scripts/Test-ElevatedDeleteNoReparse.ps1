$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-elevated-delete-' + [guid]::NewGuid().ToString('N'))
$canary = Join-Path $tempRoot 'canary'
function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
    Write-Host "PASS $Message"
}
function New-Tree([string]$Path) {
    New-Item -ItemType Directory -Path (Join-Path $Path 'a') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $Path 'a\x.txt'), 'x')
    [IO.File]::WriteAllText((Join-Path $Path 'b.txt'), 'b')
    return $Path
}
function Test-Refused([scriptblock]$Delete) {
    try { & $Delete; return $false } catch { return $true }
}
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
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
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
    Assert ((Test-Refused { Remove-RooIndustriesTree (Join-Path $ancestor 'keep.txt') }) -and (Test-RooIndustriesAdminCanary $canary)) 'A path under a link is refused'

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
} finally {
    Remove-RooIndustriesFixtureLinks $tempRoot
    if ([IO.Directory]::Exists($tempRoot)) { Remove-Item -LiteralPath $tempRoot -Recurse -Force }
}
