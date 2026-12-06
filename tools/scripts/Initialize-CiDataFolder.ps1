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
while (($ancestor = Split-Path $ancestor -Parent) -and $ancestor -ne [IO.Path]::GetPathRoot($repoRoot)) {
    & icacls.exe $ancestor /setowner '*S-1-5-32-544' /C /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw ('The owner of ' + $ancestor + ' could not be set to Administrators.') }
    $acl = Get-Acl -LiteralPath $ancestor
    $acl.SetAccessRuleProtection($true, $true)
    Set-Acl -LiteralPath $ancestor -AclObject $acl
    $acl = Get-Acl -LiteralPath $ancestor
    foreach ($rule in $acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -ne 'Allow' -or $rule.IdentityReference.Value -in 'S-1-5-32-544', 'S-1-5-18' -or ([int]$rule.PropagationFlags -band 2) -or -not ([int64]$rule.FileSystemRights -band 0x100D0040)) { continue }
        [void]$acl.RemoveAccessRuleSpecific($rule)
        $kept = [int64]$rule.FileSystemRights -band -bnot 0x100D0040
        if ($kept) { $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($rule.IdentityReference, [Security.AccessControl.FileSystemRights]$kept, 'None', 'None', $rule.AccessControlType)) }
        if ([int]$rule.InheritanceFlags) { $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($rule.IdentityReference, $rule.FileSystemRights, $rule.InheritanceFlags, 'InheritOnly', $rule.AccessControlType)) }
    }
    Set-Acl -LiteralPath $ancestor -AclObject $acl
    Write-Host ('Protected checkout parent: ' + $ancestor + ' ' + $acl.Sddl)
}
if ($problem = Get-RooIndustriesInstallFolderProblem $repoRoot -Protect) { throw ('The checkout could not be protected as setup protects the install folder: ' + $problem) }
Write-Host ('Protected checkout as an install folder: ' + $repoRoot)
