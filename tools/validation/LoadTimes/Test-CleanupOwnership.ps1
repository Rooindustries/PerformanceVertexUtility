param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutDir,[string[]]$Only=@(),[Parameter(Mandatory)][string]$ExpectedMachine)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
if($env:COMPUTERNAME -cne $ExpectedMachine){throw 'Wrong fixture computer'}
$frame='C:\Windows\Temp\roo-industries-percent-folders'
if([IO.File]::ReadAllText((Join-Path $frame 'fixture-owner.txt')) -cne "Roo Industries percent folders owned scratch`r`n"){throw 'Wrong fixture owner'}
foreach($p in @($frame,(Split-Path $frame -Parent),'C:\Windows','C:\')){if((Get-Item -LiteralPath $p).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Reparse ancestry'}}
foreach($ace in (Get-Acl -LiteralPath $frame).Access){$sid=$ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value;if($ace.AccessControlType -eq 'Allow' -and $sid -notin 'S-1-5-18','S-1-5-32-544' -and ([int]$ace.FileSystemRights -band 278)){throw 'Scratch allows non-admin writes'}}
if((Split-Path ([IO.Path]::GetFullPath($OutDir)) -Parent) -ine $frame -or (Split-Path $OutDir -Leaf) -notmatch '^ui-ownership-[0-9a-f]{32}$' -or (Test-Path -LiteralPath $OutDir)){throw 'Expected fresh GUID fixture'}
[IO.Directory]::CreateDirectory($OutDir)|Out-Null
$compile=Join-Path $OutDir 'compile';[IO.Directory]::CreateDirectory($compile)|Out-Null;$env:TEMP=$compile;$env:TMP=$compile
function Guard { $k=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software');try{ConvertTo-Json -InputObject @($k.GetValueNames()|Sort-Object|ForEach-Object {@{name=$_;kind=[string]$k.GetValueKind($_);value=$k.GetValue($_,$null,'DoNotExpandEnvironmentNames')}}) -Depth 30 -Compress}finally{$k.Dispose()} }
$guardBefore=Guard
$private='Software\RooIndustriesUiOwnership_'+[Guid]::NewGuid().ToString('N')
$root=[Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($private)
$results=[Collections.Generic.List[object]]::new()
$fixtureTasks=[Collections.Generic.List[string]]::new()
function Assert([bool]$Ok,[string]$Text){if(-not$Ok){throw $Text}}
function Refuses([scriptblock]$Body){$refused=$false;try{&$Body}catch{$refused=$true;Add-Content -LiteralPath (Join-Path $OutDir 'refusals.log') -Value $_.Exception.Message};Assert $refused 'Expected refusal'}
function Case([string]$Name,[scriptblock]$Body){if($Only.Count -and $Name -notin $Only){return};try{&$Body;Assert ((Guard) -ceq $guardBefore) 'HKCU Software root changed';$results.Add(@{name=$Name;passed=$true});'PASS '+$Name}catch{$results.Add(@{name=$Name;passed=$false;error=$_.Exception.Message});'FAIL '+$Name+' :: '+$_.Exception.Message}}
function Load-Function([string]$File,[string]$Name){$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source $File),[ref]$tokens,[ref]$errors);Assert ($errors.Count -eq 0) ('Parse '+$File);$f=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $Name},$true));Assert ($f.Count -eq 1) ('Function '+$Name);. ([scriptblock]::Create($f[0].Extent.Text));Set-Item -Path ('Function:script:'+ $Name) -Value (Get-Item ('Function:'+ $Name)).ScriptBlock}
function Log([string]$Text){Add-Content -LiteralPath (Join-Path $OutDir 'entry-path.log') -Value $Text}

function Read-FixtureText([string]$Path) {
 $stream=[IO.FileStream]::new($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
 $reader=[IO.StreamReader]::new($stream)
 try{$reader.ReadToEnd()}finally{$reader.Dispose()}
}

function Test-ParentCompletion([int]$ExitCode,[switch]$AlreadyFinished) {
 $tokens=$null;$errors=$null
 $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Invoke-LoadTimes.ps1'),[ref]$tokens,[ref]$errors)
 Assert ($errors.Count -eq 0) 'Parent parser failed'
 $outer=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('Report-UnownedLoadTimesResources')},$true))[0]
 $statements=@($outer.Body.Statements);$first=-1
 for($i=0;$i -lt $statements.Count;$i++){if($statements[$i].Extent.Text -match '^\$done\s*='){$first=$i;break}}
 Assert ($first -ge 0) 'Actual parent completion entry absent'
 $body=[scriptblock]::Create(($statements[$first..($statements.Count-1)].Extent.Text -join "`n"))
 $out=Join-Path $OutDir ('parent-completion-'+$ExitCode+'-'+[bool]$AlreadyFinished);[IO.Directory]::CreateDirectory($out)|Out-Null
 $Scenario='modes';$scenarioScript='fixture';$Minutes=1;$script:ChildCompleted=$false;$script:PersistentResources=$null
 $done=Join-Path $out 'modes.done'
 $task='RooIndustries_UiOwnership_'+[Guid]::NewGuid().ToString('N');$fixtureTasks.Add($task)
 $code="[IO.File]::WriteAllText('"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($done)+"','x'); Start-Sleep -Seconds 3; exit "+$ExitCode
 $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
 $taskReceipt=Register-OwnedProbeTask $task (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe') ('-NoProfile -NonInteractive -EncodedCommand '+$encoded) $out 'S-1-5-18' 1 5
 try{
  Start-ScheduledTask -TaskName $task
  $ready=(Get-Date).AddSeconds(20)
  while(-not(Test-Path -LiteralPath $done) -and (Get-Date) -lt $ready){Start-Sleep -Milliseconds 25}
  Assert (Test-Path -LiteralPath $done) 'Private child did not write done'
  $initial=Get-ScheduledTaskInfo -TaskName $task
  Assert ((Get-ScheduledTask -TaskName $task).State -eq 'Running') 'The exact done-before-exit ordering was not established'
  if($AlreadyFinished){$deadline=(Get-Date).AddSeconds(10);while((Get-ScheduledTask -TaskName $task).State -eq 'Running' -and (Get-Date) -lt $deadline){Start-Sleep -Milliseconds 50};Assert ((Get-ScheduledTaskInfo -TaskName $task).LastTaskResult -eq $ExitCode) 'Completed child result was not established'}
  $watch=[Diagnostics.Stopwatch]::StartNew();$refused=$false
  try{. $body}catch{$refused=$true;Log $_.Exception.Message}
  $final=Get-ScheduledTaskInfo -TaskName $task
  @{exit=$ExitCode;initialLastResult=$initial.LastTaskResult;finalLastResult=$final.LastTaskResult;elapsedMs=$watch.ElapsedMilliseconds;completed=$script:ChildCompleted;refused=$refused}|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $out 'proof.json')
  if($ExitCode -eq 0){Assert ($script:ChildCompleted -and -not$refused -and $final.LastTaskResult -eq 0) 'Parent did not wait for successful child exit'}
  else{Assert ($refused -and -not$script:ChildCompleted -and $final.LastTaskResult -eq $ExitCode) 'Parent accepted a nonzero child exit with done'}
 }finally{Remove-OwnedTask $taskReceipt}
}

function Test-EntryFileCollision([string]$File,[string]$Variable,[string]$Leaf) {
 $path=Join-Path $OutDir $Leaf
 [IO.File]::WriteAllText($path,'foreign fixture bytes')
 Set-Variable -Name $Variable -Value $path
 $tokens=$null;$errors=$null
 $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source $File),[ref]$tokens,[ref]$errors)
 Assert ($errors.Count -eq 0) ('Parser '+$File)
 $matches=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.AssignmentStatementAst] -or $n -is [Management.Automation.Language.PipelineAst]},$true)|Where-Object {$_.Extent.Text -notmatch "[\r\n]" -and $_.Extent.Text -match '(Set-Content|Copy-Item|Copy-OwnedProbe|New-OwnedTextFile)' -and $_.Extent.Text -match ('\$'+[regex]::Escape($Variable)+'\b')}|Sort-Object {$_.Extent.Text.Length} -Descending)
 Assert ($matches.Count -gt 0) ('Actual fixture writer absent '+$File+' '+$Variable)
 $refused=$false
 try{. ([scriptblock]::Create($matches[0].Extent.Text))}catch{$refused=$true;Log $_.Exception.Message}
 Assert ($refused -and [IO.File]::ReadAllText($path) -ceq 'foreign fixture bytes') ('Actual fixture writer overwrote '+$Leaf)
}

function Invoke-CacheFixtureCleanup {
 $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-CacheInvalidation.ps1'),[ref]$tokens,[ref]$errors)
 Assert ($errors.Count -eq 0) 'Cache parser failed'
 $block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Extent.Text.StartsWith('if ($null -ne $script:RegistryBefore')},$true))
 Assert ($block.Count -eq 1) 'Actual cache restore entry absent'
 . ([scriptblock]::Create($block[0].Extent.Text))
}
function Capture-CacheFixtureIntent($Key,[int]$Target) {
 $text=[IO.File]::ReadAllText((Join-Path $Source 'Test-CacheInvalidation.ps1'))
 if($text.Contains('New-OwnedRegistryFieldIntent')){Load-Function 'Test-CacheInvalidation.ps1' 'Open-TransparencyRegistry';$script:RegistryBefore=New-OwnedRegistryFieldIntent (Open-TransparencyRegistry) 'EnableTransparency' $Target 'DWord'}
 else{$script:RegistryBefore=Transparency}
}
function Test-CacheTypedOriginal([string]$Kind,$Value,[int]$Target) {
 Load-Function 'Test-CacheInvalidation.ps1' 'Transparency'
 $Personalize='Registry::HKEY_CURRENT_USER\'+$private+'\cache-original-'+$Kind;$key=$root.CreateSubKey('cache-original-'+$Kind)
 try{
  if($Kind -ne 'absent'){$key.SetValue('EnableTransparency',$Value,$Kind)}
  $before=Get-OwnedRegistryField $key 'EnableTransparency';Capture-CacheFixtureIntent $key $Target
  $key.SetValue('EnableTransparency',$Target,'DWord');$key.SetValue('foreign','keep','String');[void]$key.CreateSubKey('foreign-child')
  $script:App=$null;$script:Cleanup=$null;function Start-RooIndustriesApp {throw 'Fixture UI unavailable'}
  Invoke-CacheFixtureCleanup
  Assert ((Get-OwnedRegistryField $key 'EnableTransparency') -ceq $before) ('Original presence/kind/raw differs '+$Kind)
  Assert ($key.GetValue('foreign') -ceq 'keep' -and $key.GetSubKeyNames() -contains 'foreign-child') 'Cache cleanup lost sibling'
 }finally{if($script:RegistryBefore -and $script:RegistryBefore.key){$script:RegistryBefore.key.Dispose()};$script:RegistryBefore=$null;$key.Dispose()}
}

