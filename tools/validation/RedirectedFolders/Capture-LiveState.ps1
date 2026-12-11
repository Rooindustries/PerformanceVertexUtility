param([string]$Out)
$ErrorActionPreference='Stop';$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value;$other='S-1-5-21-111111111-222222222-333333333-1001'
function Hash([string]$Text){$sha=[Security.Cryptography.SHA256]::Create();try{[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-','')}finally{$sha.Dispose()}}
$values=@{}
$profiles='HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
$only=@{$profiles=@('Public','ProgramData');($profiles+'\'+$sid)=@('ProfileImagePath');'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'=@('PROCESSOR_ARCHITECTURE')}
foreach($path in @('Registry::HKEY_USERS',('Registry::HKEY_USERS\'+$sid+'\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'),('Registry::HKEY_USERS\'+$sid+'\Environment'),('Registry::HKEY_USERS\'+$sid+'\Volatile Environment'),'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots',('Registry::HKEY_USERS\'+$other+'\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'),($profiles+'\'+$other))+@($only.Keys)){
 if($path -eq 'Registry::HKEY_USERS'){$text=@(Get-ChildItem -LiteralPath $path|ForEach-Object PSChildName|Sort-Object) -join '|'}else{$key=Get-Item -LiteralPath $path -ErrorAction SilentlyContinue;$text=if($key){@($key.GetValueNames()|Where-Object {-not $only[$path] -or $_ -in $only[$path]}|Sort-Object|ForEach-Object {$_+'='+$key.GetValue($_,$null,'DoNotExpandEnvironmentNames')+';'+$key.GetValueKind($_)}) -join '|'}else{'absent'}}
 $values[$path]=Hash $text
}
$values[$profiles+'\*']=Hash (@(Get-ChildItem -LiteralPath $profiles|ForEach-Object PSChildName|Sort-Object) -join '|')
$tasks=@(Get-ScheduledTask -TaskName '*OptimizationSuite.ProcessRules.*','RooIndustriesOptimizationSuite.GovernorSetupWatchdog' -ErrorAction SilentlyContinue|ForEach-Object {($_|ConvertTo-Json -Depth 6 -Compress)}) -join '|';$values['tasks']=Hash $tasks
$values['helper-temp-exists']=[string](Test-Path -LiteralPath (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'RooIndustriesOptimizationSuite\temp'));$values['missing-poison-exists']=[string](Test-Path -LiteralPath 'C:\RooIndustriesF10Missing');$values['missing-windows-exists']=[string](Test-Path -LiteralPath 'C:\RooIndustriesF10MissingWindows')
$values|ConvertTo-Json|Set-Content -LiteralPath $Out -Encoding UTF8
