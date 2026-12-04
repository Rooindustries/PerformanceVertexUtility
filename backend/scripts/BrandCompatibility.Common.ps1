$script:RooIndustriesFixtureMarker = 'roo-industries-fixture.marker'
$script:RooIndustriesLegacyIdentity = @{
    policyTask = 'RooOptimizationSuite.ProcessRules.'
    policyDescription = 'Roo process rules | '
    gameTask = 'Roo Protected Session '
    gameDescription = 'Roo protected game session | '
    dataFolder = 'RooOptimizationSuite'
}

function Find-RooIndustriesCompatibleTask {
    param([string]$Name,[string]$LegacyName,[string]$Description,[string]$LegacyDescription)
    $found=@(Get-ScheduledTask -TaskName $Name,$LegacyName -ErrorAction SilentlyContinue)
    if($found.Count -gt 1){throw 'Both current and legacy worker tasks exist. Stop and reconcile the existing workers before starting another.'}
    if($found.Count -eq 0){return $null}
    $task=$found[0]
    $expected=if($task.TaskName -ceq $Name){$Description}else{$LegacyDescription}
    if($task.Description -cne $expected){throw 'The worker task belongs to another user or state folder.'}
    return $task
}

function Get-RooIndustriesDataRootMarkerName([string]$Path) {
    if(-not ('RooIndustries.LongPathName' -as [type])){Add-Type -Namespace RooIndustries -Name LongPathName -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll", EntryPoint = "GetLongPathNameW", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)] public static extern uint Expand(string shortPath, System.Text.StringBuilder longPath, uint length);'}
    $existing=[IO.Path]::GetFullPath($Path).TrimEnd('\')
    if($existing -match '^[A-Za-z]:$'){return $existing.ToUpperInvariant()}
    $rest=''
    while(-not [IO.Directory]::Exists($existing)){
        $parent=[IO.Path]::GetDirectoryName($existing)
        if(-not $parent){break}
        $rest=[IO.Path]::Combine([IO.Path]::GetFileName($existing),$rest)
        $existing=$parent
    }
    $buffer=New-Object System.Text.StringBuilder 1024
    $length=[RooIndustries.LongPathName]::Expand($existing,$buffer,1024)
    $long=if($length -eq 0 -or $length -ge 1024){$existing}else{$buffer.ToString()}
    return [IO.Path]::GetFullPath($(if($rest.Length -eq 0){$long}else{[IO.Path]::Combine($long,$rest)})).TrimEnd('\').ToUpperInvariant()
}

function Assert-RooIndustriesFixtureKey([string]$Key) {
    $owned=$Key -cmatch '^Software\\RooIndustries[A-Za-z]*Fixture-[0-9a-f]{32}$'
    if(-not $owned){throw 'A fixture key must be the run''s own fixture key.'}
    return $Key
}

function Test-RooIndustriesCleanupReparsePath {
    param([string]$Path, [switch]$Recurse)
    $current = [System.IO.Path]::GetFullPath($Path)
    while (-not [string]::IsNullOrWhiteSpace($current)) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if ($null -ne $item -and ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $true }
        $parent = Split-Path $current -Parent
        if ($parent -eq $current) { break }
        $current = $parent
    }
    if ($Recurse -and (Test-Path -LiteralPath $Path -PathType Container)) {
        $pending = New-Object System.Collections.Generic.Stack[string]
        $pending.Push($Path)
        while ($pending.Count -gt 0) {
            foreach ($child in Get-ChildItem -LiteralPath $pending.Pop() -Force) {
                if ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $true }
                if ($child.PSIsContainer) { $pending.Push($child.FullName) }
            }
        }
    }
    return $false
}

function Test-RooIndustriesFixturePath([string]$Path,[switch]$Recurse) {
    if([string]::IsNullOrWhiteSpace($Path)){return $false}
    $full=[IO.Path]::GetFullPath($Path)
    $roots=@([IO.Path]::GetTempPath(),(Join-Path ([Environment]::GetFolderPath('UserProfile')) 'AppData\Local\Temp'))
    $marked=@(foreach($root in $roots){
        $prefix=[IO.Path]::GetFullPath($root).TrimEnd('\','/')+'\'
        if(-not $full.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)){continue}
        $folder=$prefix+$full.Substring($prefix.Length).Split('\')[0]
        $named=(Split-Path $folder -Leaf) -like 'roo-industries-*'
        if($named -and [IO.File]::Exists((Join-Path $folder $script:RooIndustriesFixtureMarker))){$folder}
    })
    return $marked.Count -gt 0 -and -not (Test-RooIndustriesCleanupReparsePath $full -Recurse:$Recurse)
}

function Assert-RooIndustriesFixtureSource([string]$Path,[object[]]$Fields) {
    if(-not @($Fields|Where-Object {$_}).Count){return}
    if(Test-RooIndustriesFixturePath $Path){return}
    throw 'A saved file that names test fixture storage must stay in a test fixture folder.'
}

function Get-RooIndustriesMarkerKey([string]$FixtureMarkerKey) {
    if(-not $FixtureMarkerKey){return 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'}
    return 'HKLM:\'+(Assert-RooIndustriesFixtureKey $FixtureMarkerKey)
}

function Test-RooIndustriesDataRootMarked([string]$Root,[string]$FixtureMarkerKey='') {
    $key=Get-Item -LiteralPath (Get-RooIndustriesMarkerKey $FixtureMarkerKey) -ErrorAction SilentlyContinue
    return $null -ne $key -and $key.GetValue((Get-RooIndustriesDataRootMarkerName $Root),$null,'DoNotExpandEnvironmentNames') -ceq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

function Assert-RooIndustriesProtectedFolder([string]$Path) {
    if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){return}
    $trusted=@('S-1-5-32-544','S-1-5-18')
    $item=Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    $problem=if(-not $item -or -not $item.PSIsContainer){'missing'}elseif($item.Attributes -band [IO.FileAttributes]::ReparsePoint){'it is a link'}else{
        $acl=$item.GetAccessControl()
        if(-not $acl.AreAccessRulesProtected){'it inherits permissions'}
        elseif($trusted -notcontains $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value){'it is not owned by Administrators'}
        elseif(@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -eq 'S-1-3-4'}).Count -eq 0){'it does not limit owner rights'}
        elseif(-not (Test-RooIndustriesDataRootMarked $Path)){'the app never protected it'}
        else{
            $writers=@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.AccessControlType -eq 'Allow' -and $trusted -notcontains $_.IdentityReference.Value -and (([int64]$_.FileSystemRights -band 0x500D0156) -ne 0)})
            if($writers.Count -gt 0){$writers[0].IdentityReference.Value+' can change it'}else{''}
        }
    }
    if($problem){throw ("The app's data folder is not protected ("+$problem+"). Open the app as an administrator, then try again.")}
}

