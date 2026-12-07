param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot,
 [string]$Scenario,[string]$InstallerPath,[string]$EvidenceName,[switch]$CurrentData)
$ErrorActionPreference='Stop'
$requestedCurrentData=[bool]$CurrentData
. (Get-HarnessToolPath (Join-Path $Source 'tools\validation\Update\Invoke-UpdateScenario.ps1')) -Source (Get-HarnessToolPath $Source) -OutRoot (Get-HarnessToolPath $OutRoot) -Scenario manual-install -EvidenceName $EvidenceName -HelpersOnly
$failure=$null;try{
Assert-HarnessHostLease
if(-not$requestedCurrentData -or $global:RooIndustriesVerificationInvocationContext.protocol -cne 'roo-industries-verification-invocation/v2'){throw 'Background install did not opt into its fresh Update frame.'}
$snapshot=CapturePreservation
Preserved $snapshot
}catch{$failure=$_}
Invoke-HarnessFinish $failure @({param($f) $status=@(Complete-HarnessInvocation $(if($f){'fail'}else{'pass'}) -Cleanup)[-1];if(-not$f){if($status -cne 'pass'){throw 'The harness invocation completed as fail.'};Save 'compat-install.json' @{protocol=$global:RooIndustriesVerificationInvocationContext.protocol;leaseHeld=$true;installerStarted=$false;preservation=$snapshot}}})
