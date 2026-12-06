param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
    throw 'This script protects the app data folder only on disposable GitHub-hosted runners.'
}
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$hostRoot = Join-Path $env:RUNNER_TEMP ('optimizer-host-' + [Guid]::NewGuid().ToString('N'))
& (Join-Path $repoRoot 'backend\scripts\Build-OptimizerHost.ps1') -DotNetPath $DotNetPath -OutputPath $hostRoot
if ($LASTEXITCODE -ne 0) { throw 'The optimizer host build failed.' }
$request = @{ schemaVersion = 1; repoRoot = $repoRoot; confirm = $true } | ConvertTo-Json -Compress
$previous = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try { $reply = (@($request | & $DotNetPath (Join-Path $hostRoot 'Optimizer.Host.dll') 'data-secure' '-' 2>&1) | ForEach-Object { [string]$_ }) -join "`n" }
finally { $ErrorActionPreference = $previous }
$result = try { $reply | ConvertFrom-Json } catch { $null }
if ($null -eq $result -or $result.status -ne 'completed') { throw ('The app data folder could not be protected: ' + $reply) }
Write-Host ('Protected app data folder: ' + $result.data.root)
. (Join-Path $repoRoot 'backend\scripts\BrandCompatibility.Common.ps1')
& icacls.exe $repoRoot /setowner '*S-1-5-32-544' /T /C /Q | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'The checkout owner could not be set to Administrators.' }
$ancestor = $repoRoot
while ($ancestor = Split-Path $ancestor -Parent) {
    & icacls.exe $ancestor /setowner '*S-1-5-32-544' /C /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw ('The owner of ' + $ancestor + ' could not be set to Administrators.') }
    $folder = [IO.DirectoryInfo]::new($ancestor)
    $acl = $folder.GetAccessControl('Access')
    $replace = [int][Security.AccessControl.FileSystemRights]'Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership'
    $replacing = { param($Explicit, $Inherited) @($acl.GetAccessRules($Explicit, $Inherited, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.AccessControlType -eq 'Allow' -and -not $_.PropagationFlags.HasFlag([Security.AccessControl.PropagationFlags]::InheritOnly) -and $_.IdentityReference.Value -notin 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464' -and ([int]$_.FileSystemRights -band ($replace -bor 0x10000000)) }) }
    if ((& $replacing $false $true).Count) { $acl.SetAccessRuleProtection($true, $true); $folder.SetAccessControl($acl); $acl = $folder.GetAccessControl('Access') }
    foreach ($rule in (& $replacing $true $false)) {
        $rights = [int]$rule.FileSystemRights
        [void]$acl.RemoveAccessRuleSpecific($rule)
        if ($rule.InheritanceFlags -ne 'None') { $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($rule.IdentityReference, $rule.FileSystemRights, $rule.InheritanceFlags, 'InheritOnly', 'Allow')) }
        if ($rights -band 0x10000000) { $rights = [int][Security.AccessControl.FileSystemRights]'Modify, Synchronize' }
        if ($rights -band -bnot $replace) { $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($rule.IdentityReference, [Security.AccessControl.FileSystemRights]($rights -band -bnot $replace), 'None', 'None', 'Allow')) }
    }
    $folder.SetAccessControl($acl)
}
if ($problem = Get-RooIndustriesInstallFolderProblem $repoRoot -Protect) { throw ('The checkout could not be protected as setup protects the install folder: ' + $problem) }
Write-Host ('Protected checkout as an install folder: ' + $repoRoot)