# The sign-in task runs the app elevated, so only a program in a folder only administrators can change may run there:
# no link on the way, owned by SYSTEM, Administrators or TrustedInstaller, and no one else allowed to write, delete or
# change permissions. Checked up to the drive root, which stays out because it lets users add folders of their own.
function Get-AdminOnlyProblem([string]$Path){
    $trusted=@('S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    $item=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    while($item -and $item.FullName.TrimEnd('\') -ine [IO.Path]::GetPathRoot($item.FullName).TrimEnd('\')){
        if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){return $item.FullName+' is a link'}
        $acl=$item.GetAccessControl()
        if($trusted -notcontains $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value){return $item.FullName+' is not owned by an administrator'}
        $writer=@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.AccessControlType -eq 'Allow' -and -not($_.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and $trusted -notcontains $_.IdentityReference.Value -and (([int64]$_.FileSystemRights -band 0x500D0156) -ne 0)})
        if($writer.Count){return $item.FullName+' can be changed by '+$writer[0].IdentityReference.Value}
        $item=if($item -is [IO.FileInfo]){$item.Directory}else{$item.Parent}
    }
    return $null
}

function Test-RooIndustriesWrittenAfterProtection([string]$Path,[string]$FixtureMarkerKey='') {
    $key=Get-Item -LiteralPath (Get-RooIndustriesMarkerKey $FixtureMarkerKey) -ErrorAction SilentlyContinue
    if(-not $key -or -not (Test-Path -LiteralPath $Path -PathType Leaf)){return $false}
    $full=[IO.Path]::GetFullPath($Path)
    $latest=$null
    for($directory=[IO.Path]::GetDirectoryName($full);$directory;$directory=[IO.Path]::GetDirectoryName($directory)){
        $name=Get-RooIndustriesDataRootMarkerName $directory
        if($null -eq $key.GetValue($name)){continue}
        $at=$key.GetValue($name+'|protected-at')
        if($null -eq $at){return $false}
        if($null -eq $latest -or [int64]$at -gt $latest){$latest=[int64]$at}
    }
    return ($null -ne $latest) -and ((Get-Item -LiteralPath $full -Force).CreationTimeUtc.ToFileTimeUtc() -gt $latest)
}

