param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot,[Parameter(Mandatory)][string]$Installer,[Parameter(Mandatory)][string]$ReleasePath,[Parameter(Mandatory)][string]$FrameId)
$ErrorActionPreference='Stop'
. (Get-HarnessToolPath (Join-Path $Source 'tools\validation\Update\Invoke-ShippedScenario.ps1')) -Source (Get-HarnessToolPath $Source) -OutRoot (Get-HarnessToolPath $OutRoot) -Part p2 -ReleasePath $ReleasePath -FrameId $FrameId -HarnessOnly
$caught=$null
try{
 Wizard $Installer 'ownership' $release.payload.version
 $script:receiptStatus='pass'
}catch{
 $caught=$_;$script:receiptStatus='fail';try{Save 'failure.json' @{error=$_.Exception.Message;stack=$_.ScriptStackTrace;position=$_.InvocationInfo.PositionMessage;owned=@($script:ownedHandles.Values|ForEach-Object {@{identity=$_.Identity;hasProcess=[bool]$_.process;hasHandle=[bool]$_.handle;fields=@($_.PSObject.Properties.Name)}})}}catch{$script:cleanupErrors.Add($_.Exception.Message)}
 throw $caught
}finally{
 foreach($entry in @($script:extraProcesses)+@($script:setupReceipts)){try{Stop-HarnessProcess $entry}catch{$script:cleanupErrors.Add($_.Exception.Message);$script:receiptStatus='fail'}}
 try{$script:receiptStatus=Complete-HarnessInvocation $script:receiptStatus -Cleanup}catch{$script:cleanupErrors.Add($_.Exception.Message);$script:receiptStatus='fail'}
 Invoke-HarnessFinish $caught @({Receipt},{if($script:cleanupErrors.Count){throw ('Cleanup failed: '+($script:cleanupErrors -join '; '))}})
}
