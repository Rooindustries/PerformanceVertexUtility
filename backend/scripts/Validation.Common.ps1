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

function Get-RooIndustriesQuotedLiteral([string]$Value) {
    return "'" + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Value) + "'"
}

function Start-RooIndustriesHeldGameTune([string]$Folder, [string]$Hook, [string]$Script, [hashtable]$Parameters, [int]$HoldSeconds = 240) {
    New-Item -ItemType Directory -Path $Folder -Force | Out-Null
    if (-not $Parameters.ContainsKey('OutputPath')) { $Parameters = $Parameters + @{ OutputPath = (Join-Path $Folder 'result.json') } }
    $run = [guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllText((Join-Path $Folder 'hold.json'), (ConvertTo-Json @{ Seconds = $HoldSeconds; Output = [string]$Parameters.OutputPath; Run = $run }))
    $call = '& ' + (Get-RooIndustriesQuotedLiteral $Script)
    foreach ($name in $Parameters.Keys) {
        $value = $Parameters[$name]
        if ($value -is [bool]) { if ($value) { $call += " -$name" } }
        else { $call += " -$name " + (Get-RooIndustriesQuotedLiteral ([string]$value)) }
    }
    $hold = "`$global:rooHold = @{ Folder = $(Get-RooIndustriesQuotedLiteral $Folder); Run = '$run'; Bound = $(2 * $HoldSeconds + 10); Clock = `$null }`n" + @'
Set-PSBreakpoint -Variable stopwatch -Mode Read -Action {
    if ($global:rooHeld) { return }
    $global:rooHeld = $true
    $stopwatch | Add-Member -MemberType ScriptProperty -Name Elapsed -Force -Value {
        $hold = $global:rooHold
        if (Test-Path -LiteralPath (Join-Path $hold.Folder 'release')) {
            [IO.File]::WriteAllText((Join-Path $hold.Folder 'ended-on-release'), '')
            return [TimeSpan]::MaxValue
        }
        if ($null -eq $hold.Clock) { $hold.Clock = [Diagnostics.Stopwatch]::StartNew() }
        if ($hold.Clock.Elapsed.TotalSeconds -ge $hold.Bound) {
            [IO.File]::WriteAllText((Join-Path $hold.Folder 'hold-expired'), '')
            return [TimeSpan]::MaxValue
        }
        [IO.File]::WriteAllText((Join-Path $hold.Folder 'held'), '')
        return [TimeSpan]::Zero
    }
} | Out-Null
Set-PSBreakpoint -Command Write-RooIndustriesJsonOutput -Action {
    Get-Variable -Name envelope -ValueOnly -ErrorAction SilentlyContinue | Add-Member -NotePropertyName holdRun -NotePropertyValue $global:rooHold.Run -Force
} | Out-Null
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($hold + "`n" + $Hook + "`n" + $call))
    $shell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    return Start-Process $shell -ArgumentList @('-NoProfile', '-EncodedCommand', $encoded) -WindowStyle Hidden -PassThru
}

function Get-RooIndustriesGameTuneHoldAge([string]$Folder) {
    $seen = [long][IO.File]::ReadAllText((Join-Path $Folder 'held-seen'))
    return ([Diagnostics.Stopwatch]::GetTimestamp() - $seen) / [Diagnostics.Stopwatch]::Frequency
}

function Wait-RooIndustriesGameTuneHold([System.Diagnostics.Process]$Process, [string]$Folder) {
    $seconds = (Read-RooIndustriesJsonFile (Join-Path $Folder 'hold.json')).Seconds
    $seen = Join-Path $Folder 'held-seen'
    $ready = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $exited = $Process.HasExited
        $held = Test-Path -LiteralPath (Join-Path $Folder 'held')
        if (Test-Path -LiteralPath (Join-Path $Folder 'hold-expired')) { throw 'The game-tune session hold expired before the test released it.' }
        if ($exited) { throw 'The game-tune session ended on its own before the test released it.' }
        if ($held) {
            if (-not (Test-Path -LiteralPath $seen)) { [IO.File]::WriteAllText($seen, [string][Diagnostics.Stopwatch]::GetTimestamp()) }
            if ((Get-RooIndustriesGameTuneHoldAge $Folder) -lt $seconds) { return }
            throw 'The game-tune session hold expired before the test released it.'
        }
        if ($ready.Elapsed.TotalSeconds -ge 45) { throw 'The game-tune session did not reach its held end decision within 45 s.' }
        Start-Sleep -Milliseconds 100
    }
}

function Complete-RooIndustriesGameTuneHold([System.Diagnostics.Process]$Process, [string]$Folder) {
    Wait-RooIndustriesGameTuneHold $Process $Folder
    $hold = Read-RooIndustriesJsonFile (Join-Path $Folder 'hold.json')
    if ((Get-RooIndustriesGameTuneHoldAge $Folder) -ge $hold.Seconds) { throw 'The game-tune session hold expired before the test released it.' }
    [IO.File]::WriteAllText((Join-Path $Folder 'release'), '')
    if (-not $Process.WaitForExit(60000)) { throw 'The game-tune session did not exit within 60 s after the test released it.' }
    if (-not (Test-Path -LiteralPath (Join-Path $Folder 'ended-on-release'))) {
        if (Test-Path -LiteralPath (Join-Path $Folder 'hold-expired')) { throw 'The game-tune session hold expired before the test released it.' }
        throw 'The game-tune session ended on its own before the test released it.'
    }
    if ($Process.ExitCode -ne 0) { throw "The game-tune session exited with code $($Process.ExitCode) after its release." }
    $result = try { [IO.File]::ReadAllText($hold.Output) | ConvertFrom-Json } catch { $null }
    if ([string]$result.holdRun -cne $hold.Run) { throw 'The game-tune session left no complete result for this run after its release.' }
}

function Invoke-RooIndustriesHeldGameTuneStart([string]$Folder, [hashtable]$Parameters) {
    $earlier = @(Get-ChildItem -LiteralPath $Parameters.StateRoot -Filter 'session.json' -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    $start = Join-Path $PSScriptRoot 'Start-GameTuneSession.ps1'
    $process = Start-RooIndustriesHeldGameTune $Folder '' $start $Parameters
    try {
        $deadline = [datetime]::UtcNow.AddSeconds(45)
        $session = $null
        while ($true) {
            $exited = $process.HasExited
            $session = @(Get-ChildItem -LiteralPath $Parameters.StateRoot -Filter 'session.json' -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notin $earlier })[0]
            $polled = $false
            if ($session) { try { $polled = [int](Read-RooIndustriesJsonFile $session.FullName).pollCount -ge 1 } catch { $polled = $false } }
            if ($polled -or $exited) { break }
            if ([datetime]::UtcNow -ge $deadline) { throw 'The game-tune Start neither saved a poll nor ended within 45 s.' }
            Start-Sleep -Milliseconds 100
        }
        if ($session) { Complete-RooIndustriesGameTuneHold $process $Folder }
        return (Read-RooIndustriesJsonFile (Join-Path $Folder 'result.json'))
    } finally {
        Stop-RooIndustriesValidationProcess $process
    }
}
