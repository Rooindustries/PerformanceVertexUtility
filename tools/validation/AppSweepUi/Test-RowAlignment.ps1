param([Parameter(Mandatory)][string]$App,[Parameter(Mandatory)][string]$OutRoot)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '..\Shared\RegistryRedirect.ps1')
Assert-RooIndustriesDisposableMachine
. (Join-Path $PSScriptRoot '..\Shared\UiClick.Common.ps1')
$source=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
. (Join-Path $source 'backend\scripts\BrandCompatibility.Common.ps1')
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Windows.Forms
Add-Type @'
using System; using System.Runtime.InteropServices;
public static class RooIndustriesRowAlignment {
 [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
 [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h,IntPtr after,int x,int y,int w,int hgt,uint flags);
}
'@
[RooIndustriesRowAlignment]::SetProcessDPIAware()|Out-Null
$A=[Windows.Automation.AutomationElement];$TS=[Windows.Automation.TreeScope];$CT=[Windows.Automation.ControlType]
$directory=Join-Path ([IO.Path]::GetFullPath($OutRoot)) ('row-alignment-'+[Guid]::NewGuid().ToString('N'))
$fixtures=Join-Path $directory 'fixtures'
$operations=Join-Path (Get-RooIndustriesLocalDataRoot) 'operations'
$before=@(if([IO.Directory]::Exists($operations)){[IO.Directory]::GetDirectories($operations)})
$owned=[Collections.Generic.List[Diagnostics.Process]]::new();$window=$null;$failure=$null;$pointer=Join-Path $operations 'cpu-active.txt';$saved=Join-Path $operations ('row-alignment-'+[Guid]::NewGuid().ToString('N')+'.json');$seeded=$false
$evidence=[ordered]@{status='fail';measured=[Collections.Generic.List[object]]::new();unexpected=[Collections.Generic.List[string]]::new();cleanupError=[Collections.Generic.List[string]]::new()}
function WaitFor([scriptblock]$Probe,[double]$Limit,[string]$What){$deadline=[DateTime]::UtcNow.AddSeconds($Limit);while([DateTime]::UtcNow -lt $deadline){try{$value=& $Probe}catch{$value=$null};if($value){return $value};Start-Sleep -Milliseconds 150};throw ('Timed out waiting for '+$What+(Get-GameMessage))}
function All([string]$Id){@($window.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,$Id)))}
function Get-GameMessage{if($window){$shown=@('GameSessionStatus','GameSessionDetail'|ForEach-Object {All $_}|ForEach-Object {$_.Current.Name}|Where-Object {$_});if($shown){'. The Games page says: '+($shown -join ' ')}}}
function Ready([string]$Id,[double]$Limit=60){WaitFor {$e=(All $Id)[0];if($e -and $e.Current.IsEnabled){$e}} $Limit $Id}
function Press([string]$Id){Invoke-Element (Ready $Id) $Id}
function Choose([string]$Id,[string]$Like){
 $box=Ready $Id;$expand=$box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
 for($try=0;$try -lt 5;$try++){
  try{$expand.Expand()}catch{};Start-Sleep -Milliseconds 400
  $items=$box.GetCurrentPattern([Windows.Automation.ItemContainerPattern]::Pattern);$item=$null;$next=$null
  do{$next=$items.FindItemByProperty($next,$null,$null);if($next -and $next.Current.Name -like $Like){$item=$next}}while($next -and -not$item)
  if($item){
   try{$item.GetCurrentPattern([Windows.Automation.VirtualizedItemPattern]::Pattern).Realize()}catch{};Start-Sleep -Milliseconds 150
   $shown=@($box.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::ListItem))|Where-Object {$_.Current.Name -like $Like})[0];if($shown){$item=$shown}
   try{$item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()}catch{try{$item.SetFocus();Start-Sleep -Milliseconds 200;if($item.Current.HasKeyboardFocus){[Windows.Forms.SendKeys]::SendWait('{ENTER}')}}catch{}}
   Start-Sleep -Milliseconds 200;try{$expand.Collapse()}catch{}
   if(@($box.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()|Where-Object {$_.Current.Name -like $Like}).Count){return}
  }
  try{$expand.Collapse()}catch{};Start-Sleep -Milliseconds 300
 }
 throw ('No choice like '+$Like+' in '+$Id)
}
function Open([string]$Item,[string]$Id){
 [RooIndustriesRowAlignment]::SetWindowPos($hwnd,[IntPtr]::Zero,0,0,1366,900,0x0044)|Out-Null
 $entry=WaitFor {$window.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty,$Item),[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::ListItem)))} 30 $Item
 Invoke-Element $entry $Item -SelectFirst;if($Id){Ready $Id 120|Out-Null}
}
function Boost([string]$Game,[string]$Launcher){
 if(-not(All 'GameSessionExecutable').Count){Press 'GameSessionNew'}
 (Ready 'GameSessionExecutable').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue((Join-Path $fixtures ($Game+'.exe')))
 Choose 'GameSessionLauncher' ('*'+$Launcher+'*');Press 'GameSessionNext';Press 'GameSessionPreview';Press 'GameSessionStart';Ready 'GameSessionStop' 90|Out-Null
}
function Review-Change([string]$Name){Press 'ProcessRefresh';Choose 'ProcessPicker' ('*'+$Name+'*');Choose 'cpuPriority' 'Below normal';Press 'ProcessPreview'}
function Measure-Rows([string]$Page,[string]$Title,[string]$State,[string]$Action){
 foreach($width in 1366,760){
  [RooIndustriesRowAlignment]::SetWindowPos($hwnd,[IntPtr]::Zero,0,0,$width,900,0x0044)|Out-Null;Start-Sleep -Milliseconds 900
  $origin=$window.Current.BoundingRectangle.X
  $heading=$window.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty,$Page),[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::Text)))
  $columns=[ordered]@{}
  foreach($part in @('title',$Title),@('state',$State),@('action',$Action)){$columns[$part[0]]=@(All $part[1]|Where-Object {$_.Current.BoundingRectangle.Width -gt 0}|ForEach-Object {$r=$_.Current.BoundingRectangle;[pscustomobject]@{text=$_.Current.Name;left=$r.X-$origin;right=$r.Right-$origin}})}
  $evidence.measured.Add([ordered]@{page=$Page;width=$width;heading=$heading.Current.BoundingRectangle.X-$origin;columns=$columns})
  foreach($name in $columns.Keys){
   $rows=$columns[$name];if($rows.Count -lt 3){$evidence.unexpected.Add("$Page $width shows $($rows.Count) $name cells, not at least 3");continue}
   $lengths=@($rows|ForEach-Object {$_.text.Length}|Select-Object -Unique).Count
   if($name -eq 'title' -and $lengths -lt 3 -or $name -eq 'state' -and $lengths -lt 2){$evidence.unexpected.Add("$Page $width has too few $name lengths to prove alignment")}
   foreach($edge in @('left')+@(if($name -eq 'action'){'right'})){$span=$rows|Measure-Object $edge -Minimum -Maximum;if($span.Maximum-$span.Minimum -gt 1){$evidence.unexpected.Add("$Page $width $name $edge edges run from $($span.Minimum) to $($span.Maximum)")}}
  }
  if($columns.title.Count -and [Math]::Abs($columns.title[0].left-$evidence.measured[-1].heading) -gt 1){$evidence.unexpected.Add("$Page $width row titles start off the page heading's edge")}
  if($width -eq 760 -and $columns.title.Count -and $columns.state.Count -and [Math]::Abs($columns.title[0].left-$columns.state[0].left) -gt 1){$evidence.unexpected.Add("$Page $width state text starts off the title's edge")}
 }
}
function Remove-Seed{if($script:seeded){[IO.File]::Delete($pointer);[IO.File]::Delete($saved);$script:seeded=$false}}
function Undo-Rows{Remove-Seed;Open 'Games' 'GamesTab';Open 'Undo' '';Start-Sleep -Seconds 3;$script:empty=0;WaitFor {$row=All 'UndoRow'|Select-Object -First 1;if(-not$row){(++$script:empty) -ge 10}else{$script:empty=0;if($row.Current.IsEnabled){Invoke-Element $row 'UndoRow'};Start-Sleep -Milliseconds 500}} 120 'every undone row to leave the list'|Out-Null}
try{
 if(@(Get-Process -Name 'RooIndustries.OptimizationSuite.App' -ErrorAction SilentlyContinue).Count){throw 'The app is already open; this check does not take over another window.'}
 [IO.Directory]::CreateDirectory($fixtures)|Out-Null
 $names='Kart','SampleGame','SampleOpenWorldAdventureDeluxeEdition','SampleLauncher','SampleGamingPlatformHub'
 Add-Type -TypeDefinition 'public static class RooIndustriesIdleFixture{public static void Main(){System.Threading.Thread.Sleep(900000);}}' -OutputAssembly (Join-Path $fixtures 'Kart.exe') -OutputType ConsoleApplication
 foreach($name in $names[1..4]){[IO.File]::Copy((Join-Path $fixtures 'Kart.exe'),(Join-Path $fixtures ($name+'.exe')))}
 foreach($name in $names[3..4]){$owned.Add((Start-Process (Join-Path $fixtures ($name+'.exe')) -WindowStyle Hidden -PassThru))}
 $process=Start-Process $App -PassThru;$owned.Add($process)
 $window=WaitFor {$A::RootElement.FindFirst($TS::Children,[Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,[int]$process.Id),[Windows.Automation.PropertyCondition]::new($A::IsWindowPatternAvailableProperty,$true)))} 90 'the app window'
 $hwnd=[IntPtr]::new([long]$window.Current.NativeWindowHandle)
 Open 'Games' 'GameSessionRefresh'
 Boost 'SampleGame' 'SampleLauncher';Press 'GameSessionStop';Ready 'GameSessionNew' 90|Out-Null
 Boost 'SampleOpenWorldAdventureDeluxeEdition' 'SampleGamingPlatformHub';Press 'GameSessionStop';Ready 'GameSessionNew' 90|Out-Null
 Boost 'Kart' 'SampleLauncher';Press 'GameSessionStop';Ready 'GameSessionNew' 90|Out-Null
 WaitFor {(All 'GameRowTitle').Count -ge 3} 30 'three games'|Out-Null
 Measure-Rows 'Games' 'GameRowTitle' 'GameRowState' 'GameSessionBoost'
 [RooIndustriesRowAlignment]::SetWindowPos($hwnd,[IntPtr]::Zero,0,0,1366,900,0x0044)|Out-Null;Start-Sleep -Milliseconds 500
 Boost 'SampleGame' 'SampleLauncher'
 foreach($name in $names[0,1]){$owned.Add((Start-Process (Join-Path $fixtures ($name+'.exe')) -WindowStyle Hidden -PassThru))}
 Press 'ProcessesTab';Review-Change $names[0];Press 'ProcessApply';Ready 'ProcessRestore'|Out-Null
 if([IO.File]::Exists($pointer)){throw ('Earlier CPU settings are already saved: '+$pointer)}
 $seeded=$true;[IO.File]::WriteAllText($saved,'{}');[IO.File]::WriteAllText($pointer,$saved)
 Open 'Undo' 'UndoRow'
 WaitFor {(All 'UndoRowTitle').Count -ge 3} 30 'three things to undo'|Out-Null
 Measure-Rows 'Undo' 'UndoRowTitle' 'UndoRowState' 'UndoRow'
 $wide=@($evidence.measured|Where-Object {$_.width -eq 1366 -and $_.columns.state.Count}|ForEach-Object {$_.columns.state[0].left})
 if($wide.Count -ne 2 -or [Math]::Abs($wide[0]-$wide[1]) -gt 1){$evidence.unexpected.Add('The state column does not start at the same place on Games and Undo: '+($wide -join ', '))}
 [RooIndustriesRowAlignment]::SetWindowPos($hwnd,[IntPtr]::Zero,0,0,1366,900,0x0044)|Out-Null;Start-Sleep -Milliseconds 500
 Undo-Rows
 if($evidence.unexpected.Count){throw ($evidence.unexpected -join '; ')}
 $evidence.status='pass'
}catch{$failure=$_;$evidence.error=$_.Exception.Message}finally{
 try{Remove-Seed}catch{$evidence.cleanupError.Add($_.Exception.Message)}
 if($window){try{Undo-Rows}catch{$evidence.cleanupError.Add($_.Exception.Message)};try{$window.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close();$process.WaitForExit(20000)|Out-Null}catch{$evidence.cleanupError.Add($_.Exception.Message)}}
 foreach($item in $owned){try{if(-not$item.HasExited){$item.Kill();$item.WaitForExit(10000)|Out-Null}}catch{$evidence.cleanupError.Add($_.Exception.Message)}}
 $created=@(if([IO.Directory]::Exists($operations)){[IO.Directory]::GetDirectories($operations)|Where-Object {$before -notcontains $_}})
 foreach($folder in $created){
  try{
   $session=Join-Path $folder 'session'
   if([IO.File]::Exists((Join-Path $session 'session.json'))){
    $state=& (Join-Path $source 'backend\scripts\Invoke-ProtectedGameSession.ps1') -Action Recover -SessionRoot $session -DotNetPath $(if($env:ROO_INDUSTRIES_DOTNET_EXE){$env:ROO_INDUSTRIES_DOTNET_EXE}else{(Get-Command dotnet).Source}) -ConfirmApply|ConvertFrom-Json
    if($state.data.worker.restored -ne $true){throw ('Not restored, so kept: '+$session)}
   }
   [IO.Directory]::Delete($folder,$true)
  }catch{$evidence.cleanupError.Add($_.Exception.Message)}
 }
 try{[IO.Directory]::Delete($fixtures,$true)}catch{$evidence.cleanupError.Add($_.Exception.Message)}
 if($evidence.cleanupError.Count){$evidence.status='fail'}
 [IO.File]::WriteAllText((Join-Path $directory 'alignment.json'),($evidence|ConvertTo-Json -Depth 8))
 Write-Output ('ROO_INDUSTRIES_ROW_ALIGNMENT '+$evidence.status+' '+$directory)
}
if($failure){throw $failure}
if($evidence.status -ne 'pass'){exit 1}
