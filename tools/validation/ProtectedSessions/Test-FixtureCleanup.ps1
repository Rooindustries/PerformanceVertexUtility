param([Parameter(Mandatory=$true)][string]$Frame,[Parameter(Mandatory=$true)][string]$Repo,[Parameter(Mandatory=$true)][string]$Dotnet,[Parameter(Mandatory)][string]$ExpectedMachine,[Parameter(Mandatory)][string]$ExpectedUserSid)
$ErrorActionPreference='Stop'
$i=[Security.Principal.WindowsIdentity]::GetCurrent()
if($env:COMPUTERNAME -ine $ExpectedMachine -or $i.User.Value -cne $ExpectedUserSid -or -not[Security.Principal.WindowsPrincipal]::new($i).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Native target identity differs'}
if($Frame -notmatch '^C:\\RooBuild\\roo-industries-fixture-cleanup-[a-f0-9]{32}$'){throw 'Fresh fixture frame required'}
$project=Join-Path $Repo 'tools\validation\ProtectedSessions\ProtectedSessions.csproj'
$out=Join-Path $Frame 'bin'
& $Dotnet build $project -c Release -o $out --nologo -p:GovernorTestHooks=true *> (Join-Path $Frame 'build.log')
if($LASTEXITCODE -ne 0){throw 'Fixture build failed; inspect build.log'}
Get-ChildItem $out -File|Get-FileHash -Algorithm SHA256|Select-Object Path,Hash|ConvertTo-Json|Set-Content (Join-Path $Frame 'binary-hashes.json')
. (Join-Path $Repo 'tools\validation\Shared\RegistryRedirect.ps1')
$machineKeys=Get-RooIndustriesMachineKeySnapshot
$redirect=New-RooIndustriesRegistryRedirect 'Cleanup'
try {
    $sibling=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($redirect.Key,$true);try {$sibling.SetValue('C:\ROO-INDUSTRIES-SIBLING','S-1-5-18')} finally {$sibling.Dispose()}
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$redirect.Key
    & $Dotnet (Join-Path $out 'RooIndustriesLaunchPolicyProbe.dll') --fixture-cleanup-checks $Frame *> (Join-Path $Frame 'checks.log')
    $code=$LASTEXITCODE
    if($code -ne 0){Get-Content (Join-Path $Frame 'checks.log');throw ('Fixture cleanup E2E failed '+$code)}
    $left=@(Get-CimInstance Win32_Process|Where-Object {$_.CommandLine -and $_.CommandLine.IndexOf($Frame,[StringComparison]::OrdinalIgnoreCase) -ge 0}|Select-Object ProcessId,CreationDate,ExecutablePath,CommandLine)
    ConvertTo-Json -InputObject $left -Depth 6|Set-Content (Join-Path $Frame 'process-leftovers.json')
    if($left.Count -ne 0){throw 'Fixture processes remain; exact receipts retained'}
    Get-Content (Join-Path $Frame 'checks.log')
    Get-Content (Join-Path $Frame 'cleanup-result.json')
} finally {
    Remove-Item Env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT -ErrorAction SilentlyContinue
    Remove-RooIndustriesRegistryRedirect $redirect
}
if((Get-RooIndustriesMachineKeySnapshot) -cne $machineKeys){throw 'Fixture cleanup checks changed the real GovernorRoots or SuspendedForMove keys'}
