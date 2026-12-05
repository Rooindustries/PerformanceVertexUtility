. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')

function New-RooIndustriesFixtureFolder([string]$Path) {
    [IO.Directory]::CreateDirectory($Path)|Out-Null
    [IO.File]::WriteAllText((Join-Path $Path $script:RooIndustriesFixtureMarker),'')
}

function Save-RooIndustriesEnvironment([string[]]$Names) {
    $saved = @{}
    foreach ($name in $Names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    return $saved
}

function Restore-RooIndustriesEnvironment([hashtable]$Saved) {
    foreach ($name in $Saved.Keys) { [Environment]::SetEnvironmentVariable($name, $Saved[$name]) }
}

function Wait-RooIndustriesValidationProcess {
    param([System.Diagnostics.Process]$Process, [int]$TimeoutSeconds = 5)
    if ($null -eq $Process) { return }
    if (-not $Process.WaitForExit($TimeoutSeconds * 1000)) { throw "Validation process $($Process.Id) did not exit within $TimeoutSeconds seconds." }
}

function Stop-RooIndustriesValidationProcess {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    try { $Process.Kill() } catch { if (-not $Process.HasExited) { throw } }
    Wait-RooIndustriesValidationProcess $Process 5
}

function Publish-RooIndustriesValidationHost {
    param([string]$DotNetPath,[string]$RepoRoot,[string]$BuildRoot,[string]$Output,[string[]]$Properties=@())
    $DotNetPath=(Get-Command -Name $DotNetPath -CommandType Application -ErrorAction Stop|Select-Object -First 1).Source
    $paths=$ExecutionContext.SessionState.Path
    $RepoRoot=$paths.GetUnresolvedProviderPathFromPSPath($RepoRoot)
    $BuildRoot=$paths.GetUnresolvedProviderPathFromPSPath($BuildRoot)
    $Output=$paths.GetUnresolvedProviderPathFromPSPath($Output)
    $copy=Join-Path $BuildRoot 'source'
    $refuseLinks={
        param($relative)
        $path=[IO.Path]::GetFullPath((Join-Path $RepoRoot $relative))
        for(;$path.Length -gt $RepoRoot.Length;$path=Split-Path $path -Parent){
            $item=Get-Item -LiteralPath $path -Force
            if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw ('A build input passes through a link: '+$relative)}
        }
    }
    $inputs=@('global.json','NuGet.config')
    $base=$RepoRoot.TrimEnd('\')+'\'
    $projects=New-Object Collections.Generic.Queue[string]
    $projects.Enqueue('backend/native/Optimizer.Host/Optimizer.Host.csproj')
    while($projects.Count){
        $project=$projects.Dequeue()
        $folder=$project.Substring(0,$project.LastIndexOf('/'))
        if($folder -in $inputs){continue}
        $inputs+=$folder
        & $refuseLinks $project
        $xml=[xml][IO.File]::ReadAllText((Join-Path $RepoRoot $project))
        $kinds=@('Compile','EmbeddedResource','None','Content','ProjectReference')
        foreach($item in @($xml.SelectNodes('//*[@Include]')|Where-Object {$_.LocalName -in $kinds})){
            if($item.Include -match '[*?$%@;]'){throw ('A build input of '+$project+' is not a plain path: '+$item.Include)}
            $full=[IO.Path]::GetFullPath((Join-Path (Join-Path $RepoRoot $folder) $item.Include))
            $inside=$full.StartsWith($base,[StringComparison]::OrdinalIgnoreCase)
            if(-not $inside){throw ('A build input of '+$project+' is outside the repository: '+$item.Include)}
            $relative=$full.Substring($base.Length).Replace('\','/')
            if($item.LocalName -eq 'ProjectReference'){$projects.Enqueue($relative)}
            elseif(-not $relative.StartsWith($folder+'/',[StringComparison]::OrdinalIgnoreCase)){$inputs+=$relative}
        }
    }
    $git=Get-Command -Name git.exe -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1
    if($git -and (Test-Path -LiteralPath (Join-Path $RepoRoot '.git'))){
        $gitArguments=@('-C',$RepoRoot,'ls-files','-z','--cached','--others','--exclude-standard','--')+$inputs
        $listing=New-Object Diagnostics.ProcessStartInfo $git.Source,(Join-RooIndustriesWindowsArguments $gitArguments)
        $listing.RedirectStandardOutput=$true
        $listing.StandardOutputEncoding=New-Object Text.UTF8Encoding $false
        $lister=[RooIndustriesJobChild]::Start($listing)
        try {$lister.Finish(60000,'Listing the build files')} finally {$lister.Dispose();$lister.Release()}
        if($lister.ExitCode -ne 0){throw 'The build files could not be listed.'}
        $listed=$lister.Output.Split([char[]]@([char]0),[StringSplitOptions]::RemoveEmptyEntries)
        $files=@($listed|Where-Object {-not @($_.Split('/')|Where-Object {$_ -in 'bin','obj'}).Count})
    } else {
        $manifest=Join-Path $RepoRoot 'source-verification.json'
        $refusal='This source copy has neither git metadata nor a source manifest, so its tracked build files are unknown.'
        if(-not(Test-Path -LiteralPath $manifest -PathType Leaf)){throw $refusal}
        & $refuseLinks 'source-verification.json'
        $unsafe='This source copy''s manifest lists an unsafe path, so its tracked build files are unknown: '
        $listed=@(([IO.File]::ReadAllText($manifest)|ConvertFrom-Json).files.PSObject.Properties.Name|ForEach-Object {
            $key=$_.Replace('\','/')
            if($key -match '^(/|[A-Za-z]:)' -or @($key.Split('/')|Where-Object {$_ -in '','.','..'}).Count){throw ($unsafe+$_)}
            $key
        })
        $files=@($listed|Where-Object {$name=$_;@($inputs|Where-Object {$name -eq $_ -or $name.StartsWith($_+'/')}).Count})
    }
    foreach($file in $files){
        $from=Join-Path $RepoRoot $file
        try {[void][IO.File]::GetAttributes($from)}
        catch [IO.FileNotFoundException],[IO.DirectoryNotFoundException] {continue}
        & $refuseLinks $file
        $target=Join-Path $copy $file
        [IO.Directory]::CreateDirectory((Split-Path $target -Parent))|Out-Null
        Copy-Item -LiteralPath $from -Destination $target
    }
    $extensions=[IO.Directory]::CreateDirectory((Join-Path $BuildRoot 'user-extensions')).FullName
    $off=@('ImportUserLocationsByWildcardBeforeMicrosoftCommonProps','ImportUserLocationsByWildcardAfterMicrosoftCommonProps')
    $off+=@('ImportUserLocationsByWildcardBeforeMicrosoftCommonTargets','ImportUserLocationsByWildcardAfterMicrosoftCommonTargets')
    $off+=@('ImportByWildcardBeforeMicrosoftCommonProps','ImportByWildcardAfterMicrosoftCommonProps')
    $off+=@('ImportByWildcardBeforeMicrosoftCommonTargets','ImportByWildcardAfterMicrosoftCommonTargets')
    $off+=@('ImportDirectoryBuildProps','ImportDirectoryBuildTargets','ImportDirectoryPackagesProps')
    $switches=@($off|ForEach-Object {'-p:'+$_+'=false'})
    $switches+=@('-p:MSBuildUserExtensionsPath='+$extensions,'-p:NuGetLockFilePath=packages.lock.json')
    $switches+=@('-p:RestoreOutputPath=obj\')
    $switches+=@('--disable-build-servers','-p:UseSharedCompilation=false','-noAutoResponse')
    $project=Join-Path $copy 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    $arguments=@('publish',$project,'-c','Release','--self-contained','false','-o',$Output)+$switches+$Properties
    $start=New-Object Diagnostics.ProcessStartInfo
    $start.FileName=$DotNetPath
    $start.Arguments=Join-RooIndustriesWindowsArguments $arguments
    $start.WorkingDirectory=$copy
    $start.UseShellExecute=$false
    $start.RedirectStandardOutput=$true
    $start.RedirectStandardError=$true
    $start.EnvironmentVariables.Clear()
    $keep=@('PATH','SystemRoot','windir','TEMP','TMP','USERPROFILE','HOME','APPDATA','LOCALAPPDATA','ProgramData')
    $keep+=@('ProgramFiles','ProgramFiles(x86)','ProgramW6432','PROCESSOR_ARCHITECTURE','NUGET_PACKAGES')
    foreach($name in $keep){
        $value=[Environment]::GetEnvironmentVariable($name)
        if($value){$start.EnvironmentVariables[$name]=$value}
    }
    $start.EnvironmentVariables['DOTNET_CLI_TELEMETRY_OPTOUT']='1'
    $publish=[RooIndustriesJobChild]::Start($start)
    try {$publish.Finish(600000,'The optimizer host publish')} finally {$publish.Dispose();$publish.Release()}
    $code=$publish.ExitCode
    $log=$publish.Output+$publish.Error
    if($code -ne 0){throw ('The optimizer host publish failed: '+$log.Substring([Math]::Max(0,$log.Length-2000)))}
}

function Set-RooIndustriesValidationNormalPriority {
    $current = [System.Diagnostics.Process]::GetCurrentProcess()
    $current.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal
    Set-RooIndustriesProcessIoPriority $current 'Normal'
    $current.Dispose()
}

function Start-RooIndustriesFixtureGuard {
    param([string[]]$CurrentUserKeys=@(),[string[]]$MachineKeys=@(),[string[]]$Folders=@(),[string]$Packages='')
    $current=[Diagnostics.Process]::GetCurrentProcess()
    $plan=@{processId=$current.Id;started=$current.StartTime.ToUniversalTime().Ticks}
    $plan+=@{keys=@($CurrentUserKeys);machineKeys=@($MachineKeys);folders=@($Folders);packages=$Packages}
    $payload=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($plan|ConvertTo-Json -Compress)))
    $guard=@'
$plan=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('PLAN'))|ConvertFrom-Json
try {$test=[Diagnostics.Process]::GetProcessById($plan.processId)} catch [ArgumentException] {$test=$null}
if($test -and $test.StartTime.ToUniversalTime().Ticks -eq $plan.started){$test.WaitForExit()}
$parents=[Collections.Generic.Queue[object]]::new()
$parents.Enqueue(@([int]$plan.processId,[long]$plan.started))
while($parents.Count){
    $parent=$parents.Dequeue()
    foreach($child in @(Get-CimInstance Win32_Process -Filter ('ParentProcessId='+$parent[0]))){
        $created=$child.CreationDate.ToUniversalTime().Ticks
        if($created -lt $parent[1]){continue}
        $parents.Enqueue(@([int]$child.ProcessId,$created))
        try {[Diagnostics.Process]::GetProcessById([int]$child.ProcessId).WaitForExit()} catch [ArgumentException] {}
    }
}
if($plan.packages){
    $installed=@(Get-AppxPackage -PackageTypeFilter Main,Framework -Publisher $plan.packages|Sort-Object IsFramework)
    foreach($package in $installed){Remove-AppxPackage -Package $package.PackageFullName}
}
foreach($key in @($plan.keys)){[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($key,$false)}
foreach($key in @($plan.machineKeys)){[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($key,$false)}
foreach($folder in @($plan.folders)){
    if([IO.Directory]::Exists($folder)){Remove-Item -LiteralPath $folder -Recurse -Force}
}
'@
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($guard.Replace('PLAN',$payload)))
    $shell=Join-Path $PSHOME 'powershell.exe'
    $options='-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand '
    $line='"'+$shell+'" '+$options+$encoded
    $started=Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine=$line}
    if($started.ReturnValue -ne 0){throw ('The fixture guard did not start (error '+$started.ReturnValue+').')}
}

function Get-RooIndustriesMachineHive {
    return [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Default')
}

function New-RooIndustriesMachineKeys([string]$Path,[scriptblock]$BeforeCreate={}){
    if(-not ('RooIndustriesMachineKey' -as [type])){
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class RooIndustriesMachineKey {
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern int RegCreateKeyEx(Microsoft.Win32.SafeHandles.SafeRegistryHandle key, string subKey, int reserved, string className, int options, int access, IntPtr security, out IntPtr result, out int disposition);
    [DllImport("advapi32.dll")] static extern int RegCloseKey(IntPtr key);
    public static bool CreateNew(Microsoft.Win32.RegistryKey hive, string path) {
        IntPtr key; int disposition;
        int status = RegCreateKeyEx(hive.Handle, path, 0, null, 0, 0x20019 | (int)hive.View, IntPtr.Zero, out key, out disposition);
        if (status != 0) throw new System.ComponentModel.Win32Exception(status);
        RegCloseKey(key);
        return disposition == 1;
    }
}
'@
    }
    $created=New-Object System.Collections.Generic.List[string]
    $prefix=''
    foreach($part in $Path.Split('\')){
        $prefix=if($prefix){$prefix+'\'+$part}else{$part}
        & $BeforeCreate $prefix
        if([RooIndustriesMachineKey]::CreateNew((Get-RooIndustriesMachineHive),$prefix)){$created.Add($prefix)}
    }
    return ,$created
}

function Remove-RooIndustriesCreatedMachineKeys($Created){
    for($index=$Created.Count-1;$index -ge 0;$index--){
        $key=(Get-RooIndustriesMachineHive).OpenSubKey($Created[$index])
        if($key){
            $empty=($key.ValueCount+$key.SubKeyCount) -eq 0
            $key.Dispose()
            if(-not $empty){return}
        }
        (Get-RooIndustriesMachineHive).DeleteSubKey($Created[$index],$false)
    }
}

function Protect-RooIndustriesFixtureFolder([string]$Root,[string]$MarkerKey,[DateTime]$ProtectedAtUtc=[DateTime]::UtcNow) {
    $user=[Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl=[Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $acl.SetAccessRuleProtection($true,$false)
    $inherit=[Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $rules=@(@('S-1-5-18','FullControl'),@('S-1-5-32-544','FullControl'),@('S-1-3-4','ReadAndExecute, Synchronize'),@($user.Value,'ReadAndExecute, Synchronize'))
    foreach($rule in $rules){
        $sid=[Security.Principal.SecurityIdentifier]::new($rule[0])
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,[Security.AccessControl.FileSystemRights]$rule[1],$inherit,'None','Allow'))
    }
    [IO.Directory]::CreateDirectory($Root)|Out-Null
    (Get-Item -LiteralPath $Root -Force).SetAccessControl($acl)
    $identity=$null
    if(Get-Command Open-RooIndustriesFolderHandle -ErrorAction SilentlyContinue){
        $handle=Open-RooIndustriesFolderHandle $Root
        try {$identity=[RooIndustries.FolderHold]::Identity($handle)} finally {$handle.Dispose()}
    }
    $name=Get-RooIndustriesDataRootMarkerName $Root
    $key=(Get-RooIndustriesMachineHive).CreateSubKey($MarkerKey,$true)
    try {
        $key.SetValue($name+'|protected-at',$ProtectedAtUtc.ToFileTimeUtc(),[Microsoft.Win32.RegistryValueKind]::QWord)
        if($identity){$key.SetValue($name+'|identity',$identity,[Microsoft.Win32.RegistryValueKind]::String)}
        $key.SetValue($name,$user.Value,[Microsoft.Win32.RegistryValueKind]::String)
    } finally {$key.Dispose()}
}

function Invoke-RooIndustriesWithEnvironment([hashtable]$Environment,[scriptblock]$Launch) {
    $saved=@{}
    foreach($name in $Environment.Keys){
        $saved[$name]=[Environment]::GetEnvironmentVariable($name)
        if($Environment[$name]){Set-Item -LiteralPath ('env:'+$name) -Value $Environment[$name]}else{Remove-Item -LiteralPath ('env:'+$name) -ErrorAction SilentlyContinue}
    }
    try {& $Launch} finally {
        foreach($name in $saved.Keys){
            if($null -eq $saved[$name]){Remove-Item -LiteralPath ('env:'+$name) -ErrorAction SilentlyContinue}else{Set-Item -LiteralPath ('env:'+$name) -Value $saved[$name]}
        }
    }
}

function Invoke-RooIndustriesStandard([string]$Script,[hashtable]$Values) {
    $result=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) ('roo-industries-standard-'+[Guid]::NewGuid().ToString('N')+'.txt')
    $environment=@{ROO_INDUSTRIES_STANDARD_RESULT=$result}
    foreach($name in $Values.Keys){$environment['ROO_INDUSTRIES_STANDARD_'+$name]=$Values[$name]}
    $body='$ErrorActionPreference=''Stop'';try{'+$Script+';$outcome=''DONE''}catch{$outcome=''REFUSED ''+$_.Exception.Message}'
    $body+=';[IO.File]::WriteAllText($env:ROO_INDUSTRIES_STANDARD_RESULT+''.tmp'',$outcome);[IO.File]::Move($env:ROO_INDUSTRIES_STANDARD_RESULT+''.tmp'',$env:ROO_INDUSTRIES_STANDARD_RESULT)'
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($body))
    $system=[Environment]::SystemDirectory
    $inner=(Join-Path $system 'conhost.exe')+' --headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand '+$encoded
    Invoke-RooIndustriesWithEnvironment $environment {
        Start-Process -FilePath (Join-Path $system 'runas.exe') -ArgumentList ('/trustlevel:0x20000 "'+$inner+'"') -WindowStyle Hidden
        $deadline=[DateTime]::UtcNow.AddSeconds(60)
        while(-not [IO.File]::Exists($result) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 200}
    }
    if(-not [IO.File]::Exists($result)){throw 'The standard-token helper did not report.'}
    $text=[IO.File]::ReadAllText($result)
    [IO.File]::Delete($result)
    return $text
}
