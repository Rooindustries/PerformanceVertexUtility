param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$faults=@{
    'setup-skips-hardening'=@('tools\release\RooIndustries.OptimizationSuite.iss',' -Protect}catch','}catch')
    'scan-skipped'=@('backend\scripts\BrandCompatibility.Common.ps1','    $pending.Push([IO.DirectoryInfo]::new($Folder))','')
    'state-root-skips-decider'=@('backend\scripts\ProcessProfile.Common.ps1','    Assert-RooIndustriesInstallFolder $root $state','')
    'setup-folder-skips-decider'=@('backend\scripts\Invoke-GovernorSetup.ps1','    Assert-RooIndustriesInstallFolder $appRootPath (Split-Path $given -Parent)','')
    'claims-skip-decider'=@('backend\native\Optimizer.Core\GovernorClaims.cs','            if (PolicyRootSecurity.InstallFolderProblem(repoRoot, state) is { } problem)','            if (false && PolicyRootSecurity.InstallFolderProblem(repoRoot, state) is { } problem)')
}
$file,$find,$replace=$faults[$Fault]
$text=[IO.File]::ReadAllText((Resolve-Path $file))
if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply')}
[IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
Write-Host ('Applied fault '+$Fault)
