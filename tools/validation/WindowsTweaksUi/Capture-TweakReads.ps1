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
$evidence=[ordered]@{label=$Label;expected=$null;rows=[ordered]@{};failures=[Collections.Generic.List[string]]::new()}
$app=$null;$defender=$null
try{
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
 $started=[DateTime]::UtcNow
 $env:DOTNET_ROOT=Split-Path $dotnet -Parent;$env:ROO_INDUSTRIES_DOTNET_EXE=$dotnet;$env:ROO_INDUSTRIES_INITIAL_NAV='windows'
 $app=Start-OwnedProcess -FilePath $exe[0].FullName -WindowStyle Maximized -Purpose 'suite-test-build' -Lifetime invocation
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
  while($true){
   foreach($row in @(Visible $list)){$evidence.rows[$row.id]=$row}
   if(-not$scroll.Current.VerticallyScrollable -or $scroll.Current.VerticalScrollPercent -ge 99.9){break}
   $scroll.ScrollVertical([Windows.Automation.ScrollAmount]::LargeIncrement);Start-Sleep -Milliseconds 400
  }
  $loading=@($evidence.rows.Values|Where-Object {$_.current -like 'Checking*' -or $_.current -eq 'Not checked'})
  if($passes -eq 1){Shot $window (Join-Path $directory 'first-pass.png')}
 }while(($evidence.rows.Count -lt $evidence.expected -or $loading.Count) -and [DateTime]::UtcNow -lt $deadline)
 Shot $window (Join-Path $directory 'last-pass.png')
 $evidence.passes=$passes;$evidence.seconds=[Math]::Round(([DateTime]::UtcNow-$started).TotalSeconds,1)
 $app.process.CloseMainWindow()|Out-Null
 if(-not$app.process.WaitForExit(20000)){Stop-HarnessProcess $app};$app=$null
}catch{
 $evidence.failures.Add($_.Exception.Message)
}finally{
 if($app){try{Stop-HarnessProcess $app}catch{$evidence.failures.Add($_.Exception.Message)}}
 $rows=@($evidence.rows.Values)
 $unread=@($rows|Where-Object {$_.current -like 'Checking*' -or $_.current -in "Not checked","Couldn't check","Not read"})
 $empty=@($rows|Where-Object {($_.texts -join ' ') -like '*does not contain any JSON tokens*'})
 $evidence.counts=[ordered]@{expected=$evidence.expected;read=$rows.Count;unread=$unread.Count;emptyOutput=$empty.Count;values=[ordered]@{}}
 foreach($group in @($rows|Group-Object current|Sort-Object Count -Descending)){$evidence.counts.values[$group.Name]=$group.Count}
 $evidence.unread=@($unread|ForEach-Object {[ordered]@{id=$_.id;current=$_.current;texts=$_.texts}})
 if($rows.Count -ne $evidence.expected){$evidence.failures.Add('Read '+$rows.Count+' of '+$evidence.expected+' rows.')}
 if($unread.Count){$evidence.failures.Add([string]$unread.Count+' rows have no real result; '+$empty.Count+' of them got empty helper output.')}
 if($defender){
  Start-Sleep -Seconds 15
  try{$evidence.defender=Compare-HarnessDefender $defender $started;foreach($reason in $evidence.defender.failures){$evidence.failures.Add($reason)}}catch{$evidence.failures.Add('Defender could not be read: '+$_.Exception.Message)}
 }
 $status=$(if($evidence.failures.Count){'fail'}else{'pass'});$evidence.status=$status
 Write-HarnessResult $directory 'capture.json' $evidence|Out-Null
 Write-Output ('ROO_INDUSTRIES_TWEAK_READS '+$status+' rows='+$rows.Count+'/'+$evidence.expected+' unread='+$unread.Count+' emptyOutput='+$empty.Count+' detections='+$(if($evidence.defender){@($evidence.defender.detections).Count}else{'not read'})+' '+$directory)
}
if($status -ne 'pass'){exit 1}
