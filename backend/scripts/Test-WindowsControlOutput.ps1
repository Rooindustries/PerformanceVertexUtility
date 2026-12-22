$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$source=[IO.File]::ReadAllText((Join-Path $root 'backend/native/Optimizer.Core/WindowsControls.ps1'))
$address=[ordered]@{kind='dns-over-https';target='203.0.113.253';property='configuration'}
$request=@{action='write';address=$address;before=@{address=$address;identity='dns-over-https:203.0.113.253:configuration';binding='dns-over-https:203.0.113.253';value=$null};after=@{template='https://fixture.invalid/dns-query';allowFallback=$false;autoUpgrade=$true}}
$providers=@'
$script:entry=$null
function Get-DnsClientDohServerAddress {if($null -ne $script:entry){$script:entry}}
function Add-DnsClientDohServerAddress {
 param($ServerAddress,$DohTemplate,$AllowFallbackToUdp,$AutoUpgrade)
 $script:entry=[pscustomobject]@{ServerAddress=$ServerAddress;DohTemplate=$DohTemplate;AllowFallbackToUdp=$AllowFallbackToUdp;AutoUpgrade=$AutoUpgrade}
 $script:entry
}
'@
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
trap {
 $said=[RooIndustriesJobChild]::Report()
 if($said){Write-Output ('Child output:'+$said)}
 break
}
function Run-Helper([string]$body,[int]$timeout=15000){
 $file=Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-output-'+[guid]::NewGuid().ToString('N')+'.ps1')
 try{
  [IO.File]::WriteAllText($file,$providers+[Environment]::NewLine+$body,[Text.UTF8Encoding]::new($true))
  Assert-RooIndustriesValidationScript $file
  $start=[Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'))
  $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
  $start.Arguments='-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "& '''+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($file)+'''"'
  $start.EnvironmentVariables['ROO_INDUSTRIES_CONTROL_REQUEST']=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($request|ConvertTo-Json -Depth 10 -Compress)))
  $process=[RooIndustriesJobChild]::Start($start)
  try{$process.Finish($timeout,'Helper fixture');if($process.ExitCode -ne 0){throw ($process.Error+$process.Output)};return $process.Output}finally{$process.Dispose()}
 }finally{[IO.File]::Delete($file)}
}
$fixed=Run-Helper $source
$parsed=$fixed|ConvertFrom-Json
if($null -ne $parsed.error -or $parsed.value.template -cne $request.after.template -or $parsed.value.autoUpgrade -ne $true -or $parsed.value.allowFallback -ne $false){throw ('Setter output changed the reviewed helper result: '+$fixed)}
Write-Host 'PASS native setter output cannot contaminate the structured readback'
$wrong=$source.Replace('$null=Write-Control $request.address $request.after','Write-Control $request.address $request.after')
if($wrong -ceq $source){throw 'Negative control did not modify the output boundary'}
$rejected=$false
$mixed=Run-Helper $wrong
try{$null=$mixed|ConvertFrom-Json}catch{$rejected=$true}
if(-not $rejected){throw 'Negative control accepted mixed formatter output and JSON'}
Write-Host 'PASS the original mixed-output behavior fails the same JSON boundary'
$providers=@'
function Get-DnsClientDohServerAddress {[pscustomobject]@{ServerAddress='203.0.113.253';DohTemplate='https://fixture.invalid/dns-query';AllowFallbackToUdp=$false;AutoUpgrade=$true}}
function Get-NetTeredoConfiguration {param($PolicyStore) [Console]::Out.WriteLine('fixture output from the second read'); [pscustomobject]@{Type='Default'}}
'@
$request=@{action='read-batch';addresses=@([ordered]@{kind='dns-over-https';target='203.0.113.253';property='configuration'},[ordered]@{kind='teredo';target='system';property='type'},[ordered]@{kind='dns-over-https';target='203.0.113.254';property='configuration'})}
$lines=@((Run-Helper $source) -split "`r?`n" | Where-Object { $_ })
$results=@($lines | Where-Object { $_ -match '^ROO_INDUSTRIES_CONTROL \d+ ' })
if($results.Count -ne 3 -or $results[0] -notmatch '^ROO_INDUSTRIES_CONTROL 0 ' -or $results[1] -notmatch '^ROO_INDUSTRIES_CONTROL 1 ' -or $results[2] -notmatch '^ROO_INDUSTRIES_CONTROL 2 '){throw ('Batch results are not framed in request order: '+($lines -join ' | '))}
$first=($results[0] -replace '^ROO_INDUSTRIES_CONTROL 0 ','')|ConvertFrom-Json;$third=($results[2] -replace '^ROO_INDUSTRIES_CONTROL 2 ','')|ConvertFrom-Json
if($first.value.template -cne 'https://fixture.invalid/dns-query' -or $null -ne $third.value -or $third.binding -cne 'dns-over-https:203.0.113.254'){throw ('Batch reads changed the per-address values: '+($results -join ' | '))}
$firstIndex=[array]::IndexOf($lines,$results[0]);$secondIndex=[array]::IndexOf($lines,$results[1])
$stray=@($lines | Where-Object { $_ -notmatch '^ROO_INDUSTRIES_CONTROL \d+ ' })
if($stray.Count -lt 1){throw ('The fixture output line did not reach standard output: '+($lines -join ' | '))}
if(@($stray | Where-Object { [array]::IndexOf($lines,$_) -lt $firstIndex -or [array]::IndexOf($lines,$_) -gt $secondIndex }).Count){throw ('Output from one batch read leaked next to another address: '+($lines -join ' | '))}
Write-Host ('PASS batched reads keep request order and keep each read''s stray output before its own result ('+$stray.Count+' stray lines before the second result)')
function Modules([string]$path){'Import-Module Microsoft.PowerShell.Utility,CimCmdlets; $global:PSModuleAutoLoadingPreference=''None''; $env:PSModulePath='''+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($path)+''''}
$hidden=Modules (Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-no-modules-'+[guid]::NewGuid().ToString('N')))
$guarded=[ordered]@{
 'Windows Firewall'=[ordered]@{kind='firewall-profile';target='Public';property='enabled'}
 'Exploit protection'=[ordered]@{kind='mitigations';target='system';property='policy'}
 'Device power management'=[ordered]@{kind='device-power';target='non-network';property='enabled'}
 'Encrypted DNS'=[ordered]@{kind='dns-over-https';target='203.0.113.253';property='configuration'}
 'Teredo'=[ordered]@{kind='teredo';target='system';property='type'}
 'Memory compression'=[ordered]@{kind='memory';target='system';property='compression'}
 'Reserved storage'=[ordered]@{kind='reserved-storage';target='system';property='enabled'}
 'Windows feature servicing'=[ordered]@{kind='windows-feature';target='Microsoft-Hyper-V-All';property='enabled'}
 'Network adapter configuration'=[ordered]@{kind='network-adapter';target='primary';property='ipv6-binding'}
}
function Unavailable([string]$feature){$feature+' is not available with this Windows version.'}
$providers=$hidden
$request=@{action='read-batch';addresses=@($guarded.Values)}
$missing=@((Run-Helper $source) -split "`r?`n" | Where-Object { $_ -match '^ROO_INDUSTRIES_CONTROL \d+ ' } | ForEach-Object { ($_ -replace '^ROO_INDUSTRIES_CONTROL \d+ ','')|ConvertFrom-Json })
$features=@($guarded.Keys)
$wrong=@(for($index=0;$index -lt $features.Count;$index++){if($missing.Count -le $index -or $missing[$index].error -cne (Unavailable $features[$index])){$features[$index]+': '+$(if($missing.Count -gt $index){[string]$missing[$index].error}else{'no result'})}})
if($missing.Count -ne $features.Count -or $wrong.Count){throw ('A Windows version without a setting''s PowerShell commands must read that row as not available: '+($wrong -join ' | '))}
Write-Host ('PASS Windows versions without a setting''s PowerShell commands read all '+$features.Count+' command-backed kinds as not available')
$setters='Set-NetFirewallProfile','Add-DnsClientDohServerAddress','Set-DnsClientDohServerAddress','Remove-DnsClientDohServerAddress','Set-NetTeredoConfiguration','Enable-MMAgent','Disable-MMAgent','Set-WindowsReservedStorageState','Enable-WindowsOptionalFeature','Disable-WindowsOptionalFeature','Enable-NetAdapterBinding','Disable-NetAdapterBinding','Set-NetAdapterLso','Set-NetAdapterRsc','Set-NetAdapterAdvancedProperty','Set-CimInstance','Invoke-CimMethod'
$providers=$hidden+[Environment]::NewLine+(($setters|ForEach-Object {'function '+$_+' {[Console]::Out.WriteLine(''FIXTURE SETTER RAN'')}'}) -join [Environment]::NewLine)
foreach($feature in $features){
 $address=$guarded[$feature]
 $request=@{action='write';address=$address;before=@{address=$address;identity=$address.kind+':'+$address.target+':'+$address.property;binding=$address.kind+':'+$address.target;value=$null};after=1}
 $output=Run-Helper $source
 if($output -match 'FIXTURE SETTER RAN' -or ($output|ConvertFrom-Json).error -cne (Unavailable $feature)){throw ('An apply or undo without '+$feature+'''s getter must stop as not available before any setter runs: '+$output)}
}
Write-Host ('PASS applies and undos of all '+$features.Count+' command-backed kinds stop as not available before any setter runs')
$folder=Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-launcher-'+[guid]::NewGuid().ToString('N'))
try{
 [IO.Directory]::CreateDirectory($folder)|Out-Null
 foreach($file in 'backend/native/Optimizer.Core/Invoke-RooIndustriesScript.ps1','backend/scripts/FullLanguage.Common.ps1'){Copy-Item -LiteralPath (Join-Path $root $file) -Destination $folder}
 [IO.File]::WriteAllText((Join-Path $folder 'Fixture.psm1'),'function Get-FixtureValue {Write-Warning ''The fixture module warned.'';1}')
 [IO.File]::WriteAllText((Join-Path $folder 'Read.ps1'),'Import-Module (Join-Path $PSScriptRoot ''Fixture.psm1'');[Console]::Out.Write((@{value=Get-FixtureValue}|ConvertTo-Json -Compress))')
 $env:ROO_INDUSTRIES_VALUE_COUNT='1';$env:ROO_INDUSTRIES_VALUE_0=Join-Path $folder 'Read.ps1'
 $output=(& (Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $folder 'Invoke-RooIndustriesScript.ps1')) -join [Environment]::NewLine
 if($output -cne '{"value":1}'){throw ('A Windows warning changed the result the app reads: '+$output)}
}finally{
 $env:ROO_INDUSTRIES_VALUE_COUNT=$null;$env:ROO_INDUSTRIES_VALUE_0=$null
 if([IO.Directory]::Exists($folder)){[IO.Directory]::Delete($folder,$true)}
}
Write-Host 'PASS a warning from a Windows module stays out of the result the app reads'
$defender=[ordered]@{kind='defender';target='system';property='SubmitSamplesConsent'}
$notInstalled='Microsoft Defender Antivirus is not installed.'
$stopped='Microsoft Defender Antivirus is not available with its service stopped. Windows stops it when another antivirus takes over.'
$service=Get-Service -Name WinDefend -ErrorAction SilentlyContinue
$real=if($null -eq $service){$notInstalled}elseif($service.Status -eq 'Stopped'){$stopped}else{[string][int](Get-MpPreference).SubmitSamplesConsent}
function DefenderRead([int]$timeout=60000){$read=(Run-Helper $source $timeout)|ConvertFrom-Json;if($null -ne $read.error){[string]$read.error}else{[string]$read.value}}
$fixture=[IO.Directory]::CreateDirectory((Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-broken-module-'+[guid]::NewGuid().ToString('N')))).FullName
$state=Join-Path $fixture 'defender.json'
try{
 $module=[IO.Directory]::CreateDirectory((Join-Path $fixture 'BrokenDefender')).FullName
 [IO.File]::WriteAllText((Join-Path $module 'BrokenDefender.psd1'),"@{RootModule='BrokenDefender.psm1';ModuleVersion='1.0';FunctionsToExport=@('Get-MpPreference','Set-MpPreference')}")
 [IO.File]::WriteAllText((Join-Path $module 'BrokenDefender.psm1'),"throw 'The Defender provider dependency could not be loaded.'")
 $broken=Modules $fixture
 $request=@{action='read';address=$defender}
 $providers=$hidden;$withoutCommands=DefenderRead
 Assert-RooIndustriesValidationScript (Join-Path $module 'BrokenDefender.psm1')
 $providers=$broken;$withBrokenModule=DefenderRead
 if($withoutCommands -cne $real -or $withBrokenModule -cne $real){throw ('The Defender row must read this PC''s real state ('+$real+') through Windows'' Defender provider when Defender''s PowerShell commands are missing or fail to load: '+$withoutCommands+' | '+$withBrokenModule)}
 Write-Host ('PASS the Defender row reads this PC''s real state ('+$real+') through Windows'' Defender provider when Defender''s PowerShell commands are missing and when their module fails to load')
 $cim=@'
function Get-CimInstance {
 param([string]$Namespace,[string]$ClassName,[string]$Filter)
 $fixture=[IO.File]::ReadAllText($env:ROO_INDUSTRIES_FIXTURE_DEFENDER)|ConvertFrom-Json
 if($ClassName -ceq 'Win32_Service' -and $Filter -ceq "Name='WinDefend'"){if($fixture.service){[pscustomobject]@{Name='WinDefend';State=[string]$fixture.service}};return}
 if($Namespace -cne 'root/Microsoft/Windows/Defender' -or $ClassName -cne 'MSFT_MpPreference'){throw ('Unexpected CIM read: '+$Namespace+' '+$ClassName+' '+$Filter)}
 if($fixture.provider){throw [string]$fixture.provider}
 [pscustomobject]@{SubmitSamplesConsent=[byte]$fixture.consent}
}
function Invoke-CimMethod {
 param([string]$Namespace,[string]$ClassName,[string]$MethodName,[hashtable]$Arguments)
 $fixture=[IO.File]::ReadAllText($env:ROO_INDUSTRIES_FIXTURE_DEFENDER)|ConvertFrom-Json
 $fixture.calls=[string]$fixture.calls+$Namespace+' '+$ClassName+'.'+$MethodName+' '+(@($Arguments.Keys|Sort-Object|ForEach-Object {$_+'='+$Arguments[$_]+':'+$Arguments[$_].GetType().Name}) -join ',')+';'
 if([int]$fixture.result -le 0 -and -not $fixture.stuck){$fixture.consent=[int]$Arguments['SubmitSamplesConsent']}
 [IO.File]::WriteAllText($env:ROO_INDUSTRIES_FIXTURE_DEFENDER,($fixture|ConvertTo-Json -Compress))
 if([int]$fixture.result -lt 0){[pscustomobject]@{PSComputerName=$null}}else{[pscustomobject]@{ReturnValue=[uint32]$fixture.result}}
}
'@
 $env:ROO_INDUSTRIES_FIXTURE_DEFENDER=$state
 function Defender($provider,$service,[int]$consent=1,[int]$result=-1,[bool]$stuck=$false){[IO.File]::WriteAllText($state,([ordered]@{consent=$consent;provider=$provider;service=$service;result=$result;stuck=$stuck;calls=''}|ConvertTo-Json -Compress))}
 function Saved{[IO.File]::ReadAllText($state)|ConvertFrom-Json}
 function Change([int]$before,[int]$after){$script:request=@{action='write';address=$defender;before=@{address=$defender;identity='defender:system:SubmitSamplesConsent';binding='defender:system';value=$before};after=$after};(Run-Helper $source)|ConvertFrom-Json}
 $set='root/Microsoft/Windows/Defender MSFT_MpPreference.Set SubmitSamplesConsent='
 $providers=$hidden+[Environment]::NewLine+$cim
 Defender $null 'Running' 1
 $applied=Change 1 2;$afterApply=Saved
 $providers=$broken+[Environment]::NewLine+$cim
 $undone=Change 2 1;$afterUndo=Saved
 if($null -ne $applied.error -or $applied.value -ne 2 -or $afterApply.consent -ne 2 -or $afterApply.calls -cne ($set+'2:Byte;') -or $null -ne $undone.error -or $undone.value -ne 1 -or $afterUndo.consent -ne 1 -or $afterUndo.calls -cne ($set+'2:Byte;'+$set+'1:Byte;')){throw ('Without Defender''s PowerShell commands, the Defender row must apply and undo through MSFT_MpPreference.Set and read back the result: '+($applied|ConvertTo-Json -Compress)+' '+($afterApply|ConvertTo-Json -Compress)+' | '+($undone|ConvertTo-Json -Compress)+' '+($afterUndo|ConvertTo-Json -Compress))}
 Write-Host 'PASS without Defender''s PowerShell commands the Defender row applies and undoes through MSFT_MpPreference.Set, one byte value each, and reads back the result'
 Defender $null 'Running' 1 2
 $refused=Change 1 2;$afterRefusal=Saved
 if([string]$refused.error -notlike '*Microsoft Defender Antivirus refused the change*' -or $afterRefusal.consent -ne 1 -or $afterRefusal.calls -cne ($set+'2:Byte;')){throw ('A Defender change the provider refuses must fail with its result: '+($refused|ConvertTo-Json -Compress)+' '+($afterRefusal|ConvertTo-Json -Compress))}
 Write-Host 'PASS a Defender change the provider refuses fails with its result'
 Defender $null 'Running' 1 -1 $true
 $kept=Change 1 2;$afterKept=Saved
 if([string]$kept.error -notlike '*Microsoft Defender Antivirus kept its previous sample-submission choice*' -or $afterKept.consent -ne 1){throw ('A Defender change Windows does not take must fail instead of reporting success: '+($kept|ConvertTo-Json -Compress)+' '+($afterKept|ConvertTo-Json -Compress))}
 Write-Host 'PASS a Defender change Windows does not take fails instead of reporting success'
 $providers=$hidden+[Environment]::NewLine+$cim
 $lacking=@(
  @{name='Defender removed';provider='Invalid namespace';service=$null;expected=$notInstalled},
  @{name='Defender service stopped';provider='Operation failed with the following error: 0x800106ba';service='Stopped';expected=$stopped},
  @{name='Defender running with a failing provider';provider='The Defender provider failed: 0x80004005';service='Running';expected='The Defender provider failed: 0x80004005'}
 )
 foreach($case in $lacking){
  Defender $case.provider $case.service 1
  $request=@{action='read';address=$defender};$read=DefenderRead
  $write=Change 1 2;$after=Saved
  if($read -cne $case.expected -or [string]$write.error -cne $case.expected -or $after.calls -or $after.consent -ne 1){throw ($case.name+' must read and stop every change with "'+$case.expected+'" before any Defender write: '+$read+' | '+($write|ConvertTo-Json -Compress)+' | '+($after|ConvertTo-Json -Compress))}
 }
 Write-Host 'PASS a PC whose Defender is removed reads not installed, a stopped Defender service reads not available, a running Defender whose provider fails keeps its own error, and none of them reaches a Defender write'
}finally{$env:ROO_INDUSTRIES_FIXTURE_DEFENDER=$null;[IO.Directory]::Delete($fixture,$true)}
$getters=@{'firewall-profile'='Get-NetFirewallProfile';'mitigations'='Get-ProcessMitigation';'device-power'='Get-PnpDevice';'dns-over-https'='Get-DnsClientDohServerAddress';'teredo'='Get-NetTeredoConfiguration';'memory'='Get-MMAgent';'reserved-storage'='Get-WindowsReservedStorageState';'network-adapter'='Get-NetAdapter'}
$providers=''
$local=@($guarded.Values|Where-Object { $_.kind -ne 'windows-feature' })
$request=@{action='read-batch';addresses=$local}
$reads=@((Run-Helper $source 120000) -split "`r?`n" | Where-Object { $_ -match '^ROO_INDUSTRIES_CONTROL \d+ ' } | ForEach-Object { ($_ -replace '^ROO_INDUSTRIES_CONTROL \d+ ','')|ConvertFrom-Json })
if($reads.Count -ne $local.Count){throw ('Every read-only check on this PC must return a result: '+$reads.Count+' of '+$local.Count)}
$wrong=@(for($index=0;$index -lt $local.Count;$index++){
 $kind=$local[$index].kind;$read=$reads[$index]
 Write-Host ('  '+$kind+': '+$(if($null -ne $read.error){'error '+$read.error}else{'read'}))
 if((Get-Command $getters[$kind] -ErrorAction SilentlyContinue) -and [string]$read.error -like '* is not available with this Windows version.'){$kind}
})
if($wrong.Count){throw ('A PC that has a setting''s PowerShell commands must not read it as not available: '+($wrong -join ', '))}
Write-Host ('PASS this PC reads every command-backed kind whose commands it has, without calling it not available ('+$local.Count+' read-only reads)')
$power=[ordered]@{kind='device-power';target='non-network';property='enabled'}
$pnp='function Get-PnpDevice {@(''D1'',''D2'')|ForEach-Object {[pscustomobject]@{InstanceId="USB\$_";ClassGuid=''{fixture}''}}}'
$setter='function Set-CimInstance {param($InputObject,$Property) $InputObject.Enable=$Property.Enable}'
$cim='$script:reads=0;$script:units=@(''D1'',''D2'')|ForEach-Object {[pscustomobject]@{InstanceName="USB\$($_)_0";Enable=$true}}'
$counted='function Get-CimInstance {param($Namespace,$ClassName) $script:reads++;if($script:reads -gt $script:last){throw ''late read''};$script:units}'
function PowerFixture([int]$last){$pnp,$setter,$cim,('$script:last='+$last),$counted -join [Environment]::NewLine}
$before=[ordered]@{'USB\D1_0'=$true;'USB\D2_0'=$true}
$powerBefore=@{address=$power;identity='device-power:non-network:enabled';binding='device-power:non-network:USB\D1_0|USB\D2_0'}
$request=@{action='write';address=$power;before=$powerBefore+@{value=$before};after=@{'USB\D1_0'=$false}}
$providers=PowerFixture 9
$subset=(Run-Helper $source)|ConvertFrom-Json
if($null -ne $subset.error -or $subset.value.'USB\D1_0' -ne $false -or $subset.value.'USB\D2_0' -ne $true){
 throw ('A one-device write must change only that device: '+($subset|ConvertTo-Json -Compress -Depth 5))
}
Write-Host 'PASS a one-device power write changes that device and leaves the others'
$providers=PowerFixture 2
$late=(Run-Helper $source)|ConvertFrom-Json
if([string]$late.error -cne 'late read' -or $late.unwritten){throw ('A failure after the setter must not say nothing was written: '+($late|ConvertTo-Json -Compress))}
$request.before=$powerBefore+@{value=[ordered]@{'USB\D1_0'=$false;'USB\D2_0'=$true}}
$providers=PowerFixture 9
$early=(Run-Helper $source)|ConvertFrom-Json
if($early.unwritten -ne $true){throw ('A refusal before the setter must say nothing was written: '+($early|ConvertTo-Json -Compress))}
$request.before=$powerBefore+@{value=$before}
$providers=$pnp,'function Set-CimInstance {param($InputObject,$Property) $InputObject.Enable=$Property.Enable;throw ''setter failed after the change''}',
 $cim,'$script:last=9',$counted -join [Environment]::NewLine
$inside=(Run-Helper $source)|ConvertFrom-Json
if([string]$inside.error -cne 'setter failed after the change' -or $inside.unwritten){
 throw ('A failure inside the setter must not say nothing was written: '+($inside|ConvertTo-Json -Compress))
}
Write-Host 'PASS the helper says nothing was written only when it stopped before the setter'
$request=@{action='read';address=$power}
$providers=$pnp,'function Get-CimInstance {param($Namespace,$ClassName) @()}' -join [Environment]::NewLine
$none=(Run-Helper $source)|ConvertFrom-Json
if($none.resourceChanged -ne $true){throw ('No power devices must read as gone, not as an ordinary failure: '+($none|ConvertTo-Json -Compress))}
Write-Host 'PASS a PC with no power-managed devices left reads the devices as gone'
$guids='11111111-1111-1111-1111-111111111111','22222222-2222-2222-2222-222222222222'
$captured=[ordered]@{kind='network-adapter';target=('interfaces:'+($guids -join ';'));property='ipv6-binding'}
$adapter='[pscustomobject]@{InterfaceGuid=''{'+$guids[0]+'}'';Name=''Fixture'';PnPDeviceID=''PCI\F1'';DriverVersion=''1'''
$adapter+=';InterfaceDescription=''Fixture adapter'';Status=''Up'';InterfaceIndex=5;Hidden=$false}'
$providers='function Get-NetAdapter {param([switch]$IncludeHidden) '+$adapter+'}',
 'function Get-NetAdapterBinding {param($Name,$ComponentID) [pscustomobject]@{Enabled=$true}}' -join [Environment]::NewLine
$request=@{action='read';address=$captured}
$part=(Run-Helper $source)|ConvertFrom-Json
$keys=@($part.value.PSObject.Properties.Name)
if($null -ne $part.error -or $part.address.target -cne $captured.target -or $keys.Count -ne 1 -or $keys[0] -notlike "*$($guids[0])*"){
 throw ('A captured adapter that is gone must leave the others readable under the same identity: '+($part|ConvertTo-Json -Compress))
}
Write-Host 'PASS a captured adapter that is gone leaves the others readable under the same identity'
