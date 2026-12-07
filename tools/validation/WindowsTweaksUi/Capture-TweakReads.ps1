param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot,[Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,30}$')][string]$Label,[int]$SettleSeconds=900)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Join-Path $Source 'tools\validation\Update\Harness.Common.ps1')
$nonce=Initialize-HarnessInvocation ('tweak-reads-'+$Label) $OutRoot
Assert-HarnessHostLease
Ensure-HarnessOutputDirectory $OutRoot
$directory=New-HarnessEvidenceDirectory $OutRoot ('tweak-reads-'+$Label)
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing
$A=[Windows.Automation.AutomationElement];$TS=[Windows.Automation.TreeScope];$CT=[Windows.Automation.ControlType]
function WaitFor([scriptblock]$Probe,[double]$Limit,[string]$What){$deadline=[DateTime]::UtcNow.AddSeconds($Limit);while([DateTime]::UtcNow -lt $deadline){try{$value=& $Probe}catch{$value=$null};if($value){return $value};Start-Sleep -Milliseconds 200};throw ('Timed out waiting for '+$What)}
function ById($Root,[string]$Id){$Root.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,$Id))}
function OfType($Root,$Type){@($Root.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$Type)))}
function Shot($Window,[string]$Path){
 $r=$Window.Current.BoundingRectangle
 $bitmap=[Drawing.Bitmap]::new([int]$r.Width,[int]$r.Height);$graphics=[Drawing.Graphics]::FromImage($bitmap)
 try{$graphics.CopyFromScreen([int]$r.X,[int]$r.Y,0,0,$bitmap.Size);$bitmap.Save($Path,[Drawing.Imaging.ImageFormat]::Png)}finally{$graphics.Dispose();$bitmap.Dispose()}
}
function Visible($List){
 foreach($item in OfType $List $CT::ListItem){
  $details=@(OfType $item $CT::Button|Where-Object {$_.Current.AutomationId -like '*.details'})
  $texts=@(OfType $item $CT::Text|ForEach-Object {$_.Current.Name})
  $current=@($texts|Where-Object {$_ -like '*: current value *'})
  if(-not$details.Count -or -not$current.Count){continue}
  [pscustomobject]@{id=$details[0].Current.AutomationId -replace '\.details$','';current=$current[0].Substring($current[0].IndexOf(': current value ')+16);texts=$texts}
 }
}
$dotnet=@((Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet\dotnet.exe'),(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'),(Join-Path $env:ProgramFiles 'dotnet\dotnet.exe')|Where-Object {Test-Path -LiteralPath $_ -PathType Leaf}|Where-Object {@(& $_ --list-sdks 2>$null).Count}|Select-Object -First 1)
if(-not$dotnet){throw 'No .NET SDK was found for the test build.'}
$dotnet=$dotnet[0]
$refusals=@('Reparse, encrypted, compressed, sparse or offline files require a separate recovery contract.')
$reasons=@(
 "This Windows edition or version doesn't use this setting. You can keep a saved choice for a matching installation."
 'This Windows or app version does not use this setting. You can keep a saved choice for a matching installation.'
 'Office was not detected. You can save this choice before installing it.'
 'This Windows service is not installed.'
 'This Windows task is not installed.'
 "Windows links this file to other copies, so its permissions can't be changed safely here."
 'The current adapter does not expose this option. You can save a choice for a compatible adapter.'
 'No devices expose this setting.'
 'This legacy Edge setting is not available with Chromium Edge installed.'
 'Microsoft Defender Antivirus is not available with its service stopped. Windows stops it when another antivirus takes over.'
)
$fragments=@(' is not installed on this PC.','This is a Windows driver. It cannot be started or stopped while Windows is running: ',"Windows doesn't let administrators change the ",' of this service: ',' is not available with this Windows version.')
$features=([Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'backend\native\Optimizer.Core\WindowsControls.ps1'),[ref]$null,[ref]$null).Find({param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$script:Commands'},$true)).Right.Expression.SafeGetValue()
$files=@{};foreach($match in [regex]::Matches([IO.File]::ReadAllText((Join-Path $Source 'backend\native\Optimizer.Core\FileAccessControl.cs')),'"([a-z-]+)" => Path\.Combine\([^;]+?, @?"([^"]+)"\),')){$files[$match.Groups[1].Value]=[regex]::Match($match.Groups[2].Value,'[^\\]+$').Value}
$stated=@{}
foreach($setting in ([IO.File]::ReadAllText((Join-Path $Source 'backend\catalogs\windows-tweaks.json'))|ConvertFrom-Json).settings){
 $stated[$setting.id]=@(foreach($address in @($setting.options|ForEach-Object {$_.controls}|ForEach-Object {$_.address}|Where-Object {$_})){
  if($address.kind -ceq 'service' -and $address.property -ceq 'running'){'This is a Windows driver. It cannot be started or stopped while Windows is running: '+$address.target}
  elseif($address.kind -ceq 'service'){"Windows doesn't let administrators change the "+$address.property.Replace('-',' ')+' of this service: '+$address.target}
  if($address.kind -ceq 'file-acl' -and $files.ContainsKey([string]$address.target)){$files[[string]$address.target]+' is not installed on this PC.'}
  if($features.ContainsKey([string]$address.kind)){@($features[[string]$address.kind])[0]+' is not available with this Windows version.'}
 })
}
$helperFailures=@('BytePositionInLine','Windows control helper exited','Windows control helper timed out','Windows control response was empty','Could not start the Windows control helper')
$evidence=[ordered]@{label=$Label;expected=$null;rows=[ordered]@{};failures=[Collections.Generic.List[string]]::new()}
$app=$null;$appPid=$null;$appBorn=$null;$defender=$null;$watch=@()
function Helpers{
 $starts=@($watch[0]|ForEach-Object {Get-Event -SourceIdentifier $_ -ErrorAction SilentlyContinue}|ForEach-Object {$_.SourceEventArgs.NewEvent}|Sort-Object TIME_CREATED)
 $stops=@($watch[1]|ForEach-Object {Get-Event -SourceIdentifier $_ -ErrorAction SilentlyContinue}|ForEach-Object {$_.SourceEventArgs.NewEvent})
 $tree=[Collections.Generic.HashSet[string]]::new()
 $ended=@($stops|Where-Object {$_.ProcessID -eq $appPid}|ForEach-Object {[uint64]$_.TIME_CREATED})
 foreach($root in @($starts|Where-Object {$_.ProcessID -eq $appPid})){
  $at=[uint64]$root.TIME_CREATED
  if(@($ended|Where-Object {($_ -ge $at -and $_ -le $appBorn) -or ($_ -gt $appBorn -and $_ -le $at)}).Count){continue}
  [void]$tree.Add([string]$root.ProcessID+':'+$root.TIME_CREATED)
 }
 foreach($start in $starts){
  $parent=@($starts|Where-Object {$_.ProcessID -eq $start.ParentProcessID -and $_.TIME_CREATED -le $start.TIME_CREATED}|Select-Object -Last 1)
  if(-not$parent.Count -or -not$tree.Contains([string]$parent[0].ProcessID+':'+$parent[0].TIME_CREATED)){continue}
  [void]$tree.Add([string]$start.ProcessID+':'+$start.TIME_CREATED)
  if($start.ProcessName -ine 'powershell.exe'){continue}
  $next=@($starts|Where-Object {$_.ProcessID -eq $start.ProcessID -and $_.TIME_CREATED -gt $start.TIME_CREATED}|Select-Object -First 1)
  $stop=@($stops|Where-Object {$_.ProcessID -eq $start.ProcessID -and $_.TIME_CREATED -ge $start.TIME_CREATED -and (-not$next.Count -or $_.TIME_CREATED -lt $next[0].TIME_CREATED)}|Sort-Object TIME_CREATED|Select-Object -First 1)
  [pscustomobject]@{pid=[int]$start.ProcessID;parent=[int]$start.ParentProcessID;started=[uint64]$start.TIME_CREATED;exit=$(if($stop.Count){[int64]$stop[0].ExitStatus})}
 }
}
try{
 foreach($text in $refusals){if(-not(Select-String -Path (Join-Path $Source 'backend\native\Optimizer.Core\*.cs') -SimpleMatch -CaseSensitive -Pattern $text -Quiet)){throw ('The product no longer states this refusal: '+$text)}}
 foreach($text in @($reasons)+$fragments){if(-not(Select-String -Path (Join-Path $Source 'backend\native\Optimizer.Core\*.cs'),(Join-Path $Source 'backend\native\Optimizer.Core\*.ps1'),(Join-Path $Source 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\ViewModels\WindowsTweaksViewModel.cs') -SimpleMatch -CaseSensitive -Pattern $text -Quiet)){throw ('The product no longer states this reason: '+$text)}}
 if(@(Get-Process -Name 'RooIndustries.OptimizationSuite.App' -ErrorAction SilentlyContinue).Count){throw 'The Suite is already open; this capture does not take over another window.'}
 Initialize-HarnessBuildFolders $Source
 Ensure-HarnessOutputDirectory (Join-Path $Source 'backend\bin')
 $env:MSBUILDDISABLENODEREUSE='1';$env:DOTNET_CLI_USE_MSBUILD_SERVER='0';$env:DOTNET_CLI_TELEMETRY_OPTOUT='1'
 $build=Join-Path $directory 'build.log'
 & $dotnet publish (Join-Path $Source 'backend\native\Optimizer.Host\Optimizer.Host.csproj') --configuration Debug --self-contained false -o (Join-Path $Source 'backend\bin\optimizer') --disable-build-servers -p:RooIndustriesTestHooks=true -p:UseSharedCompilation=false *> $build
 if($LASTEXITCODE -ne 0){throw 'The helper test build failed; see build.log.'}
 $project=Join-Path $Source 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\RooIndustries.OptimizationSuite.App.csproj'
 & $dotnet build $project --configuration Debug -p:Platform=x64 -p:WindowsAppSDKSelfContained=true --disable-build-servers -p:RooIndustriesTestHooks=true -p:UseSharedCompilation=false *>> $build
 if($LASTEXITCODE -ne 0){throw 'The app test build failed; see build.log.'}
 $exe=@(Get-ChildItem -LiteralPath (Join-Path $Source 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\bin\x64\Debug') -Recurse -Filter 'RooIndustries.OptimizationSuite.App.exe'|Sort-Object LastWriteTimeUtc -Descending)
 if(-not$exe.Count){throw 'The app test build produced no executable.'}
 $defender=Get-HarnessDefender
 if(-not($defender.realTime -and $defender.behavior)){throw 'Defender real-time and behavior monitoring must be on for this check.'}
 foreach($class in 'Win32_ProcessStartTrace','Win32_ProcessStopTrace'){$id='tweak-reads-'+$class+'-'+$nonce;Register-CimIndicationEvent -ClassName $class -SourceIdentifier $id -ErrorAction Stop;$watch+=$id}
 $started=[DateTime]::UtcNow
 $env:DOTNET_ROOT=Split-Path $dotnet -Parent;$env:ROO_INDUSTRIES_DOTNET_EXE=$dotnet;$env:ROO_INDUSTRIES_INITIAL_NAV='windows'
 $app=Start-OwnedProcess -FilePath $exe[0].FullName -WindowStyle Maximized -Purpose 'suite-test-build' -Lifetime invocation;$appPid=[int]$app.Identity.pid;$appBorn=[uint64]$app.Identity.creationTimeFileTimeUtc
 $window=WaitFor {$w=$A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,[int]$app.Identity.pid));if($w -and (ById $w 'WindowsTweaksSearch')){$w}} 180 'the Windows tweaks page'
 $list=WaitFor {ById $window 'WindowsTweaksList'} 120 'the Windows tweaks list'
 $advanced=WaitFor {$window.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty,'Show advanced options'),[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::CheckBox)))} 60 'the advanced options switch'
 $toggle=$advanced.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
 if($toggle.Current.ToggleState -ne [Windows.Automation.ToggleState]::On){$toggle.Toggle()}
 function AllSection{OfType (ById $window 'WindowsTweakSections') $CT::ListItem|Where-Object {@(OfType $_ $CT::Text|ForEach-Object {$_.Current.Name}) -contains 'All tweaks'}|Select-Object -First 1}
 $all=WaitFor {AllSection} 60 'the All tweaks section'
 $all.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
 WaitFor {(ById $window 'WindowsTweakSectionTitle').Current.Name -eq 'All tweaks'} 30 'the All tweaks list'|Out-Null
 $evidence.expected=WaitFor {if((ById $window 'WindowsTweaksStatus').Current.Name -notlike 'Loading*'){$count=[int](@(OfType (AllSection) $CT::Text|ForEach-Object {$_.Current.Name}|Where-Object {$_ -match '^\d+$'})[0]);if($count -gt 0){$count}}} $SettleSeconds 'the Windows settings to load'
 $scroll=$list.GetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern)
 $deadline=$started.AddSeconds($SettleSeconds);$passes=0
 do{
  $passes++
  if($scroll.Current.VerticallyScrollable){$scroll.SetScrollPercent([Windows.Automation.ScrollPattern]::NoScroll,0)};Start-Sleep -Milliseconds 500
  $furthest=-1;$moved=[DateTime]::UtcNow
  while($true){
   foreach($row in @(Visible $list)){$evidence.rows[$row.id]=$row}
   $percent=$scroll.Current.VerticalScrollPercent
   if(-not$scroll.Current.VerticallyScrollable -or $percent -ge 99.9){break}
   if($percent -gt $furthest){$furthest=$percent;$moved=[DateTime]::UtcNow}elseif([DateTime]::UtcNow -ge $moved.AddSeconds(10)){throw ('The Windows tweaks list stopped scrolling at {0:N1}%.' -f $percent)}
   if([DateTime]::UtcNow -ge $deadline){throw ('The Windows tweaks list did not reach its end in '+$SettleSeconds+' s.')}
   $scroll.ScrollVertical([Windows.Automation.ScrollAmount]::LargeIncrement);Start-Sleep -Milliseconds 400
  }
  $loading=@($evidence.rows.Values|Where-Object {$_.current -like 'Checking*' -or $_.current -eq 'Not checked'})
  if($passes -eq 1){Shot $window (Join-Path $directory 'first-pass.png')}
 }while(($evidence.rows.Count -lt $evidence.expected -or $loading.Count) -and [DateTime]::UtcNow -lt $deadline)
 Shot $window (Join-Path $directory 'last-pass.png')
 $evidence.passes=$passes;$evidence.seconds=[Math]::Round(([DateTime]::UtcNow-$started).TotalSeconds,1)
 $app.process.CloseMainWindow()|Out-Null
 if(-not$app.process.WaitForExit(20000)){Stop-HarnessProcess $app};$app=$null
 $settle=[DateTime]::UtcNow.AddSeconds(20);while(@(Helpers|Where-Object {$null -eq $_.exit}).Count -and [DateTime]::UtcNow -lt $settle){Start-Sleep -Milliseconds 500}
}catch{
 $evidence.failures.Add($_.Exception.Message)
}finally{
 if($app){try{Stop-HarnessProcess $app}catch{$evidence.failures.Add($_.Exception.Message)}}
 $rows=@($evidence.rows.Values)
 $notRead=@($rows|Where-Object {$_.current -like 'Checking*' -or $_.current -in "Not checked","Couldn't check","Not read"})
 $refused=@($notRead|Where-Object {$texts=$_.texts;@($refusals|Where-Object {$texts -ccontains $_}).Count})
 $unread=@($notRead|Where-Object {$_ -notin $refused})
 $unavailable=@($rows|Where-Object current -CEQ 'Not available here'|ForEach-Object {$row=$_;[ordered]@{id=$row.id;row=@($row.texts|Where-Object {$_ -like '*: current value *'})[0];reason=@($row.texts|Where-Object {(@($reasons)+@($stated[$row.id])) -ccontains $_})[0]}})
 $unexplained=@($unavailable|Where-Object {-not$_.reason})
 $broken=@($rows|Where-Object {$joined=$_.texts -join ' ';@($helperFailures|Where-Object {$joined.Contains($_)}).Count})
 $empty=@($rows|Where-Object {($_.texts -join ' ') -like '*does not contain any JSON tokens*'})
 $helpers=@(if($watch.Count -eq 2 -and $appPid){Helpers})
 $unfinished=@($helpers|Where-Object {$_.exit -ne 0})
 $evidence.counts=[ordered]@{expected=$evidence.expected;read=$rows.Count;unread=$unread.Count;statedRefusals=$refused.Count;unavailable=$unavailable.Count;unavailableWithoutReason=$unexplained.Count;helperOutputFailures=$broken.Count;emptyOutput=$empty.Count;helpers=$helpers.Count;unfinishedHelpers=$unfinished.Count;values=[ordered]@{}}
 foreach($group in @($rows|Group-Object current|Sort-Object Count -Descending)){$evidence.counts.values[$group.Name]=$group.Count}
 $evidence.unread=@($unread|ForEach-Object {[ordered]@{id=$_.id;current=$_.current;texts=$_.texts}})
 $evidence.statedRefusals=@($refused|ForEach-Object {$texts=$_.texts;[ordered]@{id=$_.id;name=$texts[0];message=@($refusals|Where-Object {$texts -ccontains $_})[0]}})
 $evidence.unavailable=$unavailable
 $evidence.helperOutputFailures=@($broken|ForEach-Object {[ordered]@{id=$_.id;current=$_.current;texts=$_.texts}})
 $evidence.helpers=$helpers
 if($rows.Count -ne $evidence.expected){$evidence.failures.Add('Read '+$rows.Count+' of '+$evidence.expected+' rows.')}
 if($unread.Count){$evidence.failures.Add([string]$unread.Count+' rows have no real result and no refusal the product states.')}
 if($unexplained.Count){$evidence.failures.Add([string]$unexplained.Count+' rows say Not available here without a reason the product states: '+(($unexplained|ForEach-Object {$_.row}) -join '; ')+'.')}
 if($broken.Count){$evidence.failures.Add([string]$broken.Count+' rows show empty, truncated or failed helper output; '+$empty.Count+' of them got empty output.')}
 if($appPid -and $watch.Count -eq 2 -and -not$helpers.Count){$evidence.failures.Add('No helper process was seen, so helper exits were not checked.')}
 if($unfinished.Count){$evidence.failures.Add([string]$unfinished.Count+' of '+$helpers.Count+' helper processes did not finish: '+(($unfinished|ForEach-Object {'pid '+$_.pid+' exit '+$(if($null -eq $_.exit){'none'}else{$_.exit})}) -join ', ')+'.')}
 foreach($id in $watch){try{Unregister-Event -SourceIdentifier $id;Remove-Event -SourceIdentifier $id -ErrorAction SilentlyContinue}catch{$evidence.failures.Add($_.Exception.Message)}}
 if($defender){
  try{$evidence.defender=Compare-HarnessDefender $defender;foreach($reason in $evidence.defender.failures){$evidence.failures.Add($reason)}}catch{$evidence.failures.Add('Defender could not be read: '+$_.Exception.Message)}
 }
 if(-not$evidence.defender){$evidence.failures.Add('Defender was not read after the run, so new detections were not checked.')}
 $status=$(if($evidence.failures.Count){'fail'}else{'pass'});$evidence.status=$status
 Write-HarnessResult $directory 'capture.json' $evidence|Out-Null
 Write-Output ('ROO_INDUSTRIES_TWEAK_READS '+$status+' rows='+$rows.Count+'/'+$evidence.expected+' unread='+$unread.Count+' refused='+$refused.Count+' unavailable='+$unavailable.Count+' unexplained='+$unexplained.Count+' helperOutputFailures='+$broken.Count+' unfinishedHelpers='+$unfinished.Count+'/'+$helpers.Count+' detections='+$(if($evidence.defender){@($evidence.defender.detections).Count}else{'not read'})+' '+$directory)
}
if($status -ne 'pass'){exit 1}