try {
 . (Join-Path $Source 'CleanupOwnership.Common.ps1')
 Case 'actual-modes-ownership-file-existing' {Test-EntryFileCollision 'Test-ModesAndErrors.ps1' 'ownershipFile' 'roo-industries-ownership-probe.txt'}
 Case 'actual-modes-hang-flag-existing' {Test-EntryFileCollision 'Test-ModesAndErrors.ps1' 'flag' 'roo-industries-feature-hang.flag'}
 Case 'actual-cache-probe-file-existing' {Test-EntryFileCollision 'Test-CacheInvalidation.ps1' 'probePath' 'RooIndustriesLoadTimesProbe.exe'}
 Case 'actual-modes-disabled-file-changed' {
  Load-Function 'Test-ModesAndErrors.ps1' 'Disable-Script';Load-Function 'Test-ModesAndErrors.ps1' 'Restore-Script'
  $script:Renamed=@();$path=Join-Path $OutDir 'inventory-script.ps1';$off=$path+'.roo-industries-test-off'
  [IO.File]::WriteAllText($path,'original script bytes');Disable-Script $path
  $writeRefused=$false;try{[IO.File]::WriteAllText($off,'foreign substituted script bytes')}catch{$writeRefused=$true}
  $restoreRefused=$false;try{Restore-Script $path}catch{$restoreRefused=$true}
  if($writeRefused){Assert (-not$restoreRefused -and [IO.File]::ReadAllText($path) -ceq 'original script bytes') 'Disabled original was not safely restored'}
  else{Assert ($restoreRefused -and -not(Test-Path -LiteralPath $path) -and [IO.File]::ReadAllText($off) -ceq 'foreign substituted script bytes') 'Changed disabled file was adopted without ownership'}
 }
 Case 'actual-cache-foreign-registry-value-survives' {
  Load-Function 'Test-CacheInvalidation.ps1' 'Transparency'
  $Personalize='Registry::HKEY_CURRENT_USER\'+$private+'\cache-foreign';$key=$root.CreateSubKey('cache-foreign')
  try {
   $key.SetValue('EnableTransparency',[int]1,'DWord');Capture-CacheFixtureIntent $key 0
   $key.SetValue('EnableTransparency',[int]0,'DWord');$key.SetValue('EnableTransparency',[int]77,'DWord')
   $before=Get-OwnedRegistryField $key 'EnableTransparency';$script:App=$null;$script:Cleanup=$null
   function Start-RooIndustriesApp {throw 'Fixture UI unavailable'}
   $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-CacheInvalidation.ps1'),[ref]$tokens,[ref]$errors)
   $block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Extent.Text.StartsWith('if ($null -ne $script:RegistryBefore')},$true))
   Assert ($block.Count -eq 1) 'Actual cache restore entry absent'
   . ([scriptblock]::Create($block[0].Extent.Text))
   Assert ((Get-OwnedRegistryField $key 'EnableTransparency') -ceq $before) 'Cache cleanup overwrote foreign DWord77 after its own DWord0'
  }finally{if($script:RegistryBefore -and $script:RegistryBefore.key){$script:RegistryBefore.key.Dispose()};$script:RegistryBefore=$null;$key.Dispose()}
 }
 Case 'actual-cache-original-absent-restored' {Test-CacheTypedOriginal 'absent' $null 0}
 Case 'actual-cache-original-dword-zero-restored' {Test-CacheTypedOriginal 'DWord' ([int]0) 1}
 Case 'actual-cache-original-dword-one-restored' {Test-CacheTypedOriginal 'DWord' ([int]1) 0}
 Case 'actual-cache-original-raw-expandstring-restored' {Test-CacheTypedOriginal 'ExpandString' '%ROO_RAW%' 0}
 Case 'actual-cache-foreign-kind-same-text-survives' {
  Load-Function 'Test-CacheInvalidation.ps1' 'Transparency';$Personalize='Registry::HKEY_CURRENT_USER\'+$private+'\cache-kind';$key=$root.CreateSubKey('cache-kind')
  try{$key.SetValue('EnableTransparency',[int]1,'DWord');Capture-CacheFixtureIntent $key 0;$key.SetValue('EnableTransparency',[int]0,'DWord');$key.SetValue('EnableTransparency','0','ExpandString');$key.SetValue('foreign','keep','String');$before=Get-OwnedRegistryField $key 'EnableTransparency';$script:App=$null;$script:Cleanup=$null;function Start-RooIndustriesApp {throw 'Fixture UI unavailable'};Invoke-CacheFixtureCleanup;Assert ((Get-OwnedRegistryField $key 'EnableTransparency') -ceq $before -and $key.GetValue('foreign') -ceq 'keep') 'Foreign same text kind lost'}finally{if($script:RegistryBefore -and $script:RegistryBefore.key){$script:RegistryBefore.key.Dispose()};$script:RegistryBefore=$null;$key.Dispose()}
 }
 Case 'actual-modes-disabled-destination-existing' {
  Load-Function 'Test-ModesAndErrors.ps1' 'Disable-Script';$script:Renamed=@();$path=Join-Path $OutDir 'existing-off.ps1';$off=$path+'.roo-industries-test-off';[IO.File]::WriteAllText($path,'original script bytes');[IO.File]::WriteAllText($off,'foreign disabled destination bytes');Refuses {Disable-Script $path};Assert ([IO.File]::ReadAllText($path) -ceq 'original script bytes' -and [IO.File]::ReadAllText($off) -ceq 'foreign disabled destination bytes') 'Disable changed occupied destination'
 }
 Case 'actual-modes-original-path-recreated' {
  Load-Function 'Test-ModesAndErrors.ps1' 'Disable-Script';Load-Function 'Test-ModesAndErrors.ps1' 'Restore-Script';$script:Renamed=@();$path=Join-Path $OutDir 'recreated-origin.ps1';$off=$path+'.roo-industries-test-off';[IO.File]::WriteAllText($path,'original script bytes');Disable-Script $path;[IO.File]::WriteAllText($path,'foreign recreated original bytes');Refuses {Restore-Script $path};Assert ([IO.File]::ReadAllText($path) -ceq 'foreign recreated original bytes' -and (Read-FixtureText $off) -ceq 'original script bytes') 'Restore lost conflict bytes';Assert ($script:Renamed.Count -eq 1) 'Restore lost recovery receipt';[IO.File]::Delete($path);Restore-Script $path;Assert ([IO.File]::ReadAllText($path) -ceq 'original script bytes' -and $script:Renamed.Count -eq 0) 'Conflict recovery lost original'
 }
 Case 'actual-helper-disabled-file-changed' {
  $dll=Join-Path $OutDir 'hostpolicy.dll';$off=$dll+'.roo-industries-test-off';[IO.File]::WriteAllText($dll,'original runtime bytes');$script:Renamed=@()
  $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-HelperStart.ps1'),[ref]$tokens,[ref]$errors)
  $disable=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.PipelineAst] -or $n -is [Management.Automation.Language.AssignmentStatementAst]},$true)|Where-Object {$_.Extent.Text -notmatch "[\r\n]" -and $_.Extent.Text -match '(Rename-Item -LiteralPath \$dll -NewName|Rename-OwnedFile \$dll)'}|Sort-Object {$_.Extent.Text.Length} -Descending)[0]
  Assert ([bool]$disable) 'Actual helper disable entry absent';. ([scriptblock]::Create($disable.Extent.Text))
  $writeRefused=$false;try{[IO.File]::WriteAllText($off,'foreign substituted runtime bytes')}catch{$writeRefused=$true}
  $restore=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.PipelineAst]},$true)|Where-Object {$_.Extent.Text -notmatch "[\r\n]" -and $_.Extent.Text -match '(Rename-Item -LiteralPath \(\$dll|Restore-OwnedFile \$script:Renamed\[0\])'})[0]
  Assert ([bool]$restore) 'Actual helper restore entry absent';$restoreRefused=$false;try{. ([scriptblock]::Create($restore.Extent.Text))}catch{$restoreRefused=$true}
  if($writeRefused){Assert (-not$restoreRefused -and [IO.File]::ReadAllText($dll) -ceq 'original runtime bytes') 'Helper did not restore locked original'}
  else{Assert ($restoreRefused -and -not(Test-Path -LiteralPath $dll) -and [IO.File]::ReadAllText($off) -ceq 'foreign substituted runtime bytes') 'Helper adopted changed disabled runtime'}
 }
 Case 'actual-cache-replaced-probe-cleanup-retains-foreign' {
  $processes=@(1..4|ForEach-Object {Start-Process (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru});$receipts=@($processes|ForEach-Object {New-OwnedProcess $_})
  try{$probe=$processes[2];$probe2=$processes[1];$script:ProbeReceipts=@($receipts[0],$receipts[1],$receipts[2]);$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-CacheInvalidation.ps1'),[ref]$tokens,[ref]$errors);$block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('$script:RegistryBefore')},$true))[0].Finally;Assert ([bool]$block) 'Actual cache finally absent';. ([scriptblock]::Create($block.Statements[0].Extent.Text));Assert ($processes[0].HasExited -and $processes[1].HasExited -and $processes[2].HasExited -and -not$processes[3].HasExited) 'Replaced cache probe survived or foreign process stopped'}finally{foreach($r in $receipts){Stop-OwnedProcess $r;$r.process.Dispose()}}
 }
 Case 'actual-modes-owned-text-finally-and-missing-hook-cleanup' {
  $flag=Join-Path $OutDir 'own-feature-hang.flag';$ownershipFile=Join-Path $OutDir 'own-ownership-probe.txt';$script:HangFlag=$null;$script:OwnershipFileReceipt=$null;$script:Renamed=@();$script:Skipped=0
  $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-ModesAndErrors.ps1'),[ref]$tokens,[ref]$errors)
  foreach($variable in 'flag','ownershipFile'){$write=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.AssignmentStatementAst]},$true)|Where-Object {$_.Extent.Text -notmatch "[\r\n]" -and $_.Extent.Text -match 'New-OwnedTextFile' -and $_.Extent.Text -match ('\$'+$variable+'\b')})[0];Assert ([bool]$write) ('Owned actual text writer absent '+$variable);. ([scriptblock]::Create($write.Extent.Text))}
  Assert ((Read-FixtureText $flag) -ceq 'x' -and (Read-FixtureText $ownershipFile) -ceq 'x') 'Owned actual text bytes differ'
  $skip=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Extent.Text.Contains('NOT RUN the Windows features hang check')},$true))[0];Assert ([bool]$skip) 'Actual missing-hook branch absent';function Eventually {$false};function Stop-RooIndustriesApp {};function Stop-SecondaryApps {}; . ([scriptblock]::Create($skip.Extent.Text));Assert ($script:Skipped -eq 1) 'Actual absent-hook branch did not run'
  $block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('$script:OwnershipFileReceipt')},$true))[0].Finally;Assert ([bool]$block) 'Actual Modes receipt finally absent';. ([scriptblock]::Create($block.Statements[0..2].Extent.Text -join "`n"));Assert (-not(Test-Path -LiteralPath $flag) -and -not(Test-Path -LiteralPath $ownershipFile)) 'Absent-hook finally left own text'
 }
 Case 'actual-modes-failed-create-finally-keeps-foreign-text' {
  $flag=Join-Path $OutDir 'foreign-feature-hang.flag';$ownershipFile=Join-Path $OutDir 'foreign-ownership-probe.txt';[IO.File]::WriteAllText($flag,'foreign fixture bytes');[IO.File]::WriteAllText($ownershipFile,'foreign fixture bytes');$script:HangFlag=$null;$script:OwnershipFileReceipt=$null;$script:Renamed=@()
  $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-ModesAndErrors.ps1'),[ref]$tokens,[ref]$errors);foreach($variable in 'flag','ownershipFile'){$write=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.AssignmentStatementAst]},$true)|Where-Object {$_.Extent.Text -notmatch "[\r\n]" -and $_.Extent.Text -match 'New-OwnedTextFile' -and $_.Extent.Text -match ('\$'+$variable+'\b')})[0];Refuses {. ([scriptblock]::Create($write.Extent.Text))}}
  function Stop-SecondaryApps {}; $block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('$script:OwnershipFileReceipt')},$true))[0].Finally;. ([scriptblock]::Create($block.Statements[0..2].Extent.Text -join "`n"));Assert ([IO.File]::ReadAllText($flag) -ceq 'foreign fixture bytes' -and [IO.File]::ReadAllText($ownershipFile) -ceq 'foreign fixture bytes') 'Failed-create finally removed foreign text'
 }
 Case 'actual-helper-original-conflict-finally-keeps-both-files' {
  $dll=Join-Path $OutDir 'conflicted-hostpolicy.dll';$off=$dll+'.roo-industries-test-off';[IO.File]::WriteAllText($dll,'original runtime bytes');$script:Renamed=@();$script:Failures=0
  $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-HelperStart.ps1'),[ref]$tokens,[ref]$errors);$disable=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.AssignmentStatementAst]},$true)|Where-Object {$_.Extent.Text -notmatch "[\r\n]" -and $_.Extent.Text -match 'Rename-OwnedFile \$dll'})[0];Assert ([bool]$disable) 'Actual helper disable absent';. ([scriptblock]::Create($disable.Extent.Text));[IO.File]::WriteAllText($dll,'foreign recreated original bytes')
  $block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('$script:Renamed')},$true))[0].Finally;. ([scriptblock]::Create($block.Statements[0].Extent.Text));Assert ($script:Failures -eq 1 -and [IO.File]::ReadAllText($dll) -ceq 'foreign recreated original bytes' -and [IO.File]::ReadAllText($off) -ceq 'original runtime bytes') 'Helper conflict finally did not preserve both files and fail'
 }
 Case 'actual-cache-start-retains-every-probe-and-owned-file-cleanup' {
  Load-Function 'Test-CacheInvalidation.ps1' 'Start-CacheProbe';$probePath=Join-Path $OutDir 'private-cache-probe.exe';$probeFile=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') $probePath;$script:ProbeReceipts=[Collections.Generic.List[object]]::new();$processes=@()
  try{$processes=@(Start-CacheProbe 600;Start-CacheProbe 900;Start-CacheProbe 900);Assert ($ProbeReceipts.Count -eq 3) 'Actual cache starts lost a receipt';foreach($p in $processes){Assert ($p.OwnershipReceipt.Identity.pid -eq $p.Id -and [long]$p.OwnershipReceipt.Identity.creationTimeFileTimeUtc -gt 0 -and $p.OwnershipReceipt.Identity.imagePath -ieq [RooIndustriesValidationOwnership.Native]::Canonical($probePath)) 'Actual cache launch identity absent'}
   $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-CacheInvalidation.ps1'),[ref]$tokens,[ref]$errors);$block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('$script:RegistryBefore')},$true))[0].Finally;. ([scriptblock]::Create($block.Statements[0].Extent.Text));Assert (@($processes|Where-Object {-not$_.HasExited}).Count -eq 0) 'Actual cache finally left an owned process';$cleanup=@($block.Statements|Where-Object {$_.Extent.Text.Contains('Remove-OwnedProbe $probeFile')})[0];Assert ([bool]$cleanup) 'Actual cache owned-file finally absent';. ([scriptblock]::Create($cleanup.Extent.Text));$probeFile=$null;Assert (-not(Test-Path -LiteralPath $probePath)) 'Actual cache finally left its file'
  }finally{foreach($r in $ProbeReceipts){Stop-OwnedProcess $r;$r.process.Dispose()};if($probeFile){Remove-OwnedProbe $probeFile}}
 }
 Case 'actual-cache-ui-failure-then-foreign-field-blocks-native-fallback' {
  Load-Function 'Test-CacheInvalidation.ps1' 'Transparency';$Personalize='Registry::HKEY_CURRENT_USER\'+$private+'\cache-late-foreign';$key=$root.CreateSubKey('cache-late-foreign')
  try{$key.SetValue('EnableTransparency',[int]1,'DWord');Capture-CacheFixtureIntent $key 0;$key.SetValue('EnableTransparency',[int]0,'DWord');$script:LateForeignKey=$key;$script:FixtureUiStarts=0;$script:App=$null;$script:Cleanup=$null;function Start-RooIndustriesApp {$script:FixtureUiStarts++;$script:LateForeignKey.SetValue('EnableTransparency',[int]77,'DWord');throw 'Fixture UI unavailable after a foreign write'};Invoke-CacheFixtureCleanup;Assert ($FixtureUiStarts -eq 1 -and $key.GetValueKind('EnableTransparency') -eq 'DWord' -and $key.GetValue('EnableTransparency') -eq 77) 'Native fallback overwrote the field changed during UI failure'}finally{if($script:RegistryBefore -and $script:RegistryBefore.key){$script:RegistryBefore.key.Dispose()};$script:RegistryBefore=$null;$key.Dispose()}
 }
 Case 'actual-cache-dispatch-guards-refuse-foreign-values' {
  $Personalize='Registry::HKEY_CURRENT_USER\'+$private+'\cache-dispatch';$key=$root.CreateSubKey('cache-dispatch');Load-Function 'Test-CacheInvalidation.ps1' 'Transparency';$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-CacheInvalidation.ps1'),[ref]$tokens,[ref]$errors);$f=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Apply-Reviewed'},$true))[0];$statements=@($f.Body.EndBlock.Statements);$guardIndex=-1;for($i=0;$i -lt $statements.Count;$i++){if($statements[$i] -is [Management.Automation.Language.IfStatementAst] -and $statements[$i].Extent.Text.StartsWith('if ($what -eq')){$guardIndex=$i;break}};Assert ($guardIndex -ge 0) 'Actual cache dispatch guard absent';$dispatch=[scriptblock]::Create($statements[$guardIndex..($guardIndex+1)].Extent.Text -join "`n");$script:FixtureApplyCalls=0;function Invoke-Element {$script:FixtureApplyCalls++};$apply='private fixture'
  try{$key.SetValue('EnableTransparency',[int]1,'DWord');Capture-CacheFixtureIntent $key 0;$key.SetValue('EnableTransparency',[int]77,'DWord');foreach($what in 'apply','restore','cleanup restore'){Refuses {. $dispatch};Assert ($FixtureApplyCalls -eq 0 -and $key.GetValue('EnableTransparency') -eq 77) 'Foreign field reached actual apply dispatch'};$key.SetValue('EnableTransparency',[int]1,'DWord');$what='apply';. $dispatch;Assert ($FixtureApplyCalls -eq 1) 'Original field was refused';$key.SetValue('EnableTransparency',[int]0,'DWord');$what='restore';. $dispatch;Assert ($FixtureApplyCalls -eq 2) 'Expected owned field was refused'}finally{if($script:RegistryBefore -and $script:RegistryBefore.key){$script:RegistryBefore.key.Dispose()};$script:RegistryBefore=$null;$key.Dispose()}
 }
 Case 'environment-original-presence-kind-value' {foreach($kind in 'ExpandString','String','Binary','DWord','QWord','MultiString','None'){$k=$root.CreateSubKey('env-'+$kind);try{$value=switch($kind){'ExpandString'{'%SystemRoot%\before'};'Binary'{[byte[]](1,2,3)};'None'{[byte[]](5,6)};'DWord'{[int]7};'QWord'{[long]8};'MultiString'{[string[]]('first','second')};default{''}};if($kind -in 'Binary','None'){$value=[byte[]]$value};if($kind -eq 'MultiString'){$value=[string[]]$value};$k.SetValue('DOTNET_STARTUP_HOOKS',$value,$kind);$before=Get-OwnedRegistryField $k 'DOTNET_STARTUP_HOOKS';$receipt=Set-OwnedRegistryField $k 'DOTNET_STARTUP_HOOKS' 'planted' 'String';$k.SetValue('foreign','keep','String');Restore-OwnedRegistryField $receipt;Assert ((Get-OwnedRegistryField $k 'DOTNET_STARTUP_HOOKS') -ceq $before) ('Original '+$kind);Assert ($k.GetValue('foreign') -ceq 'keep') 'Foreign sibling lost'}finally{$k.Dispose()}}}
 Case 'registry-unsupported-native-kind-refuses-before-write' {Add-Type -Namespace RooIndustriesUiOwnershipFixture -Name Registry -MemberDefinition '[System.Runtime.InteropServices.DllImport("advapi32.dll",CharSet=System.Runtime.InteropServices.CharSet.Unicode)] public static extern int RegSetValueEx(System.IntPtr h,string n,int reserved,int kind,byte[] data,int count); [System.Runtime.InteropServices.DllImport("advapi32.dll",CharSet=System.Runtime.InteropServices.CharSet.Unicode)] public static extern int RegQueryValueEx(System.IntPtr h,string n,System.IntPtr reserved,out int kind,byte[] data,ref int count);';$k=$root.CreateSubKey('unknown-kind');try{$bytes=[byte[]](1,2,3,4);Assert ([RooIndustriesUiOwnershipFixture.Registry]::RegSetValueEx($k.Handle.DangerousGetHandle(),'DOTNET_STARTUP_HOOKS',0,8,$bytes,4) -eq 0) 'Native private registry seed failed';Refuses {Set-OwnedRegistryField $k 'DOTNET_STARTUP_HOOKS' 'planted' 'String'};$actual=New-Object byte[] 4;$kind=0;$count=4;Assert ([RooIndustriesUiOwnershipFixture.Registry]::RegQueryValueEx($k.Handle.DangerousGetHandle(),'DOTNET_STARTUP_HOOKS',[IntPtr]::Zero,[ref]$kind,$actual,[ref]$count) -eq 0 -and $kind -eq 8 -and ($actual -join ',') -ceq '1,2,3,4') 'Unsupported bytes changed'}finally{$k.Dispose()}}
 Case 'registry-original-reread-ABA-refuses' {$script:RaceKey=$root.CreateSubKey('original-reread');$RaceKey.SetValue('hook','A','String');$script:RaceReads=0;$proxy=[pscustomobject]@{};$proxy|Add-Member ScriptMethod GetValueNames {$script:RaceKey.GetValueNames()};$proxy|Add-Member ScriptMethod GetValueKind {param($Name)$script:RaceKey.GetValueKind($Name)};$proxy|Add-Member ScriptMethod GetValue {param($Name,$Default,$Options)if(++$script:RaceReads -eq 2){$script:RaceKey.SetValue($Name,'B','String');$v=$script:RaceKey.GetValue($Name,$Default,$Options);$script:RaceKey.SetValue($Name,'A','String');return $v};$script:RaceKey.GetValue($Name,$Default,$Options)};$proxy|Add-Member ScriptMethod SetValue {param($Name,$Value,$Kind)$script:RaceKey.SetValue($Name,$Value,$Kind)};$proxy|Add-Member ScriptMethod Flush {$script:RaceKey.Flush()};try{Refuses {Set-OwnedRegistryField $proxy 'hook' 'planted' 'String'};Assert ($RaceKey.GetValue('hook') -ceq 'A') 'ABA capture changed original field'}finally{$RaceKey.Dispose()}}
 Case 'environment-changed-kind-same-text' {$k=$root.CreateSubKey('changed-env');try{$r=Set-OwnedRegistryField $k 'DOTNET_STARTUP_HOOKS' 'planted' 'String';$k.SetValue('DOTNET_STARTUP_HOOKS','planted','ExpandString');Refuses {Restore-OwnedRegistryField $r};Assert ($k.GetValueKind('DOTNET_STARTUP_HOOKS') -eq 'ExpandString') 'Changed kind lost'}finally{$k.Dispose()}}
 Case 'actual-launcher-environment-entry' {Load-Function 'Test-ElevatedLaunchers.ps1' 'Plant-Name';Load-Function 'Test-ElevatedLaunchers.ps1' 'Unplant-Name';$script:plantRegistry=$root.CreateSubKey('entry-env');$script:plantName='DOTNET_STARTUP_HOOKS';$script:plantValue='fixture-plant';$script:Planted=$false;$plantRegistry.SetValue($plantName,'%X%\original','ExpandString');$before=Get-OwnedRegistryField $plantRegistry $plantName;Plant-Name;Unplant-Name;Assert ((Get-OwnedRegistryField $plantRegistry $plantName) -ceq $before) 'Entry did not restore typed field';Plant-Name;$plantRegistry.SetValue($plantName,'foreign','String');Unplant-Name;Assert ($plantRegistry.GetValue($plantName) -ceq 'foreign') 'Entry overwrote foreign field';$plantRegistry.Dispose()}
 Case 'actual-governor-finally-app-failure-restores-environment' {Load-Function 'Test-ElevatedLaunchers.ps1' 'Plant-Name';Load-Function 'Test-ElevatedLaunchers.ps1' 'Unplant-Name';$script:plantRegistry=$root.CreateSubKey('finally-env');$script:plantName='DOTNET_STARTUP_HOOKS';$script:plantValue='fixture-plant';$script:EnvironmentConflict=$false;$script:Planted=$false;$before=Get-OwnedRegistryField $plantRegistry $plantName;Plant-Name;$script:RuleSaved=$false;$probeReceipt=$null;$secondReceipt=$null;$probeFile=$null;function Stop-RooIndustriesApp {throw 'fixture app-close failure'};$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-ElevatedLaunchers.ps1'),[ref]$tokens,[ref]$errors);$block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('Stop-RooIndustriesApp')},$true))[0].Finally;Assert ([bool]$block) 'Actual governor finally not found';. ([scriptblock]::Create($block.Statements.Extent.Text -join "`n"));Assert ((Get-OwnedRegistryField $plantRegistry $plantName) -ceq $before) 'App failure skipped field reversal';$plantRegistry.Dispose()}
 Case 'file-create-refuses-existing' {$path=Join-Path $OutDir 'existing.exe';[IO.File]::WriteAllText($path,'foreign');Refuses {Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') $path};Assert ([IO.File]::ReadAllText($path) -ceq 'foreign') 'Existing bytes overwritten'}
 Case 'file-owned-delete-keeps-sibling' {$path=Join-Path $OutDir 'owned.exe';$r=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') $path;$sibling=Join-Path $OutDir 'foreign.exe';[IO.File]::WriteAllText($sibling,'foreign');Remove-OwnedProbe $r;Assert (-not(Test-Path -LiteralPath $path)) 'Owned file remains';Assert ([IO.File]::ReadAllText($sibling) -ceq 'foreign') 'Sibling lost'}
 Case 'file-substitution-refuses' {$path=Join-Path $OutDir 'substituted.exe';$r=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') $path;$saved=$r.Identity;$r.Dispose();[IO.File]::Move($path,($path+'.original'));[IO.File]::WriteAllText($path,'foreign');Refuses {$opened=Open-OwnedProbe $saved;Remove-OwnedProbe $opened};Assert ([IO.File]::ReadAllText($path) -ceq 'foreign') 'Substitution lost'}
 Case 'process-stale-time-path-and-unowned-name' {$file=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') (Join-Path $OutDir 'RooIndustriesMigrationProbe.exe');$p=Start-Process $file.Identity.path -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;$foreign=Start-Process $file.Identity.path -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;try{$r=New-OwnedProcess $p;$saved=$r.Identity|ConvertTo-Json|ConvertFrom-Json;$saved.creationTimeFileTimeUtc=([long]$saved.creationTimeFileTimeUtc-1).ToString();Stop-OwnedProcessIdentity $saved;$saved=$r.Identity|ConvertTo-Json|ConvertFrom-Json;$other=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') (Join-Path $OutDir 'RooIndustriesOtherProbe.exe');$saved.imagePath=$other.Identity.path;Stop-OwnedProcessIdentity $saved;$saved.imagePath=Join-Path $OutDir 'missing.exe';$code=0;try{Stop-OwnedProcessIdentity $saved}catch{$code=$_.Exception.NativeErrorCode};Assert ($code -eq 2) ('Missing image was not refused with Windows error 2 ('+$code+')');Assert (-not$p.HasExited -and -not$foreign.HasExited) 'Unowned process stopped';Stop-OwnedProcess $r;Assert ($p.WaitForExit(5000) -and -not$foreign.HasExited) 'Exact stop failed';$foreignReceipt=New-OwnedProcess $foreign;Stop-OwnedProcess $foreignReceipt}finally{foreach($proc in @($p,$foreign)){if(-not$proc.HasExited){$proc.Kill()};$proc.Dispose()};Remove-OwnedProbe $other;Remove-OwnedProbe $file}}
 Case 'actual-migration-finally-stale-identity' {Load-Function 'Test-UpgradeMigration.ps1' 'Remove-MigrationProbe';$p=Start-Process (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;try{$r=New-OwnedProcess $p;$script:MigrationProbeIdentity=$r.Identity|ConvertTo-Json|ConvertFrom-Json;$MigrationProbeIdentity.creationTimeFileTimeUtc=([long]$MigrationProbeIdentity.creationTimeFileTimeUtc-1).ToString();$script:MigrationProbe=$null;$script:MigrationFile=$null;$script:MigrationFileIdentity=$null;Remove-MigrationProbe;Assert (-not$p.HasExited) 'Migration stopped reused identity';Stop-OwnedProcess $r}finally{if(-not$p.HasExited){$p.Kill()};$p.Dispose()}}
 Case 'actual-parent-finally-keeps-foreign-resources' {Load-Function 'Invoke-LoadTimes.ps1' 'Report-UnownedLoadTimesResources';$script:ifeoProbe='Registry::HKEY_CURRENT_USER\'+$private+'\private-ifeo';[void]$root.CreateSubKey('private-ifeo');$script:ruleTasksBefore=@();$script:sessionTasksBefore=@();$script:probeDirectory=Join-Path $OutDir 'foreign-parent';[IO.Directory]::CreateDirectory($probeDirectory)|Out-Null;$foreignPath=Join-Path $probeDirectory 'RooIndustriesLauncherProbe.exe';[IO.File]::WriteAllText($foreignPath,'foreign');$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Invoke-LoadTimes.ps1'),[ref]$tokens,[ref]$errors);$block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('Report-UnownedLoadTimesResources')},$true))[0].Finally;Assert ([bool]$block) 'Actual parent finally absent';$out=$OutDir;$taskReceipt=$null;$Uninstall=$false;$Scenario='launchers';$SetupPath=$null;$standalone=@();$appDir=Join-Path $OutDir 'installed';. ([scriptblock]::Create($block.Statements.Extent.Text -join "`n"));Assert ([IO.File]::ReadAllText($foreignPath) -ceq 'foreign') 'Parent removed later foreign file';Assert (Test-Path -LiteralPath $ifeoProbe) 'Parent removed unrelated IFEO'}
 Case 'ifeo-unrelated-values-and-subkeys-survive' {$k=$root.CreateSubKey('ifeo\probe\PerfOptions');try{$r=Set-OwnedRegistryField $k 'CpuPriorityClass' ([int]6) 'DWord';$k.SetValue('foreign','keep','String');[void]$k.CreateSubKey('foreign-child');Restore-OwnedRegistryField $r;Assert (-not($k.GetValueNames() -contains 'CpuPriorityClass')) 'Owned field remains';Assert ($k.GetValue('foreign') -ceq 'keep' -and $k.GetSubKeyNames() -contains 'foreign-child') 'Foreign IFEO content lost'}finally{$k.Dispose()}}
 Case 'actual-launcher-session-finally-keeps-foreign-ifeo-and-journal' {$script:ifeo='Registry::HKEY_CURRENT_USER\'+$private+'\session-ifeo';$k=$root.CreateSubKey('session-ifeo');$k.SetValue('foreign','keep','String');$k.Dispose();$script:SessionStopped=$true;$script:SessionRoot=$null;$script:ExpectedSessionRoot=$null;$script:SessionTask=$null;$script:Planted=$false;$sessionLauncherReceipt=$null;$sessionLauncherFile=$null;$sessionGameFile=$null;$script:PreviewDir=Join-Path $OutDir 'game-session-foreign-journal';[IO.Directory]::CreateDirectory($PreviewDir)|Out-Null;[IO.File]::WriteAllText((Join-Path $PreviewDir 'foreign.txt'),'keep');$script:StartedSessionDir=$null;$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-ElevatedLaunchers.ps1'),[ref]$tokens,[ref]$errors);$block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('$recoverRoot =')},$true))[0].Finally;Assert ([bool]$block) 'Actual session finally absent';. ([scriptblock]::Create($block.Statements.Extent.Text -join "`n"));$k=$root.OpenSubKey('session-ifeo');try{Assert ($k.GetValue('foreign') -ceq 'keep') 'Session finally lost unrelated IFEO value'}finally{$k.Dispose()};Assert ([IO.File]::ReadAllText((Join-Path $PreviewDir 'foreign.txt')) -ceq 'keep') 'Session finally lost foreign journal bytes'}
 Case 'actual-app-stop-keeps-unowned-wildcard-process' {Load-Function 'Test-ElevatedLaunchers.ps1' 'Stop-RooIndustriesApp';$file=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') (Join-Path $OutDir 'RooIndustries.OptimizationSuite.Foreign.exe');$foreign=Start-Process $file.Identity.path -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;$owned=Start-Process (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;try{$foreignReceipt=New-OwnedProcess $foreign;$script:AppReceipt=New-OwnedProcess $owned;$script:App=[pscustomobject]@{HasExited=$false};$App|Add-Member ScriptMethod CloseMainWindow {$false};$App|Add-Member ScriptMethod WaitForExit {param($Milliseconds)$false};function Child-Rows {return @()};Refuses {Stop-RooIndustriesApp};Assert ($owned.HasExited -and -not$foreign.HasExited) 'App stop killed unowned wildcard match';Stop-OwnedProcess $foreignReceipt}finally{foreach($proc in @($owned,$foreign)){if(-not$proc.HasExited){$proc.Kill()};$proc.Dispose()};Remove-OwnedProbe $file}}
 Case 'actual-migration-conflicting-receipt-fields-refuse' {Load-Function 'Test-UpgradeMigration.ps1' 'Read-MigrationProbeOwnership';$file=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') (Join-Path $OutDir 'migration-fields.exe');$script:ProbePath=$file.Identity.path;$p=Start-Process $ProbePath -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;try{$r=New-OwnedProcess $p;$valid=[pscustomobject]@{probeId=$p.Id;probeIdentity=$r.Identity;probeFileIdentity=$file.Identity};foreach($field in 'pid','file','image'){$bad=$valid|ConvertTo-Json -Depth 10|ConvertFrom-Json;switch($field){'pid'{$bad.probeId++};'file'{$bad.probeFileIdentity.path=Join-Path $OutDir 'foreign.exe'};'image'{$bad.probeIdentity.imagePath=[RooIndustriesValidationOwnership.Native]::Canonical((Join-Path ([Environment]::SystemDirectory) 'PING.EXE'))}};Refuses {Read-MigrationProbeOwnership $bad};Assert (-not$p.HasExited) 'Receipt refusal stopped process'};Assert ((Read-MigrationProbeOwnership $valid).probeIdentity.creationTimeFileTimeUtc -ceq $r.Identity.creationTimeFileTimeUtc) 'Valid receipt refused';Stop-OwnedProcess $r}finally{if(-not$p.HasExited){$p.Kill()};$p.Dispose();Remove-OwnedProbe $file}}
 Case 'actual-migration-cross-stage-owned-stop-and-file' {Load-Function 'Test-UpgradeMigration.ps1' 'Remove-MigrationProbe';$file=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') (Join-Path $OutDir 'cross-stage.exe');$p=Start-Process $file.Identity.path -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;try{$r=New-OwnedProcess $p;$script:MigrationProbeIdentity=$r.Identity|ConvertTo-Json|ConvertFrom-Json;$script:MigrationProbe=$null;$script:MigrationFileIdentity=$file.Identity|ConvertTo-Json|ConvertFrom-Json;$file.Dispose();$script:MigrationFile=$null;Remove-MigrationProbe;Assert ($p.HasExited -and -not(Test-Path -LiteralPath $MigrationFileIdentity.path)) 'Cross-stage receipt cleanup failed'}finally{if(-not$p.HasExited){$p.Kill()};$p.Dispose();$file.Dispose()}}
 Case 'task-changed-action-and-preexisting-refuse' {$name='RooIndustries_UiOwnership_'+[Guid]::NewGuid().ToString('N');$fixtureTasks.Add($name);$script:FixtureTaskName=$name;$service=New-Object -ComObject Schedule.Service;$service.Connect();$folder=$service.GetFolder('\');$d=$service.NewTask(0);$d.RegistrationInfo.Description='owned-fixture';$d.Principal.UserId='S-1-5-18';$d.Principal.LogonType=5;$d.Settings.Enabled=$false;$d.Actions.Create(0).Path=Join-Path ([Environment]::SystemDirectory) 'PING.EXE';Assert-OwnedTaskAbsent $name '\';$registered=$folder.RegisterTaskDefinition($name,$d,2,'S-1-5-18',$null,5,$null);try{$receipt=Get-OwnedTaskReceipt $name '\';$d.Actions.Item(1).Path=Join-Path ([Environment]::SystemDirectory) 'cmd.exe';[void]$folder.RegisterTaskDefinition($name,$d,4,'S-1-5-18',$null,5,$null);Refuses {Remove-OwnedTask $receipt};Load-Function 'Test-ElevatedLaunchers.ps1' 'Invoke-LauncherSessionCleanup';$script:SessionTaskReceipt=$receipt;$script:ExpectedSessionRoot='private-fixture';$script:FixtureSessionInvocations=0;function Run-Script {$script:FixtureSessionInvocations++;throw 'Product invocation forbidden in fixture'};Refuses {Invoke-LauncherSessionCleanup 'private-fixture' 'Stop'};Assert ($FixtureSessionInvocations -eq 0) 'Changed task reached product cleanup';Assert ($folder.GetTask($name).Definition.Actions.Item(1).Path -like '*cmd.exe') 'Changed task removed';Refuses {Assert-OwnedTaskAbsent $name '\'}}finally{$folder.DeleteTask($name,0)}}
 Case 'actual-environment-control-entry-private-task-and-file' {. (Join-Path $Source 'LauncherChecks.Common.ps1');Load-Function 'Test-ElevatedLaunchers.ps1' 'WaitFor';Load-Function 'Test-ElevatedLaunchers.ps1' 'Test-Inheritance';function Check([bool]$Passed,[string]$Name,[string]$Detail){Assert $Passed ($Name+' '+$Detail)};$system=[Environment]::SystemDirectory;$plantName='SystemRoot';$path=Join-Path $OutDir 'private-control.exe';$name='RooIndustries_UiOwnership_'+[Guid]::NewGuid().ToString('N');$fixtureTasks.Add($name);Test-Inheritance $path $name 'S-1-5-18' 5;Assert (-not(Test-Path -LiteralPath $path)) 'Actual control left its owned executable';Assert-OwnedTaskAbsent $name;Assert $script:EnvironmentInherited 'Private control did not read its actual process environment'}
 Case 'task-create-only-and-exact-delete' {$name='RooIndustries_UiOwnership_'+[Guid]::NewGuid().ToString('N');$fixtureTasks.Add($name);$receipt=Register-OwnedProbeTask $name (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') '-n 1 127.0.0.1' $OutDir 'S-1-5-18' 5 5;try{Refuses {Register-OwnedProbeTask $name (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') '/c exit 0' $OutDir 'S-1-5-18' 5 5};Assert-OwnedTaskUnchanged $receipt;Remove-OwnedTask $receipt;Assert-OwnedTaskAbsent $name}finally{try{Remove-OwnedTask $receipt}catch{}}}

 Case 'actual-final-ui-app-entry-functions-preserve-foreign' {
  $file=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') (Join-Path $OutDir 'RooIndustries.OptimizationSuite.App.exe');$foreign=Start-Process $file.Identity.path -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;$foreignReceipt=New-OwnedProcess $foreign
  try{foreach($entry in @(@('Test-HelperStart.ps1','Start-RooIndustriesApp','Stop-RooIndustriesApp'),@('Test-HardwareAge.ps1','Start-RooIndustriesApp','Stop-RooIndustriesApp'),@('Test-ModesAndErrors.ps1','Start-RooIndustriesApp','Stop-RooIndustriesApp'),@('Test-CacheInvalidation.ps1','Start-RooIndustriesApp','Stop-RooIndustriesApp'),@('Measure-AppLoadTimes.ps1','Start-App','Stop-App'),@('../Governor/Capture-GovernorUi.ps1','Start-GovernorCaptureApp','Stop-GovernorCaptureApp'))){
   Load-Function $entry[0] $entry[1];Load-Function $entry[0] $entry[2];$owned=Start-Process $file.Identity.path -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru
   try{$script:AppReceipt=New-OwnedProcess $owned;$script:App=[pscustomobject]@{HasExited=$false};$App|Add-Member ScriptMethod CloseMainWindow {$false};$App|Add-Member ScriptMethod WaitForExit {param($Milliseconds)$false};function Child-Rows {return @()};function Get-Descendants {return @()};$Exe=$file.Identity.path;Refuses {& $entry[2]};Assert ($owned.HasExited -and -not$foreign.HasExited) ('Foreign killed '+$entry[0]);$script:App=$null;$script:AppReceipt=$null;Refuses {& $entry[1]};Assert (-not$foreign.HasExited) ('Start killed foreign '+$entry[0]);Log ('PASS exact entry '+$entry[0])}finally{if(-not$owned.HasExited){Stop-OwnedProcess (New-OwnedProcess $owned)};$owned.Dispose()}
  }}finally{Stop-OwnedProcess $foreignReceipt;$foreign.Dispose();Remove-OwnedProbe $file}
 }
 Case 'actual-secondary-app-cleanup-preserves-first-and-foreign' {
  Load-Function 'Test-ModesAndErrors.ps1' 'Stop-SecondaryApps';$processes=@(1..4|ForEach-Object {Start-Process (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru});$receipts=@($processes|ForEach-Object {New-OwnedProcess $_})
  try{$script:SecondaryAppReceipts=@($receipts[1],$receipts[2]);Stop-SecondaryApps;Assert (-not$processes[0].HasExited -and $processes[1].HasExited -and $processes[2].HasExited -and -not$processes[3].HasExited) 'Secondary cleanup crossed ownership'}finally{foreach($receipt in $receipts){Stop-OwnedProcess $receipt;$receipt.process.Dispose()}}
 }
 Case 'actual-helper-native-suspended-captures-before-resume' {
  $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-HelperStart.ps1'),[ref]$tokens,[ref]$errors);$literal=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.StringConstantExpressionAst] -and $n.Value.Contains('public static class HelperStartEnv')},$true))[0];Assert ([bool]$literal) 'Native suspended code absent';Add-Type $literal.Value;Load-Function 'Test-HelperStart.ps1' 'Start-SuspendedRooIndustriesApp';Load-Function 'Test-HelperStart.ps1' 'Stop-RooIndustriesApp';$Exe=Join-Path ([Environment]::SystemDirectory) 'PING.EXE';$script:App=$null;$script:AppReceipt=$null
  try{$id=Start-SuspendedRooIndustriesApp;Assert ($AppReceipt.Identity.pid -eq $id -and [long]$AppReceipt.Identity.creationTimeFileTimeUtc -gt 0 -and -not$App.HasExited) 'Suspended identity was not retained';Assert ($AppReceipt.Identity.imagePath -ieq [RooIndustriesValidationOwnership.Native]::Canonical($Exe)) 'Suspended image differs';Stop-OwnedProcess $AppReceipt;Assert ($App.WaitForExit(5000)) 'Suspended owned process survives'}finally{[HelperStartEnv]::Resume();if($AppReceipt){Stop-OwnedProcess $AppReceipt};if($App){$App.Dispose()}}
 }
 Case 'actual-parent-report-distinguishes-completed-migration-receipts' {
  Load-Function 'Invoke-LoadTimes.ps1' 'Report-UnownedLoadTimesResources';$name='RooIndustries_UiOwnership_ProcessRules_'+[Guid]::NewGuid().ToString('N');$fixtureTasks.Add($name);$task=Register-OwnedProbeTask $name (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') '-n 1 127.0.0.1' $OutDir 'S-1-5-18' 5 5;$file=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') (Join-Path $OutDir 'RooIndustries.OptimizationSuite.Worker.exe');$worker=Start-Process $file.Identity.path -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;$receipt=New-OwnedProcess $worker
  try{$script:FixtureReportTask=[pscustomobject]@{TaskName=$name;TaskPath='\'};function Get-ScheduledTask {return $script:FixtureReportTask};$script:probeDirectory=Join-Path $OutDir 'empty';$script:ifeoProbe=Join-Path $OutDir 'missing-ifeo';$script:appDir=$OutDir;$script:ruleTasksBefore=@();$script:sessionTasksBefore=@();$script:Scenario='migration-before';$script:ChildCompleted=$true;$script:PersistentResources=[pscustomobject]@{scenario='migration-before';tasks=@($task);processes=@($receipt.Identity)};$report=@(Report-UnownedLoadTimesResources);Assert (@($report|Where-Object {$_ -like '*CLEANUP NEEDED*'}).Count -eq 0) ('Expected migration output warned '+($report -join ';'));$script:Scenario='migration-timer-on';$script:PersistentResources.scenario='migration-timer-on';$report=@(Report-UnownedLoadTimesResources);Assert (@($report|Where-Object {$_ -like '*CLEANUP NEEDED*'}).Count -eq 0) 'Expected timer output warned';$script:ChildCompleted=$false;$report=@(Report-UnownedLoadTimesResources);Assert (@($report|Where-Object {$_ -like '*CLEANUP NEEDED*'}).Count -ge 2) 'Failed child outputs not reported';$script:ChildCompleted=$true;$script:PersistentResources=$null;$report=@(Report-UnownedLoadTimesResources);Assert (@($report|Where-Object {$_ -like '*CLEANUP NEEDED*'}).Count -ge 2) 'Unknown child outputs not reported';Assert (-not$worker.HasExited) 'Diagnostic report stopped worker'}finally{Remove-Item Function:Get-ScheduledTask -ErrorAction SilentlyContinue;Stop-OwnedProcess $receipt;$worker.Dispose();Remove-OwnedProbe $file;Remove-OwnedTask $task}
 }

 Case 'actual-parent-report-keeps-only-the-governor-worker-from-before' {
  foreach($function in 'Get-GovernorWorkerKey','Report-UnownedLoadTimesResources'){Load-Function 'Invoke-LoadTimes.ps1' $function}
  function Get-ScheduledTask {}
  $script:probeDirectory=Join-Path $OutDir 'empty'
  $script:ifeoProbe=Join-Path $OutDir 'missing-ifeo'
  $script:appDir=$OutDir
  $script:Scenario='launchers-session'
  $script:PersistentResources=$null
  $script:ruleTasksBefore=@()
  $script:sessionTasksBefore=@()
  $file=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') (Join-Path $OutDir 'Optimizer.Host.exe')
  $hosts=@()
  try{
   foreach($arguments in '/d /k rem policy-run before','/d /k rem "policy-run" before','/d /k rem "policy-run" after','/d /k rem run before','/d /k rem policy-runner "C:\my policy-run rules\before.json"'){
    $hosts+=New-OwnedProcess (Start-Process $file.Identity.path -ArgumentList $arguments -WindowStyle Hidden -PassThru)
   }
   $before=@(foreach($index in 0,1,3,4){Get-CimInstance Win32_Process -Filter ('ProcessId='+$hosts[$index].Identity.pid)})
   $script:governorsBefore=@($before|ForEach-Object {Get-GovernorWorkerKey $_})
   $report=(@(Report-UnownedLoadTimesResources) -join ';')
   $reported=@($hosts|ForEach-Object {$report.Contains('retained installed process '+$_.Identity.pid+' ')}) -join ' '
   Assert ($reported -ceq 'False False True True True') ('Only the two governor workers from before may go unreported: '+$reported+' '+$report)
  }finally{foreach($item in $hosts){Stop-OwnedProcess $item};Remove-OwnedProbe $file;$file.Dispose()}
 }

 Case 'app-check-skips-only-ended-processes' {
  function Get-Process {[pscustomobject]@{HasExited=$ended}}
  $ended=$true;Assert-NoUnownedAppProcess
  $ended=$false;Refuses {Assert-NoUnownedAppProcess}
  foreach($entry in @('Test-ElevatedLaunchers.ps1',1),@('Invoke-LoadTimes.ps1',2),@('Test-UpgradeMigration.ps1',1)){
   $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source $entry[0]),[ref]$tokens,[ref]$errors)
   $checks=@($ast.FindAll({param($n)$n.GetType().Name -in 'PipelineAst','IfStatementAst' -and $n.Extent.Text -match '^(Assert-NoUnownedAppProcess$|if \(@\(Get-Process RooIndustries\.OptimizationSuite\.(\*|App) )'},$true))
   Assert ($checks.Count -eq $entry[1]) ('App checks in '+$entry[0]+': '+$checks.Count)
   foreach($check in $checks){
    $ended=$true;. ([scriptblock]::Create($check.Extent.Text))
    $ended=$false;Refuses {. ([scriptblock]::Create($check.Extent.Text))}
   }
  }
 }

 Case 'actual-session-cleanup-refuses-changed-ifeo-fields' {
  Load-Function 'Test-ElevatedLaunchers.ps1' 'Get-LauncherIfeoFields';Load-Function 'Test-ElevatedLaunchers.ps1' 'Invoke-LauncherSessionCleanup';$name='RooIndustries_UiOwnership_'+[Guid]::NewGuid().ToString('N');$fixtureTasks.Add($name);$script:SessionTaskReceipt=Register-OwnedProbeTask $name (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') '-n 1 127.0.0.1' $OutDir 'S-1-5-18' 5 5;$script:ExpectedSessionRoot='private-session-fields';$script:ifeo='Registry::HKEY_CURRENT_USER\'+$private+'\guarded-ifeo';$k=$root.CreateSubKey('guarded-ifeo\PerfOptions');$script:SessionIfeoBefore=Get-LauncherIfeoFields;$k.SetValue('CpuPriorityClass',[int]6,'DWord');$k.SetValue('IoPriority',[int]2,'DWord');$k.SetValue('PagePriority',[int]5,'DWord');$script:SessionIfeoAfter=Get-LauncherIfeoFields;$k.SetValue('foreign','keep','String');[void]$k.CreateSubKey('foreign-child');$k.SetValue('CpuPriorityClass',[int]77,'DWord');$script:FixtureSessionInvocations=0;function Run-Script {$script:FixtureSessionInvocations++;return [pscustomobject]@{exit=0}}
  try{Refuses {Invoke-LauncherSessionCleanup 'private-session-fields' 'Stop'};Refuses {Invoke-LauncherSessionCleanup 'private-session-fields' 'Recover'};Assert ($FixtureSessionInvocations -eq 0 -and $k.GetValue('CpuPriorityClass') -eq 77 -and $k.GetValue('foreign') -ceq 'keep' -and $k.GetSubKeyNames() -contains 'foreign-child') 'Changed IFEO reached destructive product cleanup';$k.SetValue('CpuPriorityClass',[int]6,'DWord');Invoke-LauncherSessionCleanup 'private-session-fields' 'Stop'|Out-Null;Assert ($FixtureSessionInvocations -eq 1 -and $k.GetValue('foreign') -ceq 'keep') 'Unrelated sibling blocked or changed the field guard'}finally{$k.Dispose();Remove-OwnedTask $SessionTaskReceipt}
 }
 Case 'actual-session-finally-completed-evidence-is-not-orphaned' {
  $script:SessionStopped=$true;$script:SessionRoot=$null;$script:ExpectedSessionRoot=$null;$script:SessionTask=$null;$script:Planted=$false;$sessionLauncherReceipt=$null;$sessionLauncherFile=$null;$sessionGameFile=$null;$script:PreviewDir=Join-Path $OutDir 'completed-session-journal';[IO.Directory]::CreateDirectory($PreviewDir)|Out-Null;$script:StartedSessionDir=$null;$script:ifeo=Join-Path $OutDir 'absent-ifeo';$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'Test-ElevatedLaunchers.ps1'),[ref]$tokens,[ref]$errors);$block=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains('$recoverRoot =')},$true))[0].Finally;$script:FixtureSessionLogs=[Collections.Generic.List[string]]::new();function Log([string]$Text){$script:FixtureSessionLogs.Add($Text)}
  . ([scriptblock]::Create($block.Statements.Extent.Text -join "`n"));Assert (@($FixtureSessionLogs|Where-Object {$_ -like '*CLEANUP NEEDED*'}).Count -eq 0) 'Completed evidence falsely orphaned';$script:SessionStopped=$false;. ([scriptblock]::Create($block.Statements.Extent.Text -join "`n"));Assert (@($FixtureSessionLogs|Where-Object {$_ -like '*CLEANUP NEEDED*'}).Count -gt 0) 'Failed evidence not reported';Assert (Test-Path -LiteralPath $PreviewDir) 'Evidence deleted';function Log([string]$Text){Add-Content -LiteralPath (Join-Path $OutDir 'entry-path.log') -Value $Text}
 }

 Case 'process-already-exited-second-instance-is-idempotent' {
  $p=Start-Process (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n','1','127.0.0.1' -WindowStyle Hidden -PassThru;$foreign=Start-Process (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;$foreignReceipt=New-OwnedProcess $foreign
  try{Assert ($p.WaitForExit(10000)) 'Second instance did not exit';$receipt=New-OwnedProcess $p;Stop-OwnedProcess $receipt;Assert (-not$foreign.HasExited) 'Exited receipt stopped foreign process'}finally{if(-not$p.HasExited){Stop-OwnedProcess (New-OwnedProcess $p)};Stop-OwnedProcess $foreignReceipt;$p.Dispose();$foreign.Dispose()}
 }
 Case 'actual-parent-done-before-zero-exit' { Test-ParentCompletion 0 }
 Case 'actual-parent-done-before-nonzero-exit' { Test-ParentCompletion 1 }
 Case 'actual-parent-done-with-completed-nonzero-exit' { Test-ParentCompletion 1 -AlreadyFinished }
 Case 'actual-app-stop-drains-installed-helper' {
  Load-Function 'Invoke-LoadTimes.ps1' 'Report-UnownedLoadTimesResources'
  $compiled=Join-Path $OutDir 'drain-fixture.exe'
  Add-Type -TypeDefinition 'using System;using System.Diagnostics;using System.IO;using System.Threading;public static class RooIndustriesDrainFixture{public static int Main(string[] a){var done=new EventWaitHandle(false,EventResetMode.ManualReset,a[1]);if(a[0]=="app"){new EventWaitHandle(false,EventResetMode.ManualReset,a[1]+"-go").WaitOne();string root=Path.GetDirectoryName(Path.GetDirectoryName(Process.GetCurrentProcess().MainModule.FileName));Process.Start(new ProcessStartInfo(Path.Combine(root,@"backend\bin\optimizer\Optimizer.Host.exe"),"helper "+a[1]+" "+a[2]){UseShellExecute=false});for(int i=0;i<300&&!File.Exists(a[2]);i++)Thread.Sleep(100);return 0;}File.WriteAllText(a[2]+".tmp",Process.GetCurrentProcess().Id.ToString());File.Move(a[2]+".tmp",a[2]);done.WaitOne();return 0;}}' -OutputAssembly $compiled -OutputType ConsoleApplication
  Add-Type -TypeDefinition 'public static class RooIndustriesDrainRelease{public static void After(System.Threading.EventWaitHandle e,int ms){var t=new System.Threading.Thread(()=>{System.Threading.Thread.Sleep(ms);e.Set();});t.IsBackground=true;t.Start();}}'
  $appDir=Join-Path $OutDir 'installed';$probeDirectory=Join-Path $OutDir 'drain-probes';$ifeoProbe='Registry::HKEY_CURRENT_USER\'+$private+'\drain-ifeo';$ruleTasksBefore=@();$sessionTasksBefore=@();$script:HandoffContext=$null;$script:ChildCompleted=$false;$Scenario='loadtimes'
  foreach($d in @("$appDir\app","$appDir\backend\bin\optimizer",$probeDirectory)){[IO.Directory]::CreateDirectory($d)|Out-Null}
  $appCopy=$null;$hostCopy=$null
  $names=@{};$events=@{};foreach($n in 'released','held','unrelated'){$names[$n]='RooIndustriesDrain-'+[Guid]::NewGuid().ToString('N');foreach($suffix in '','-go'){$events[$n+$suffix]=[Threading.EventWaitHandle]::new($false,'ManualReset',$names[$n]+$suffix)}}
  $processes=[Collections.Generic.List[object]]::new()
  function Start-DrainFixture([string]$Path,[string]$Arguments){$info=[Diagnostics.ProcessStartInfo]::new($Path,$Arguments);$info.UseShellExecute=$false;$info.CreateNoWindow=$true;[Diagnostics.Process]::Start($info)}
  function Start-DrainApp([string]$Kind){
   $ready=Join-Path $OutDir ($Kind+'.ready')
   $app=Start-DrainFixture $appCopy.path ('app '+$names[$Kind]+' "'+$ready+'"');$receipt=New-OwnedAppProcess $app;Assert ($null -ne $receipt) ('Fixture app exited before its receipt: '+$Kind+', exit code '+$app.ExitCode);$processes.Add($receipt);$events[$Kind+'-go'].Set()|Out-Null
   for($i=0;$i -lt 300 -and -not(Test-Path -LiteralPath $ready);$i++){Start-Sleep -Milliseconds 100}
   Assert ($app.WaitForExit(30000)) ('Fixture app did not exit after its helper became ready: '+$Kind)
   Assert (Test-Path -LiteralPath $ready) ('Helper never became ready: '+$Kind+', app exit code '+$app.ExitCode+', processes ever in the app job '+$receipt.tree.Started())
   $helper=Get-Process -Id ([int][IO.File]::ReadAllText($ready));$helperReceipt=New-OwnedProcess $helper;$processes.Add($helperReceipt)
   Assert (-not$helper.HasExited -and $helperReceipt.Identity.imagePath -like '*\installed\backend\bin\optimizer\Optimizer.Host.exe') ('Helper did not outlive its app: '+$Kind)
   [pscustomobject]@{app=$app;receipt=$receipt;helper=$helper;helperReceipt=$helperReceipt}
  }
  try{
   $file=Copy-OwnedProbe $compiled "$appDir\app\RooIndustries.OptimizationSuite.App.exe";$appCopy=$file.Identity;$file.Dispose();$file=Copy-OwnedProbe $compiled "$appDir\backend\bin\optimizer\Optimizer.Host.exe";$hostCopy=$file.Identity;$file.Dispose()
   $unrelated=Start-DrainFixture $hostCopy.path ('helper '+$names['unrelated']+' "'+(Join-Path $OutDir 'unrelated.ready')+'"');$unrelatedReceipt=New-OwnedProcess $unrelated;Assert ($null -ne $unrelatedReceipt) ('Unrelated fixture exited before its receipt, exit code '+$unrelated.ExitCode);$processes.Add($unrelatedReceipt)
   $run=Start-DrainApp 'released'
   [RooIndustriesDrainRelease]::After($events['released'],3000)
   Stop-OwnedValidationApp $run.app $run.receipt
   Assert $run.helper.HasExited 'Shared app stop returned before the installed helper exited'
   $lines=@(Report-UnownedLoadTimesResources)
   Assert (-not@($lines|Where-Object {$_ -like "*retained installed process $($run.helper.Id) *"}).Count) 'Scan reported the drained helper as retained'
   Assert (@($lines|Where-Object {$_ -like "*retained installed process $($unrelated.Id) *"}).Count -eq 1 -and -not$unrelated.HasExited) 'Unrelated same-name process was not reported or did not survive'
   $run=Start-DrainApp 'held';$clock=[Diagnostics.Stopwatch]::StartNew();$message=$null
   try{Stop-OwnedValidationApp $run.app $run.receipt}catch{$message=$_.Exception.Message}
   Assert ($message -and $message.Contains('CLEANUP NEEDED') -and $message.Contains('"pid":'+$run.helper.Id) -and $message.Contains($run.helperReceipt.Identity.creationTimeFileTimeUtc) -and $clock.ElapsedMilliseconds -ge 59000 -and -not$run.helper.HasExited) 'Held helper past the drain budget was not named'
   Assert ($message -and $message.Contains('"commandLine":"') -and $message.Contains('helper '+$names['held'])) 'Retained helper entry lacks its command line'
   Assert (-not$unrelated.HasExited) 'Drain stopped the unrelated same-name process'
  }finally{foreach($e in $events.Values){$e.Set()|Out-Null};foreach($r in $processes){Stop-OwnedProcess $r};foreach($e in $events.Values){$e.Dispose()};foreach($copy in $appCopy,$hostCopy){if($copy){$file=Open-OwnedProbe $copy;try{Remove-OwnedProbe $file}finally{$file.Dispose()}}}}
 }
 Case 'drain-decides-every-member-state' {
  $orderRoot=Join-Path $OutDir 'drain-order';[IO.Directory]::CreateDirectory("$orderRoot\bin")|Out-Null
  $file=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') "$orderRoot\bin\RooIndustriesDrainOrder.exe";$members=[Collections.Generic.List[object]]::new();$calls=@{exiting=0;reused=0}
  function Start-OrderMember{$p=Start-Process $file.Identity.path -ArgumentList '-n','300','127.0.0.1' -WindowStyle Hidden -PassThru;$r=New-OwnedAppProcess $p;Assert ($null -ne $r) 'Drain order member exited before its receipt';$members.Add($r);$r}
  try{
   $live=Start-OrderMember;$left=@($live.tree.Drain(1500))
   Assert ($left.Count -eq 1 -and $left[0].pid -eq $live.Identity.pid -and $left[0].creationTimeFileTimeUtc -eq $live.Identity.creationTimeFileTimeUtc -and -not$left[0].error) ('live: '+(ConvertTo-Json -InputObject $left -Compress))
   $gone=Start-OrderMember;$gone.tree.Refusing=[Func[string,int,int]]{param($call,$id)if($call -eq 'OpenProcess' -and $id -eq $gone.Identity.pid){Stop-OwnedProcess $gone|Out-Null};0}
   $left=@($gone.tree.Drain(30000));Assert ($left.Count -eq 0) ('exited and gone: '+(ConvertTo-Json -InputObject $left -Compress))
   $exiting=Start-OrderMember;$exiting.tree.Refusing=[Func[string,int,int]]{param($call,$id)if($call -ne 'OpenProcess' -or $id -ne $exiting.Identity.pid){0}else{$calls.exiting++;if($calls.exiting -eq 2){Stop-OwnedProcess $exiting|Out-Null};if($calls.exiting -gt 2){0}else{5}}}
   $clock=[Diagnostics.Stopwatch]::StartNew();$left=@($exiting.tree.Drain(30000));Assert ($left.Count -eq 0 -and $calls.exiting -ge 2 -and $clock.ElapsedMilliseconds -lt 30000) ('refusing while it exits: calls '+$calls.exiting+', '+(ConvertTo-Json -InputObject $left -Compress))
   $reused=Start-OrderMember;$reused.tree.Refusing=[Func[string,int,int]]{param($call,$id)if($call -ne 'OpenProcess' -or $id -ne $reused.Identity.pid){0}else{$calls.reused++;if(-not$reused.process.HasExited){Stop-OwnedProcess $reused|Out-Null};5}}
   $clock.Restart();$left=@($reused.tree.Drain(30000));Assert ($left.Count -eq 0 -and $calls.reused -eq 1 -and $clock.ElapsedMilliseconds -lt 30000) ('reused by a refusing process: calls '+$calls.reused+', '+(ConvertTo-Json -InputObject $left -Compress))
   $stuck=Start-OrderMember;$stuck.tree.Refusing=[Func[string,int,int]]{param($call,$id)if($call -eq 'OpenProcess' -and $id -eq $stuck.Identity.pid){5}else{0}}
   $clock.Restart();$left=@($stuck.tree.Drain(1500))
   Assert ($left.Count -eq 1 -and $left[0].pid -eq $stuck.Identity.pid -and $left[0].error -like ('OpenProcess failed for PID '+$stuck.Identity.pid+' with Win32 error 5:*') -and $left[0].imageName -eq 'RooIndustriesDrainOrder' -and $clock.ElapsedMilliseconds -ge 1500 -and -not$stuck.process.HasExited) ('still listed and refusing at the budget end: '+(ConvertTo-Json -InputObject $left -Compress))
   foreach($query in 'OpenProcess','IsProcessInJob','QueryFullProcessImageName','CreateFile','GetProcessTimes'){
    $member=Start-OrderMember;$calls.refused=0
    $member.tree.Refusing=[Func[string,int,int]]{param($call,$id)if($call -ne $query -or $id -ne $member.Identity.pid){0}else{$calls.refused++;if($calls.refused -gt 3){0}else{5}}}
    $clock.Restart();$left=@($member.tree.Drain(1500))
    Assert ($left.Count -eq 1 -and $left[0].pid -eq $member.Identity.pid -and $left[0].creationTimeFileTimeUtc -eq $member.Identity.creationTimeFileTimeUtc -and $left[0].imagePath -eq $member.Identity.imagePath -and -not$left[0].error -and $calls.refused -eq 4 -and $clock.ElapsedMilliseconds -ge 1500) ($query+' refusal that clears before the budget end: calls '+$calls.refused+', '+(ConvertTo-Json -InputObject $left -Compress))
    $member.tree.Refusing=[Func[string,int,int]]{param($call,$id)if($call -eq $query -and $id -eq $member.Identity.pid){5}else{0}}
    $clock.Restart();$left=@($member.tree.Drain(1500))
    Assert ($left.Count -eq 1 -and $left[0].pid -eq $member.Identity.pid -and $left[0].error -like ($query+' failed for PID '+$member.Identity.pid+' with Win32 error 5:*') -and $left[0].imageName -eq 'RooIndustriesDrainOrder' -and -not$left[0].creationTimeFileTimeUtc -and $clock.ElapsedMilliseconds -ge 1500 -and -not$member.process.HasExited) ($query+' still refusing at the budget end: '+(ConvertTo-Json -InputObject $left -Compress))
   }
  }finally{foreach($r in $members){Stop-OwnedProcess $r};Remove-OwnedProbe $file}
 }
 Case 'entry-wiring-has-no-broad-cleanup' {foreach($f in 'Invoke-LoadTimes.ps1','Test-UpgradeMigration.ps1','Test-ElevatedLaunchers.ps1','Test-HelperStart.ps1','Test-HardwareAge.ps1','Test-ModesAndErrors.ps1','Test-CacheInvalidation.ps1','Measure-AppLoadTimes.ps1','../Governor/Capture-GovernorUi.ps1'){$text=[IO.File]::ReadAllText((Join-Path $Source $f));Assert ($text -notmatch 'Get-Process RooIndustries[^\r\n]+Stop-Process|Remove-Item[^\r\n]+\$ifeo[^\r\n]+-Recurse') ('Broad cleanup '+$f);Assert ($text.Contains('CleanupOwnership.Common.ps1')) ('Helper disconnected '+$f)};$text=[IO.File]::ReadAllText((Join-Path $Source 'Test-UpgradeMigration.ps1'));Assert ($text.Contains('creationTimeFileTimeUtc') -and $text.Contains('Remove-MigrationProbe')) 'Migration persisted receipt absent'}
} finally {
 $root.Dispose();[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($private,$false)
 $leftoverKey=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($private);$registryLeft=($null -ne $leftoverKey);if($leftoverKey){$leftoverKey.Dispose()};$tasksLeft=@(foreach($name in $fixtureTasks){Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue});$processesLeft=@(Get-CimInstance Win32_Process -ErrorAction Stop|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($OutDir+'\',[StringComparison]::OrdinalIgnoreCase)});$after=Guard;$sha=[Security.Cryptography.SHA256]::Create();try{$beforeHash=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($guardBefore))).Replace('-','');$afterHash=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($after))).Replace('-','')}finally{$sha.Dispose()};$software=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software');try{$statePresent=$software.GetValueNames() -contains 'State'}finally{$software.Dispose()};@{privateRegistryRemaining=$registryLeft;privateTasksRemaining=$tasksLeft.Count;privateProcessesRemaining=$processesLeft.Count;softwareValuesBeforeHash=$beforeHash;softwareValuesAfterHash=$afterHash;softwareStatePresent=$statePresent}|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $OutDir 'leftovers.json') -Encoding UTF8
 Assert (-not$registryLeft -and $tasksLeft.Count -eq 0 -and $processesLeft.Count -eq 0) 'Private fixture resource remains'
 Assert ($after -ceq $guardBefore -and -not$statePresent) 'HKCU Software root guard changed'
 $results|ConvertTo-Json -Depth 15|Set-Content -LiteralPath (Join-Path $OutDir 'checks.json') -Encoding UTF8
 Get-ChildItem -LiteralPath $Source,(Join-Path $Source '../Governor') -File -Filter '*.ps1'|Get-FileHash -Algorithm SHA256|Select-Object Path,Hash|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $OutDir 'source-hashes.json') -Encoding UTF8
}
if($results.Count -eq 0 -or @($results|Where-Object {-not$_.passed}).Count){exit 1}
