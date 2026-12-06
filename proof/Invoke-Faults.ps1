param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$faults=@{
    'clm-refuses'=@('backend\scripts\BrandCompatibility.Common.ps1','if($code -eq 0){return ''''}','if($false){return ''''}')
    'clm-allows'=@('backend\scripts\BrandCompatibility.Common.ps1','if($code -eq 0){return ''''}','return ''''')
    'explicit-entry-read'=@('backend\native\Optimizer.Core\PolicyRootSecurity.cs','descriptor = new RawSecurityDescriptor(own, 0).ControlFlags.HasFlag(ControlFlags.DiscretionaryAclAutoInherited) ? own : NativeFiles.AutoInherited(descriptor, own, info.IsDirectory);','descriptor = own;')
    'old-host-run'=@('backend\scripts\Invoke-GovernorSetup.ps1','$runHost=Join-Path $HostRoot ''backend\bin\optimizer\Optimizer.Host.exe''','$runHost=$hostExe')
    'ancestor-skipped'=@('backend\native\Optimizer.Core\PolicyRootSecurity.cs','if (AncestorProblem(security, path) is { } problem) return problem;','_ = AncestorProblem(security, path);')
    'path-re-resolved'=@('tools\release\RooIndustries.OptimizationSuite.iss','while Result and (ExtractFileDir(Path) <> Path) do','while False do')
    'relaunch-default'=@('tools\release\RooIndustries.OptimizationSuite.iss','  WaitForUpdateApp;','  WaitForUpdateApp; InstallFolderTrusted := True;')
    'state-reader-skips'=@('backend\scripts\ProcessProfile.Common.ps1','{ Assert-RooIndustriesInstallFolder $root $state }','{ }')
    'uninstall-setup-first'=@('tools\release\RooIndustries.OptimizationSuite.iss','if not (PinInstallFolder and CheckInstallFolder(ExpandConstant(''{app}\backend\bin\optimizer\Optimizer.Host.exe''), False, Problem)) then','if False then')
    'deny-accepted'=@('backend\native\Optimizer.Core\PolicyRootSecurity.cs','if (rule.AccessControlType == AccessControlType.Deny || !top && !rule.IsInherited) return','if (rule.AccessControlType == AccessControlType.Deny) continue; if (!top && !rule.IsInherited) return')
    'failed-lookup-as-absent'=@('backend\native\Optimizer.Core\PolicyRootSecurity.cs','catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return path + " could not be checked (" + error.Message + ")"; }','catch (UnauthorizedAccessException) { return null; } catch (IOException error) { return path + " could not be checked (" + error.Message + ")"; }')
    'cleanup'=@('backend\scripts\Test-InstallFolderRights.ps1','$uninstaller=Join-Path $App ''unins000.exe''','throw (''uninstall fault for ''+$App)')
}
$file,$find,$replace=$faults[$Fault]
$text=[IO.File]::ReadAllText((Resolve-Path $file))
if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply')}
[IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
Write-Host ('Applied fault '+$Fault)