function Get-RooIndustriesUserFolder {
    param([switch]$Roaming,[string]$Sid=([Security.Principal.WindowsIdentity]::GetCurrent().User.Value),[string]$Profile=([Environment]::GetFolderPath('UserProfile')))
    $problem="The app could not use this Windows user's AppData folder settings. Choose an existing local folder on a fixed drive outside Windows and the app's install folder."
    if($Profile -notmatch '^[A-Za-z]:\\' -or -not [IO.Directory]::Exists($Profile)){throw $problem}
    $hive=Get-Item -LiteralPath ('Registry::HKEY_USERS\'+$Sid) -ErrorAction SilentlyContinue
    if(-not $hive){throw "The app could not read that Windows user's folder settings."}
    $key=Get-Item -LiteralPath ('Registry::HKEY_USERS\'+$Sid+'\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders') -ErrorAction SilentlyContinue
    $name=if($Roaming){'AppData'}else{'Local AppData'}
    $raw=if($key){$key.GetValue($name,$null,'DoNotExpandEnvironmentNames')}else{$null}
    if($null -eq $raw){$path=[IO.Path]::Combine($Profile,'AppData',$(if($Roaming){'Roaming'}else{'Local'}))}
    else {
        if($raw -isnot [string] -or $key.GetValueKind($name) -notin @('String','ExpandString')){throw $problem}
        $path=[regex]::Replace($raw,'%USERPROFILE%',[Text.RegularExpressions.MatchEvaluator]{param($match) $Profile},[Text.RegularExpressions.RegexOptions]::IgnoreCase)
    }
    if(-not $path -or $path -match '%.*%|[<>"|?*\x00-\x1F]' -or $path.StartsWith('\\?\') -or $path.StartsWith('\\.\')){throw $problem}
    if($Roaming -and $path.StartsWith('\\')){
        $parts=@($path.Substring(2).TrimEnd('\') -split '\\')
        if($parts.Count -lt 2 -or @($parts|Where-Object {-not $_ -or $_ -in @('.','..') -or $_.Contains(':')}).Count){throw $problem}
        return $path.TrimEnd('\')
    }
    if($path -notmatch '^[A-Za-z]:\\.+' -or $path.Substring(3).Contains(':') -or $path.TrimEnd('\').Substring(3) -match '(^|\\)\.{1,2}(\\|$)|\\{2}|[. ](\\|$)'){throw $problem}
    $path=[IO.Path]::GetFullPath($path).TrimEnd('\')
    if(-not $Roaming){
        if(([IO.DriveInfo]::new([IO.Path]::GetPathRoot($path))).DriveType -ne 'Fixed' -or -not [IO.Directory]::Exists($path)){throw $problem}
        for($directory=[IO.DirectoryInfo]::new($path);$null -ne $directory;$directory=$directory.Parent){if($directory.Attributes -band [IO.FileAttributes]::ReparsePoint){throw $problem}}
        $installRoot=Get-Variable -Name RooIndustriesInstallRoot -Scope Script -ErrorAction SilentlyContinue
        $installFolder=if($installRoot -and $installRoot.Value){[string]$installRoot.Value}else{Split-Path (Split-Path $script:RooIndustriesScriptsRoot -Parent) -Parent}
        foreach($blocked in @([Environment]::GetFolderPath('Windows'),[Environment]::GetFolderPath('ProgramFiles'),[Environment]::GetFolderPath('ProgramFilesX86'),$installFolder)){
            if($blocked){$blocked=[IO.Path]::GetFullPath($blocked)}
            if($blocked -and ($path -ieq $blocked.TrimEnd('\') -or $path.StartsWith($blocked.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase))){throw $problem}
        }
    }
    return $path
}

function Get-RooIndustriesLocalAppData {return Get-RooIndustriesUserFolder}
function Get-RooIndustriesRoamingAppData {return Get-RooIndustriesUserFolder -Roaming}

function Expand-RooIndustriesUserVariables([string]$Text) {
    if ($Text -notmatch '%[^%]+%') { return $Text }
    $profile=[Environment]::GetFolderPath('UserProfile')
    $values=@{USERPROFILE=$profile;LOCALAPPDATA=(Get-RooIndustriesLocalAppData);APPDATA=(Get-RooIndustriesRoamingAppData);TEMP=([IO.Path]::Combine($profile,'AppData','Local','Temp'));TMP=([IO.Path]::Combine($profile,'AppData','Local','Temp'));SystemRoot=([Environment]::GetFolderPath('Windows'));windir=([Environment]::GetFolderPath('Windows'));SystemDrive=([IO.Path]::GetPathRoot([Environment]::GetFolderPath('Windows')).TrimEnd('\'));ProgramFiles=([Environment]::GetFolderPath('ProgramFiles'));'ProgramFiles(x86)'=([Environment]::GetFolderPath('ProgramFilesX86'));ProgramData=([Environment]::GetFolderPath('CommonApplicationData'))}
    return [regex]::Replace($Text,'%([^%]+)%',[Text.RegularExpressions.MatchEvaluator]{param($match) if($values.ContainsKey($match.Groups[1].Value)){$values[$match.Groups[1].Value]}else{$match.Value}})
}

function Test-RooIndustriesDataRootMigrationInFlight([string]$Parent,[string]$Name) {
    $root=Get-RooIndustriesDataRootMarkerName (Join-Path $Parent $Name)
    foreach($folder in @(Get-ChildItem -LiteralPath $Parent -Directory -Filter ($Name+'.secure-*') -ErrorAction SilentlyContinue)){
        try {
            if($folder.Attributes -band [IO.FileAttributes]::ReparsePoint){continue}
            $acl=$folder.GetAccessControl();$trusted=@('S-1-5-32-544','S-1-5-18')
            if($trusted -notcontains $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value){continue}
            if(@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.AccessControlType -eq 'Allow' -and $trusted -notcontains $_.IdentityReference.Value -and (([int64]$_.FileSystemRights -band 0x500D0156) -ne 0)}).Count){continue}
            foreach($name in @('.migrating','.migrated')){
                $record=Get-RooIndustriesOperationState (Join-Path $folder.FullName $name)
                if($record.state -eq 'Finishing' -and $name -eq '.migrating'){return $true}
                $file=if($record.source){Get-Item -LiteralPath $record.source -Force -ErrorAction SilentlyContinue}
                if(-not $file -or $file.PSIsContainer -or ($file.Attributes -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Device)) -or $file.Length -gt 65536){continue}
                $stream=Open-RooIndustriesSharedRead $file.FullName
                try {
                    if($stream.Length -gt 65536){continue}
                    $reader=[IO.StreamReader]::new($stream,[Text.UTF8Encoding]::new($false,$true))
                    try {$manifest=$reader.ReadToEnd()|ConvertFrom-Json -ErrorAction Stop} finally {$reader.Dispose()}
                } finally {$stream.Dispose()}
                if($manifest.source -is [string] -and (Get-RooIndustriesDataRootMarkerName $manifest.source) -ceq $root){return $true}
            }
        } catch {continue}
    }
    return $false
}

function Get-RooIndustriesLocalDataRoot {
    param([string]$LocalData=(Get-RooIndustriesLocalAppData),[switch]$Protected,[string]$FixtureMarkerKey='')
    if(-not $PSBoundParameters.ContainsKey('LocalData')){
        $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $key=Get-Item -LiteralPath (Get-RooIndustriesMarkerKey $FixtureMarkerKey) -ErrorAction SilentlyContinue
        $roots=@(if($key){$key.GetValueNames()|Where-Object {-not $_.Contains('|') -and (Split-Path $_ -Leaf) -in @('RooOptimizationSuite','RooIndustriesOptimizationSuite') -and $key.GetValue($_,$null,'DoNotExpandEnvironmentNames') -eq $sid}})
        foreach($leaf in @('RooOptimizationSuite','RooIndustriesOptimizationSuite')){
            $owner=if($key){$key.GetValue((Get-RooIndustriesDataRootMarkerName (Join-Path $LocalData $leaf)),$null,'DoNotExpandEnvironmentNames')}else{$null}
            if($null -ne $owner -and $owner -cne $sid){throw 'The protected data folder marker belongs to another Windows user.'}
        }
        $parent=Get-RooIndustriesDataRootMarkerName $LocalData
        foreach($marked in $roots){
            if((Get-RooIndustriesDataRootMarkerName (Split-Path $marked -Parent)) -ine $parent){throw "This Windows user's AppData folder setting changed or names several protected folders. The app kept the existing data. Restore the folder setting before opening the app again."}
            try {
                if(-not (Test-Path -LiteralPath $marked -PathType Container)){throw 'The marked data folder is missing.'}
                Assert-RooIndustriesProtectedFolder $marked
            } catch {throw ('The app kept the existing data because its protected folder is missing or damaged. Open the app once as an administrator to repair it. '+$_.Exception.Message)}
        }
    }
    $legacy=Join-Path $LocalData $script:RooIndustriesLegacyIdentity.dataFolder
    if(Test-RooIndustriesDataRootMigrationInFlight $LocalData $script:RooIndustriesLegacyIdentity.dataFolder){throw 'The app is preparing your saved settings. Try again in a moment.'}
    $current=Join-Path $LocalData 'RooIndustriesOptimizationSuite'
    $root=if((Test-Path -LiteralPath $legacy -PathType Container) -and -not ((Test-RooIndustriesDataRootMarked $current $FixtureMarkerKey) -and -not (Test-RooIndustriesDataRootMarked $legacy $FixtureMarkerKey))){$legacy}else{$current}
    if($Protected){Assert-RooIndustriesProtectedFolder $root}
    return $root
}

$script:RooIndustriesClearedPrefixes=@('DOTNET_','COMPlus_','CORECLR_','COR_','COREHOST_')
$script:RooIndustriesPinnedVariables=@('DOTNET_EnableDiagnostics','COMPlus_EnableDiagnostics','DOTNET_EnableDiagnostics_IPC','COMPlus_EnableDiagnostics_IPC','DOTNET_EnableDiagnostics_Debugger','COMPlus_EnableDiagnostics_Debugger','DOTNET_EnableDiagnostics_Profiler','COMPlus_EnableDiagnostics_Profiler')

$script:RooIndustriesScriptsRoot=$PSScriptRoot

function Get-RooIndustriesLaunchProblem([string]$Text,[switch]$Bare) {
    if([string]::IsNullOrEmpty($Text)){return 'is empty'}
    if($Text -match '["?^*<>|\r\n]'){return 'contains a character that cannot be passed to the clean launcher'}
    if($Bare -and $Text -match '[&(),;=!%]'){return 'contains a character that needs quoting, but has no space for the console host to quote it by'}
    return $null
}

function New-RooIndustriesElevatedTaskAction {
    param([Parameter(Mandatory=$true)][string]$Executable,[string[]]$ArgumentList=@(),[Parameter(Mandatory=$true)][string]$WorkingDirectory)
    $system=[Environment]::GetFolderPath('System')
    $windows=[Environment]::GetFolderPath('Windows')
    if($null -ne ($problem=Get-RooIndustriesLaunchProblem $windows -Bare:(-not $windows.Contains(' ')))){throw ('Cannot register the elevated task because the Windows folder '+$problem+'.')}
    $launcher=Join-Path $script:RooIndustriesScriptsRoot 'Start-RooIndustriesHelper.cmd'
    if(-not (Test-Path -LiteralPath $launcher -PathType Leaf)){throw 'App files are missing or damaged. Install the app again.'}
    $parts=@($Executable)+@($ArgumentList)
    if($parts.Count -gt 4){throw 'The clean launcher starts a program with at most three arguments.'}
    foreach($part in $parts){if($null -ne ($problem=Get-RooIndustriesLaunchProblem $part)){throw ('Cannot register the elevated task because "'+$part+'" '+$problem+'.')}}
    if($null -ne ($problem=Get-RooIndustriesLaunchProblem $launcher -Bare:(-not $launcher.Contains(' ')))){throw ('Cannot register the elevated task because the install folder "'+$launcher+'" '+$problem+'.')}
    if(([regex]::Matches($windows+$launcher+($parts -join ''),'%')).Count -gt 1){throw 'Cannot register the elevated task because its paths contain more than one % character, which the command interpreter could expand later.'}
    $payload=' ?'+($parts -join '?')
    return New-ScheduledTaskAction -Execute (Join-Path $system 'conhost.exe') -Argument ('--headless "'+(Join-Path $system 'cmd.exe')+'" /d /e:on /v:off /c set "SystemRoot='+$windows+'"&call "'+$launcher+'" "'+$payload+'"') -WorkingDirectory $WorkingDirectory
}

function Get-RooIndustriesDevelopmentDotNet {
    param([Parameter(Mandatory=$true)][string]$HostDirectory)
    $options=$null
    try {$options=(Get-Content -LiteralPath (Join-Path $HostDirectory 'Optimizer.Host.runtimeconfig.json') -Raw -ErrorAction Stop|ConvertFrom-Json).runtimeOptions} catch {}
    if(-not $options -or (-not $options.framework -and -not $options.frameworks)){throw 'App files are missing or damaged. Install the app again.'}
    $candidate=Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'
    if(Test-Path -LiteralPath $candidate){return $candidate}
    return (Get-Command dotnet.exe -ErrorAction Stop).Source
}

function Stop-RooIndustriesProcess([int]$ProcessId,$Created,[long]$Precision,[string]$Image,[int]$TimeoutMilliseconds) {
    $outcome=@(Stop-RooIndustriesProcesses @([pscustomobject]@{processId=$ProcessId;created=$Created;precision=$Precision;image=$Image}) $TimeoutMilliseconds)[0]
    if($outcome.exception){throw $outcome.exception}
    if($outcome.result -eq 'Error'){throw [ComponentModel.Win32Exception]::new($outcome.code)}
    $outcome.result
}

function ConvertTo-RooIndustriesFileTime($Created) {
    $known=0L
    if($Created -is [datetime]){return $Created.ToUniversalTime().ToFileTimeUtc()}
    if([long]::TryParse([string]$Created,[ref]$known)){return $known}
    -1L
}

function Stop-RooIndustriesProcesses($Targets,[int]$TimeoutMilliseconds) {
    if(@($Targets).Count -eq 0){return}
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $loadError=$null
    if(-not ('RooIndustries.Optimization.ProcessOutput.ProcessStop' -as [type])){
        try {
            $source=Join-Path $PSScriptRoot 'RooIndustriesProcessStop.cs'
            if(-not (Test-Path -LiteralPath $source)){$source=Join-Path $PSScriptRoot '..\native\ProcessOutput\RooIndustriesProcessStop.cs'}
            Add-Type -Path $source
        } catch {$loadError=$_}
    }
    $outcomes=@(foreach($target in @($Targets)){
        $outcome=[pscustomobject]@{target=$target;handle=$null;result='Error';code=0;exception=$loadError}
        if(-not $loadError){
            try {
                $known=ConvertTo-RooIndustriesFileTime $target.created
                $handle=$null;$code=0
                $result=[RooIndustries.Optimization.ProcessOutput.ProcessStop]::Open([int]$target.processId,$known,[long]$target.precision,[string]$target.image,[ref]$handle,[ref]$code)
                $outcome.handle=$handle
                if($result -eq 'Running'){$result=[RooIndustries.Optimization.ProcessOutput.ProcessStop]::Request([int]$target.processId,$handle,[ref]$code)}
                $outcome.result=[string]$result;$outcome.code=$code
            } catch {$outcome.result='Error';$outcome.exception=$_}
        }
        $outcome
    })
    foreach($outcome in $outcomes){
        try {
            if($outcome.result -eq 'Running'){
                $code=0
                $outcome.result=[string][RooIndustries.Optimization.ProcessOutput.ProcessStop]::Confirm([int]$outcome.target.processId,$outcome.handle,[int][Math]::Max(0,$TimeoutMilliseconds-$clock.ElapsedMilliseconds),[ref]$code)
                $outcome.code=$code
            }
        } catch {$outcome.result='Error';$outcome.exception=$_}
        finally {if($outcome.handle){$outcome.handle.Dispose()}}
    }
    $outcomes
}

function Get-RooIndustriesTemporaryPrefix([string]$Path) {
    $name = [IO.Path]::GetFileName($Path)
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { $name = $name.ToUpperInvariant() }
    $name = [Text.Encoding]::UTF8.GetBytes($name)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($name)).Replace('-', '').Substring(0, 16) + '.' } finally { $sha.Dispose() }
}

function New-RooIndustriesTemporaryPath([string]$Path) {
    $temporary = [IO.Path]::GetFullPath($Path) + '.' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.tmp'
    return Get-RooIndustriesExtendedPath $temporary
}

function Get-RooIndustriesExtendedPath([string]$Full) {
    if ($Full.Length -le 259 -or $Full.StartsWith('\\') -or [Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return $Full }
    return '\\?\' + $Full
}

function Get-RooIndustriesRecordName([string]$Leaf) {
    if ($Leaf -cmatch '^[0-9A-F]{16}\.[0-9a-f]{8}\.tmp$' -or $Leaf -cnotmatch '^(.+)\.(?:[0-9a-f]{8}|[0-9a-fA-F]{32})\.tmp$') { return $null }
    return $Matches[1]
}

function Get-RooIndustriesOperationState([string]$Path, [string]$ExpectedSha256 = '', [double]$SettleSeconds = 5) {
    $full = [IO.Path]::GetFullPath($Path)
    while ($true) {
        $real = [IO.FileInfo]::new($full)
        if ($real.Exists) { return [pscustomobject]@{ path=$full; state='Live'; source=$full; time=$real.LastWriteTimeUtc } }
        $left = @(Get-RooIndustriesOperationTemporaries $full | Sort-Object @{e={$_.LastWriteTimeUtc};Descending=$true}, Name)
        $fresh = @($left | Where-Object { ([DateTime]::UtcNow - $_.LastWriteTimeUtc).TotalSeconds -lt $SettleSeconds })
        if ($fresh.Count -gt 0) { return [pscustomobject]@{ path=$full; state='Finishing'; source=$null; time=$fresh[0].LastWriteTimeUtc } }
        $plain = { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and (Test-RooIndustriesOperationComplete $_.FullName $ExpectedSha256) }
        $settled = @($left | Where-Object $plain)
        if ($settled.Count -gt 0) { return [pscustomobject]@{ path=$full; state='Recoverable'; source=$settled[0].FullName; time=$settled[0].LastWriteTimeUtc } }
        if ([IO.File]::Exists($full)) { continue }
        if ($left.Count -gt 0) { return [pscustomobject]@{ path=$full; state='Corrupt'; source=$null; time=$left[0].LastWriteTimeUtc } }
        return [pscustomobject]@{ path=$full; state='Missing'; source=$null; time=$null }
    }
}

function Test-RooIndustriesOperationPresent($Record) { return $Record.state -in @('Live', 'Finishing', 'Recoverable') }

function Test-RooIndustriesOperationRecordList($Records) {
    if ($Records -isnot [array]) { return $false }
    $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($record in $Records) {
        if ($record -isnot [pscustomobject] -or ((@($record.PSObject.Properties.Name) | Sort-Object) -join ',') -cne 'path,present,source,state,time') { return $false }
        if ($record.path -isnot [string] -or -not $record.path -or -not $paths.Add($record.path)) { return $false }
        if ($record.state -isnot [string] -or $record.state -cnotin @('Missing', 'Live', 'Corrupt', 'Finishing', 'Recoverable')) { return $false }
        if ($record.present -isnot [bool] -or $record.present -ne (Test-RooIndustriesOperationPresent $record)) { return $false }
        if ($null -ne $record.source -and $record.source -isnot [string]) { return $false }
        $time = $record.time
        $parsed = [DateTime]::MinValue
        if ($time -isnot [DateTime] -and -not ($time -is [string] -and $time -match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,7})?(Z|[+-]\d\d:\d\d)?$' -and [DateTime]::TryParse($time, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed))) { return $false }
    }
    return $true
}

function Get-RooIndustriesOperationStates([string]$Folder, [string]$Filter) {
    if (-not [IO.Directory]::Exists($Folder)) { return @() }
    $names = @(Get-ChildItem -LiteralPath (Get-RooIndustriesExtendedPath $Folder) -Filter $Filter -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    foreach ($left in @(Get-RooIndustriesFolderTemporaries $Folder)) {
        $name = Get-RooIndustriesRecordName $left.Name
        if ($null -ne $name -and $name -like $Filter) { $names += $name }
    }
    return @($names | Sort-Object -Unique | ForEach-Object { Get-RooIndustriesOperationState (Join-Path $Folder $_) })
}

function Get-RooIndustriesOperationListing([string]$Folder, [string]$Filter) {
    return @(Get-RooIndustriesOperationStates $Folder $Filter | Where-Object { Test-RooIndustriesOperationPresent $_ } | ForEach-Object { $_.path })
}

function New-RooIndustriesTemporaryFile([string]$Path) {
    if (-not ('RooIndustriesTemporaryFile' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
public sealed class RooIndustriesTemporaryFile : IDisposable {
    static readonly bool Windows = Environment.OSVersion.Platform == PlatformID.Win32NT;
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(
        string name, int access, FileShare share, IntPtr security, FileMode mode, int flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, byte[] information, int length);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle file, byte[] information);
    [DllImport("libc", SetLastError = true)]
    static extern int fstat(int file, byte[] status);
    [DllImport("libc", SetLastError = true)]
    static extern int lstat(string name, byte[] status);
    public readonly string Name;
    public readonly FileStream Stream;
    readonly string target;
    string identity;
    bool held = true, finished, published;
    RooIndustriesTemporaryFile(string name, string path, FileStream stream) { Name = name; target = path; Stream = stream; }
    public static RooIndustriesTemporaryFile Create(string name, string path) {
        if (!Windows) {
            try { return new RooIndustriesTemporaryFile(name, path, new FileStream(name, FileMode.CreateNew, FileAccess.Write, FileShare.Read, 1)); }
            catch (IOException) { if (File.Exists(name)) return null; throw; }
        }
        SafeFileHandle file = CreateFileW(name, 0x40010000, FileShare.Read, IntPtr.Zero, FileMode.CreateNew, 0, IntPtr.Zero);
        if (!file.IsInvalid) return new RooIndustriesTemporaryFile(name, path, new FileStream(file, FileAccess.Write, 1));
        if (Marshal.GetLastWin32Error() != 80) Fail();
        return null;
    }
    public void Publish() {
        Stream.Flush(true);
        finished = true;
        if (Windows) {
            FileInfo current = new FileInfo(target);
            byte[] basic = new byte[40];
            if (current.Exists) BitConverter.GetBytes(current.CreationTimeUtc.ToFileTimeUtc()).CopyTo(basic, 0);
            if (!SetFileInformationByHandle(Stream.SafeFileHandle, 0, basic, basic.Length)) Fail();
            if (Renamed(22, 3)) { published = true; return; }
            int refused = Marshal.GetLastWin32Error();
            if (refused != 1 && refused != 50 && refused != 87) Fail();
            if (Renamed(3, 1)) { published = true; return; }
            identity = Identity(Stream.SafeFileHandle);
            Stream.Dispose();
            held = false;
        }
        if (!Ours()) throw new IOException("Another program replaced the temporary file " + Name + ". It was left as it is.");
        try {
            if (File.Exists(target)) File.Replace(Name, target, null);
            else File.Move(Name, target);
        } catch (IOException error) {
            int code = error.HResult & 0xffff;
            if ((code != 1176 && code != 1177) || File.Exists(target)) throw;
            File.Move(Name, target);
        }
        published = true;
    }
    public void Dispose() {
        try {
            if (published || finished && !File.Exists(target)) return;
            if (held && Windows) SetFileInformationByHandle(Stream.SafeFileHandle, 4, new byte[] { 1 }, 1);
            else if (Ours()) File.Delete(Name);
        } finally { Stream.Dispose(); }
    }
    bool Renamed(int kind, byte flags) {
        byte[] name = Encoding.Unicode.GetBytes(target);
        int offset = IntPtr.Size == 8 ? 20 : 12;
        byte[] rename = new byte[offset + name.Length + 8];
        rename[0] = flags;
        BitConverter.GetBytes(name.Length).CopyTo(rename, offset - 4);
        name.CopyTo(rename, offset);
        return SetFileInformationByHandle(Stream.SafeFileHandle, kind, rename, rename.Length);
    }
    bool Ours() {
        if (held) identity = Identity(Stream.SafeFileHandle);
        if (!Windows) {
            byte[] status = new byte[256];
            return lstat(Name, status) == 0 && BitConverter.ToString(status, 0, 16) == identity;
        }
        using (SafeFileHandle file = CreateFileW(Name, 0x80, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero, FileMode.Open, 0x200000, IntPtr.Zero))
            return !file.IsInvalid && Identity(file) == identity;
    }
    static string Identity(SafeFileHandle file) {
        byte[] status = new byte[256];
        if (!Windows) {
            if (fstat(file.DangerousGetHandle().ToInt32(), status) != 0) throw new IOException("The temporary file could not be read.");
            return BitConverter.ToString(status, 0, 16);
        }
        if (!GetFileInformationByHandle(file, status)) Fail();
        return BitConverter.ToString(status, 28, 4) + BitConverter.ToString(status, 44, 8);
    }
    static void Fail() { Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error()); }
}
'@
    }
    $full = [IO.Path]::GetFullPath($Path)
    for ($attempt = 0; $attempt -lt 16; $attempt++) {
        $file = [RooIndustriesTemporaryFile]::Create((New-RooIndustriesTemporaryPath $full), $full)
        if ($file) { return $file }
    }
    throw ('Every temporary name next to ' + $full + ' is taken.')
}

function Open-RooIndustriesSharedRead([string]$Path) {
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    return [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
}

function Read-RooIndustriesSharedText([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Container) { return Get-Content -LiteralPath $Path -Raw }
    $stream = Open-RooIndustriesSharedRead (Convert-Path -LiteralPath $Path)
    $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function ConvertFrom-RooIndustriesOperationBytes([byte[]]$Bytes) {
    $reader = [IO.StreamReader]::new([IO.MemoryStream]::new($Bytes), [Text.UTF8Encoding]::new($false), $true)
    try { return $reader.ReadToEnd().TrimStart([char]0xfeff) } finally { $reader.Dispose() }
}

function Get-RooIndustriesFolderTemporaries([string]$Directory) {
    $files = Get-ChildItem -LiteralPath (Get-RooIndustriesExtendedPath $Directory) -Filter '*.tmp' -File -Force -ErrorAction SilentlyContinue
    return @($files | ForEach-Object { $long = Get-RooIndustriesExtendedPath $_.FullName; if ($long -ceq $_.FullName) { $_ } else { [IO.FileInfo]::new($long) } })
}

function Get-RooIndustriesOperationTemporaries([string]$Full) {
    $directory = [IO.Path]::GetDirectoryName($Full)
    if (-not [IO.Directory]::Exists($directory)) { return @() }
    $prefix = Get-RooIndustriesTemporaryPrefix $Full
    $name = [IO.Path]::GetFileName($Full)
    $legacy = { $_.Name -cmatch '^[0-9A-F]{16}\.[0-9a-f]{8}\.tmp$' -and $_.Name.StartsWith($prefix, [StringComparison]::Ordinal) }
    return @(Get-RooIndustriesFolderTemporaries $directory | Where-Object { (& $legacy) -or (Get-RooIndustriesRecordName $_.Name) -ieq $name })
}

function Test-RooIndustriesOperationComplete([string]$Path, [string]$ExpectedSha256 = '') {
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    try {
        $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        $buffer = [IO.MemoryStream]::new()
        try { $stream.CopyTo($buffer) }
        finally { $stream.Dispose() }
        $bytes = $buffer.ToArray()
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $digest = [BitConverter]::ToString($hash.ComputeHash($bytes)).Replace('-', '') }
        finally { $hash.Dispose() }
        if ($ExpectedSha256 -and $digest -ne $ExpectedSha256) { return $false }
        $text = ConvertFrom-RooIndustriesOperationBytes $bytes
        if ([string]::IsNullOrWhiteSpace($text)) { return $false }
        return $null -ne ($text | ConvertFrom-Json)
    } catch { return $false }
}

function Test-RooIndustriesOperationWriteStarted([string]$Path) {
    return Test-RooIndustriesOperationPresent (Get-RooIndustriesOperationState $Path)
}

function Assert-RooIndustriesOperationLease([string]$Full, [IO.FileStream]$Lease) {
    if (-not $Lease.CanWrite -or $Lease.Name -ne ($Full + '.lock')) { throw ('Only the lock for ' + $Full + ' may publish it.') }
}

function Clear-RooIndustriesOperationLeftovers([string]$Full) {
    foreach ($left in @(Get-RooIndustriesOperationTemporaries $Full)) {
        try { [IO.File]::Delete($left.FullName) } catch { }
    }
}

function Read-RooIndustriesOperationBytes {
    param([Parameter(Mandatory=$true)][string]$Path, [string]$ExpectedSha256 = '', [switch]$Optional)
    $full = [IO.Path]::GetFullPath($Path)
    for ($attempt = 0; ; $attempt++) {
        $record = Get-RooIndustriesOperationState $full $ExpectedSha256
        $source = $record.source
        if ($record.state -eq 'Finishing' -and $attempt -ge 40) {
            throw [IO.FileNotFoundException]::new('The last apply is still finishing. Try again in a moment.', $full)
        }
        if ($null -eq $source -and $record.state -ne 'Finishing' -and $attempt -ge 2) {
            if ($Optional) { return $null }
            $source = $full
        }
        if ($null -eq $source) { Start-Sleep -Milliseconds 5; continue }
        try {
            $stream = [IO.FileStream]::new($source, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try { $buffer = [IO.MemoryStream]::new(); $stream.CopyTo($buffer) } finally { $stream.Dispose() }
            return [pscustomobject]@{ full=$full; source=$source; bytes=$buffer.ToArray() }
        }
        catch {
            $failure = $_.Exception
            if ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
            if ($failure -is [IO.FileNotFoundException] -and $null -ne $record.source) { continue }
            if ($attempt -lt 40 -and $failure -is [IO.IOException] -and ($failure.HResult -band 0xffff) -eq 32) { Start-Sleep -Milliseconds 25; continue }
            throw
        }
    }
}

function Read-RooIndustriesOperationJson {
    param([Parameter(Mandatory=$true)][string]$Path, [string]$ExpectedSha256 = '', [IO.FileStream]$Lease, [switch]$Optional)
    if ($Lease) { Assert-RooIndustriesOperationLease ([IO.Path]::GetFullPath($Path)) $Lease }
    $read = Read-RooIndustriesOperationBytes $Path $ExpectedSha256 -Optional:$Optional
    if ($null -eq $read) { return $null }
    $full, $source, $bytes = $read.full, $read.source, $read.bytes
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $digest = ([BitConverter]::ToString($hash.ComputeHash($bytes))).Replace('-','').ToLowerInvariant() } finally { $hash.Dispose() }
    if ($ExpectedSha256 -and $digest -ne $ExpectedSha256) { throw 'Reviewed input bytes changed; create and review a fresh preview.' }
    $text = ConvertFrom-RooIndustriesOperationBytes $bytes
    if ([string]::IsNullOrWhiteSpace($text)) { throw ('The operation file is empty: ' + $full) }
    $data = $text | ConvertFrom-Json
    if ($Lease) {
        if ($source -ne $full) { [IO.File]::Move($source, $full) }
        Clear-RooIndustriesOperationLeftovers $full
    }
    return [pscustomobject]@{ sha256=$digest; data=$data }
}
