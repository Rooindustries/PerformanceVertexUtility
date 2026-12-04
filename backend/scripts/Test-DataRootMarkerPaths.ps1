$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
function Check([bool]$Passed,[string]$Message){if(-not $Passed){throw $Message};Write-Output ('PASS '+$Message)}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){Write-Output 'SKIP Data folder marker lookups need administrator rights to write their own marker value';return}
$wow=Join-Path $env:windir 'SysWOW64\WindowsPowerShell\v1.0\powershell.exe'
if([Environment]::Is64BitProcess -and (Test-Path -LiteralPath $wow)){
    & $wow -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath
    Check ($LASTEXITCODE -eq 0) 'The marker path checks pass in a 32-bit PowerShell too'
} elseif([Environment]::Is64BitProcess){Write-Output 'SKIP This PC has no 32-bit PowerShell for the marker path checks'}
$markerKey='SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
$hklm=Get-RooIndustriesMachineHive
$created=@()
$scratch='SOFTWARE\RooIndustriesMarkerPaths-'+[Guid]::NewGuid().ToString('N')
$long=Join-Path (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp') ('roo-industries-marker-paths-'+[Guid]::NewGuid().ToString('N'))
$names=@($long.ToUpperInvariant(),($long+'\ghost').ToUpperInvariant(),($long+'\inner').ToUpperInvariant(),($long+'\bare').ToUpperInvariant())
try {
    $other={param($Level) if($Level -eq $scratch+'\GovernorRoots'){$hklm.CreateSubKey($Level).Dispose()}}.GetNewClosure()
    Remove-RooIndustriesCreatedMachineKeys (New-RooIndustriesMachineKeys ($scratch+'\GovernorRoots') $other)
    $kept=$hklm.OpenSubKey($scratch+'\GovernorRoots')
    Check ($null -ne $kept) 'Cleanup keeps a key another writer created just before the test did'
    $kept.Dispose()
    [IO.Directory]::CreateDirectory($long)|Out-Null
    $short=(New-Object -ComObject Scripting.FileSystemObject).GetFolder($long).ShortPath
    if($short -eq $long -or $short -notmatch '~'){Write-Output 'SKIP This volume has no 8.3 short names, so a short path cannot be produced here';return}
    $created=New-RooIndustriesMachineKeys $markerKey
    Protect-RooIndustriesFixtureFolder $long $markerKey
    $key=$hklm.OpenSubKey($markerKey,$true)
    $user=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $key.SetValue($names[1],$user,[Microsoft.Win32.RegistryValueKind]::String)
    $key.Dispose()
    Start-Sleep -Milliseconds 200
    $later=Join-Path $long 'later\written.txt'
    [IO.Directory]::CreateDirectory((Split-Path $later))|Out-Null
    [IO.File]::WriteAllText($later,'after protection')
    $earlier=Join-Path $long 'earlier.txt'
    [IO.File]::WriteAllText($earlier,'before protection')
    (Get-Item -LiteralPath $earlier).CreationTimeUtc=[DateTime]::UtcNow.AddHours(-1)
    $shortLater=Join-Path $short 'later\written.txt'
    $shortEarlier=Join-Path $short 'earlier.txt'
    Check ($short -ne $long -and (Test-Path -LiteralPath $shortLater -PathType Leaf)) 'The 8.3 form of the folder differs from its long path and reaches the same files'
    Check (Test-RooIndustriesDataRootMarked $long) 'The long folder path finds the marker the app wrote'
    Check (Test-RooIndustriesDataRootMarked $short) 'The 8.3 folder path finds the same marker'
    Check (Test-RooIndustriesDataRootMarked ($short.ToLowerInvariant()+'\')) 'A lower case 8.3 path with a trailing backslash finds the same marker'
    Check (Test-RooIndustriesDataRootMarked (Join-Path $short 'ghost')) 'A marker for a folder that does not exist yet is found through the nearest existing 8.3 ancestor'
    Check (-not (Test-RooIndustriesDataRootMarked (Join-Path $short 'later'))) 'A folder inside a marked folder is not marked by that marker'
    Check (Test-RooIndustriesWrittenAfterProtection $shortLater) 'A file written after protection is recognized through the 8.3 path'
    Check (-not (Test-RooIndustriesWrittenAfterProtection $shortEarlier)) 'A file older than the protection is still refused through the 8.3 path'
    Check (-not (Test-RooIndustriesWrittenAfterProtection (Join-Path $short 'missing.txt'))) 'A missing file is never recognized as written after protection'
    Protect-RooIndustriesFixtureFolder (Join-Path $long 'inner') $markerKey ([DateTime]::UtcNow.AddHours(-1))
    $key=$hklm.OpenSubKey($markerKey,$true)
    $key.SetValue($names[3],$user,[Microsoft.Win32.RegistryValueKind]::String)
    $key.Dispose()
    $carried=Join-Path $long 'inner\carried.txt'
    [IO.Directory]::CreateDirectory((Split-Path $carried))|Out-Null
    [IO.File]::WriteAllText($carried,'copied in when the outer folder was protected')
    (Get-Item -LiteralPath $carried).CreationTimeUtc=[DateTime]::UtcNow.AddMinutes(-30)
    $bare=Join-Path $long 'bare\later.txt'
    [IO.Directory]::CreateDirectory((Split-Path $bare))|Out-Null
    [IO.File]::WriteAllText($bare,'inside a folder whose marker has no protection time')
    Check (-not (Test-RooIndustriesWrittenAfterProtection $carried)) 'A file newer than a nested marker but older than the outer marker is not recognized as written after protection'
    Check (-not (Test-RooIndustriesWrittenAfterProtection $bare)) 'A file inside a folder whose marker has no protection time is not recognized as written after protection'
    $outside=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-marker-paths-outside-'+[Guid]::NewGuid().ToString('N')+'.txt')
    [IO.File]::WriteAllText($outside,'outside every marked folder')
    $workingFolder=[Environment]::CurrentDirectory
    try {
        [Environment]::CurrentDirectory=$long
        Check ((Get-RooIndustriesDataRootMarkerName ([IO.Path]::GetPathRoot($long))) -eq [IO.Path]::GetPathRoot($long).TrimEnd('\').ToUpperInvariant()) 'A drive root never resolves to the current folder of the process'
        Check (-not (Test-RooIndustriesWrittenAfterProtection $outside)) 'A file outside every marked folder is not recognized when the process runs inside a marked folder'
    } finally {[Environment]::CurrentDirectory=$workingFolder;Remove-Item -LiteralPath $outside -Force -ErrorAction SilentlyContinue}
} finally {
    $key=$hklm.OpenSubKey($markerKey,$true)
    if($key){
        foreach($name in $names){foreach($suffix in '','|protected-at','|identity'){$key.DeleteValue($name+$suffix,$false)}}
        $key.Dispose()
    }
    Remove-RooIndustriesCreatedMachineKeys $created
    $hklm.DeleteSubKeyTree($scratch,$false)
    if(Test-Path -LiteralPath $long){Remove-Item -LiteralPath $long -Recurse -Force}
}
Check (-not (Test-Path -LiteralPath $long)) 'Marker path validation removes its folder'
$left=$hklm.OpenSubKey($markerKey)
Check (-not $left -or -not @($left.GetValueNames()|Where-Object{$names -contains ($_ -replace '\|(protected-at|identity)$','')}).Count) 'Marker path validation removes its own marker values'
if($left){$left.Dispose()}
