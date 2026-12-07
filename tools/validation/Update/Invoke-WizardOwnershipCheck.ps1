param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot,[Parameter(Mandatory)][string]$Installer,[Parameter(Mandatory)][string]$ReleasePath,[Parameter(Mandatory)][string]$FrameId)
$ErrorActionPreference='Stop'
. (Get-HarnessToolPath (Join-Path $Source 'tools\validation\Update\Invoke-ShippedScenario.ps1')) -Source (Get-HarnessToolPath $Source) -OutRoot (Get-HarnessToolPath $OutRoot) -Part p2 -ReleasePath $ReleasePath -FrameId $FrameId -HarnessOnly
try{
 Wizard $Installer 'ownership' $release.payload.version
 $script:receiptStatus='pass'
}catch{
 $caught=$_;$script:receiptStatus='fail';try{Save 'failure.json' @{error=$_.Exception.Message;stack=$_.ScriptStackTrace;position=$_.InvocationInfo.PositionMessage;owned=@($script:ownedHandles.Values|ForEach-Object {@{identity=$_.Identity;hasProcess=[bool]$_.process;hasHandle=[bool]$_.handle;fields=@($_.PSObject.Properties.Name)}})}}catch{$script:cleanupErrors.Add($_.Exception.Message)}
 throw $caught
}finally{
 $late=$null;foreach($entry in @($script:extraProcesses)+@($script:setupReceipts)){try{Stop-HarnessProcess $entry}catch{$script:cleanupErrors.Add($_.Exception.Message);if($script:receiptStatus -eq 'pass'){$late=$_};$script:receiptStatus='fail'}}
 try{$script:receiptStatus=Complete-HarnessInvocation $script:receiptStatus -Cleanup}catch{if($script:receiptStatus -eq 'pass'){$late=$_};$script:receiptStatus='fail'}
 Receipt;if($late){throw $late}
}
