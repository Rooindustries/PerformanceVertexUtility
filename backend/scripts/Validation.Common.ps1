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

function Get-RooIndustriesGovernorRootsCreatedLevels {
    $levels = @('SOFTWARE\RooIndustries', 'SOFTWARE\RooIndustries\OptimizationSuite', 'SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots')
    $created = New-Object System.Collections.Generic.List[string]
    $missing = $false
    foreach ($level in $levels) {
        if (-not $missing) {
            $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($level)
            if ($key) { $key.Dispose() } else { $missing = $true }
        }
        if ($missing) { $null = $created.Add($level) }
    }
    return $created.ToArray()
}

function Remove-RooIndustriesGovernorRootsCreatedLevels([string[]]$Levels) {
    if (-not $Levels -or $Levels.Count -eq 0) { return }
    $chain = @('SOFTWARE\RooIndustries', 'SOFTWARE\RooIndustries\OptimizationSuite', 'SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots')
    $first = [Array]::IndexOf($chain, $Levels[0])
    if ($first -lt 0 -or $Levels.Count -ne $chain.Count - $first) { throw 'The recorded GovernorRoots levels do not match the registry chain.' }
    for ($offset = 0; $offset -lt $Levels.Count; $offset++) {
        if ($Levels[$offset] -cne $chain[$first + $offset]) { throw 'The recorded GovernorRoots levels do not match the registry chain.' }
    }
    $machine = [Microsoft.Win32.Registry]::LocalMachine
    for ($index = $Levels.Count - 1; $index -ge 0; $index--) {
        $owned = $machine.OpenSubKey($Levels[$index], $true)
        if (-not $owned) { continue }
        try { $empty = ($owned.ValueCount + $owned.SubKeyCount) -eq 0 } finally { $owned.Dispose() }
        if (-not $empty) { break }
        $machine.DeleteSubKey($Levels[$index], $false)
    }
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

function New-RooIndustriesAdminCanary([string]$Path) {
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $Path 'keep.txt'), 'canary')
    if (-not $script:RooIndustriesCanaryIds) { $script:RooIndustriesCanaryIds = @{} }
    $script:RooIndustriesCanaryIds[[IO.Path]::GetFullPath($Path)] = Get-RooIndustriesFileId (Join-Path $Path 'keep.txt')
    icacls.exe $Path /setowner '*S-1-5-32-544' /T /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw ('The canary folder could not be given to administrators: ' + $Path) }
    icacls.exe $Path /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw ('The canary folder could not be limited to administrators: ' + $Path) }
}

function Get-RooIndustriesFileId([string]$Path) {
    $text = @(fsutil.exe file queryfileid $Path) -join ' '
    if ($LASTEXITCODE -ne 0 -or $text -notmatch '0x[0-9a-fA-F]+') { throw ('The fixture file identity could not be read: ' + $Path) }
    return $Matches[0]
}

function Test-RooIndustriesAdminCanary([string]$Path) {
    $file = Join-Path $Path 'keep.txt'
    $expected = $script:RooIndustriesCanaryIds[[IO.Path]::GetFullPath($Path)]
    return ($expected -and [IO.File]::Exists($file) -and (Get-RooIndustriesFileId $file) -eq $expected)
}

function New-RooIndustriesJunction([string]$Path, [string]$Target) {
    New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force | Out-Null
    cmd.exe /d /c ('mklink /J "' + $Path + '" "' + $Target + '"') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw ('The fixture link could not be made: ' + $Path) }
}

function New-RooIndustriesWalledLink([string]$Wall, [string]$Target) {
    $link = Join-Path $Wall 'linked'
    New-RooIndustriesJunction $link $Target
    icacls.exe $link /deny '*S-1-5-32-544:(RA)' /L | Out-Null
    $denied = $LASTEXITCODE
    icacls.exe $Wall /deny '*S-1-5-32-544:(RD)' | Out-Null
    if ($denied -ne 0 -or $LASTEXITCODE -ne 0) { throw ('The fixture link could not be hidden from administrators: ' + $link) }
    try { [void][IO.File]::GetAttributes($link) } catch { return $link }
    throw ('The fixture link can still be read by administrators: ' + $link)
}

function Block-RooIndustriesFolderDelete([string]$Folder) {
    icacls.exe $Folder /deny '*S-1-5-32-544:(DC)' '*S-1-5-32-544:(CI)(NP)(IO)(DE)' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw ('Folders made in this folder could not be kept from deletion: ' + $Folder) }
}

function Remove-RooIndustriesFixtureLinks([string]$Root) {
    if (-not [IO.Directory]::Exists($Root)) { return }
    $pending = New-Object System.Collections.Generic.Stack[string]
    $pending.Push($Root)
    while ($pending.Count -gt 0) {
        $folder = $pending.Pop()
        icacls.exe $folder /remove:d '*S-1-5-32-544' | Out-Null
        foreach ($child in ([IO.DirectoryInfo]$folder).GetDirectories()) {
            if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                icacls.exe $child.FullName /remove:d '*S-1-5-32-544' /L | Out-Null
                cmd.exe /d /c ('rmdir "' + $child.FullName + '"') | Out-Null
            } else { $pending.Push($child.FullName) }
        }
    }
}
