param([string]$DotNetPath='', [switch]$HardwareGpu, [switch]$RetainedGpu, [switch]$HighIo, [ValidateRange(0,300)][int]$InspectSeconds=0, [switch]$StartFileSharing)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$createdGovernorRoots=@(Get-RooIndustriesGovernorRootsCreatedLevels)
$governorRootsFailure=$null
$governorRootsCleanupProblems=0
try {
$root=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
if(-not $DotNetPath){$candidate=Join-Path $env:USERPROFILE '.dotnet\dotnet.exe';$DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}}
. (Join-Path $root 'tools\validation\Shared\RegistryRedirect.ps1')
$hostOut=Join-Path $root 'backend\bin\optimizer'
$bin=Join-Path $root 'tools\validation\ProtectedSessions\bin\publish'
$savedHooks=$env:GovernorTestHooks
$env:GovernorTestHooks='true'
try{
 & (Join-Path $PSScriptRoot 'Build-OptimizerHost.ps1') -DotNetPath $DotNetPath -OutputPath $hostOut
 if($LASTEXITCODE -ne 0){throw 'Native session package build failed'}
 & $DotNetPath publish (Join-Path $root 'tools\validation\ProtectedSessions\ProtectedSessions.csproj') -c Release -o $bin -p:UseSharedCompilation=false
 if($LASTEXITCODE -ne 0){throw 'Protected-session validation build failed'}
}finally{$env:GovernorTestHooks=$savedHooks}
$arguments=@((Join-Path $bin 'RooIndustriesLaunchPolicyProbe.dll'),$root,$DotNetPath)
if($HighIo -and $RetainedGpu){$arguments+='--retained-gpu-high-io'}elseif($HighIo){$arguments+=@('--high-io',[string]$InspectSeconds)}elseif($RetainedGpu){$arguments+='--retained-gpu'}elseif($HardwareGpu){$arguments+='--hardware-gpu'}
# The mapped-drive checks need file sharing (the Server service). -StartFileSharing turns it on for this run only and puts back its exact start type and state.
$server=$null
if($StartFileSharing){
 $key='HKLM:\SYSTEM\CurrentControlSet\Services\LanmanServer'
 $config=Get-ItemProperty -LiteralPath $key
 $server=[pscustomobject]@{Start=[int]$config.Start;Delayed=[int]$(if($null -ne $config.DelayedAutostart){$config.DelayedAutostart}else{0});Running=(Get-Service LanmanServer).Status -eq 'Running'}
 $startNames=@{2='auto';3='demand';4='disabled'}
 if(-not $startNames.ContainsKey($server.Start)){throw ('File sharing has a start type this test does not restore ('+$server.Start+').')}
}
$machineKeys=Get-RooIndustriesMachineKeySnapshot
$redirect=New-RooIndustriesRegistryRedirect 'Session'
try{
 foreach($folder in @($hostOut,(Join-Path $hostOut 'session'),$bin)){Add-RooIndustriesRegistryRedirectFile $redirect $folder}
 if($server -and -not $server.Running){
  if($server.Start -eq 4){& sc.exe config LanmanServer start= demand|Out-Null;if($LASTEXITCODE -ne 0){throw 'File sharing could not be allowed to start.'}}
  Start-Service LanmanServer
 }
 & $DotNetPath @arguments
 if($LASTEXITCODE -ne 0){throw 'Protected-session validation failed'}
}finally{
 try{
  if($server){
   $type=if($server.Start -eq 2 -and $server.Delayed -eq 1){'delayed-auto'}else{$startNames[$server.Start]}
   & sc.exe config LanmanServer start= $type|Out-Null
   if(-not $server.Running -and (Get-Service LanmanServer).Status -ne 'Stopped'){Stop-Service LanmanServer -Force}
   $after=Get-ItemProperty -LiteralPath $key
   $afterDelayed=[int]$(if($null -ne $after.DelayedAutostart){$after.DelayedAutostart}else{0})
   if([int]$after.Start -ne $server.Start -or ($server.Start -eq 2 -and $afterDelayed -ne $server.Delayed) -or ((Get-Service LanmanServer).Status -eq 'Running') -ne $server.Running){throw 'File sharing was not put back to its start type and state.'}
   Write-Host ('File sharing put back: start type '+$type+', '+$(if($server.Running){'running'}else{'stopped'}))
  }
 }finally{
  Remove-RooIndustriesRegistryRedirect $redirect
  $keyRows=@(Compare-RooIndustriesMachineKeySnapshot $machineKeys (Get-RooIndustriesMachineKeySnapshot))
  if($keyRows.Count){throw ('The protected-session checks changed the real GovernorRoots or SuspendedForMove keys: '+($keyRows -join '; '))}
 }
}
} catch {$governorRootsFailure=$_} finally {
    $governorRootsCleanupProblems=Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if($governorRootsCleanupProblems -gt 0){Write-Output ('FAIL GovernorRoots cleanup count='+$governorRootsCleanupProblems);if(-not $governorRootsFailure){throw 'GovernorRoots created-level cleanup failed.'}}
}
if($governorRootsFailure){throw $governorRootsFailure}
