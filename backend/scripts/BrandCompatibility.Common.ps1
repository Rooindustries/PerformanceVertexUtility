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

function Assert-RooIndustriesPathSegment([string]$Value,[string]$Name) {
    $problem=if($Value -notmatch '\S' -or $Value -eq ''){'is empty'}
    elseif($Value -match '[\\/]'){'holds a folder separator'}
    elseif($Value -match ':'){'holds a drive or stream colon'}
    elseif($Value -match '[\x00-\x1F<>"|?*]'){'holds a character Windows does not allow in a name'}
    elseif($Value -match '^ '){'starts with a space'}
    elseif($Value -match '[. ]\z'){'ends in a dot or space'}
    elseif($Value.ToUpperInvariant() -cmatch '^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(COM|LPT)[0-9\u00B9\u00B2\u00B3]) *(\.|\z)'){'is a Windows device name'}
    elseif($Value.Length -gt 255){'is longer than a Windows name can be'}
    if($problem){throw ('STATE_ID_NOT_SEGMENT: '+$Name+' '+$problem+', so it was not used as a folder name.')}
    return $Value
}

function Join-RooIndustriesPathSegment([string]$Parent,[string]$Value,[string]$Name,[int]$Reserve=30) {
    $path=Join-Path $Parent (Assert-RooIndustriesPathSegment $Value $Name)
    if($path.Length+$Reserve -gt 259){throw ('STATE_ID_NOT_SEGMENT: '+$Name+' makes a path longer than Windows allows, so it was not used as a folder name.')}
    $entry=@(Get-ChildItem -LiteralPath $Parent -Filter $Value -Force -ErrorAction SilentlyContinue|Where-Object{[string]::CompareOrdinal($_.Name,$Value) -eq 0})
    if((Test-Path -LiteralPath $path) -and -not $entry.Count){throw ('STATE_ID_NOT_SEGMENT: '+$Name+' is another spelling of a folder with a different name, so it was not used as a folder name.')}
    if(@($entry|Where-Object{[int]$_.Attributes -band 1024}).Count){throw ('STATE_ID_NOT_SEGMENT: '+$Name+' names a link to another place, so it was not used as a folder name.')}
    return $path
}

function Join-RooIndustriesSessionFile([string]$SessionDirectory,[string]$Name) {
    return Join-RooIndustriesPathSegment $SessionDirectory $Name ('The session file '+$Name) 0
}

function Get-RooIndustriesSessionFilePaths([string]$SessionDirectory) {
    return [pscustomobject]@{
        Session = Join-RooIndustriesSessionFile $SessionDirectory 'session.json'
        Backup = Join-RooIndustriesSessionFile $SessionDirectory 'backup.json'
        Events = Join-RooIndustriesSessionFile $SessionDirectory 'events.jsonl'
    }
}

function Resolve-RooIndustriesSessionBackupFile([string]$SessionPath,[string]$SavedPath) {
    if ([string]::IsNullOrWhiteSpace($SavedPath)) { return '' }
    $expected = Join-RooIndustriesSessionFile (Split-Path $SessionPath -Parent) 'backup.json'
    if (-not [string]::Equals([IO.Path]::GetFullPath($SavedPath), [IO.Path]::GetFullPath($expected), [StringComparison]::OrdinalIgnoreCase)) { throw 'STATE_ID_MISMATCH: The backup this session names is outside its session folder, so nothing was restored.' }
    return $expected
}

function Get-RooIndustriesSessionFiles([string]$StateRoot) {
    if (-not (Test-Path -LiteralPath $StateRoot -PathType Container)) { return @() }
    return @(foreach ($folder in @(Get-ChildItem -LiteralPath $StateRoot -Directory -Force)) {
        try { $path = Join-RooIndustriesSessionFile (Join-RooIndustriesPathSegment $StateRoot $folder.Name 'The session id' 0) 'session.json' } catch { continue }
        if (Test-Path -LiteralPath $path -PathType Leaf) { Get-Item -LiteralPath $path -Force }
    })
}

function Assert-RooIndustriesGuidSegment([string]$Value,[string]$Name) {
    if($Value -cnotmatch '^[0-9a-f]{32}\z'){throw ('STATE_ID_NOT_SEGMENT: '+$Name+' is not an id the app generated, so it was not used as a folder name.')}
    return $Value
}

function Test-RooIndustriesCleanupReparsePath {
    param([string]$Path, [switch]$Recurse)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Split-Path $Path -IsAbsolute)) { return $true }
    $current = $Path
    $target = $null
    $found = $false
    while (-not [string]::IsNullOrWhiteSpace($current)) {
        try { $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop }
        catch [System.Management.Automation.ItemNotFoundException] { if ($found) { return $true }; $item = $null }
        catch { return $true }
        if ($null -ne $item) {
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $true }
            if ($current -eq $Path) { $target = $item }
            $found = $true
        }
        $parent = Split-Path $current -Parent
        if ($parent -eq $current) { break }
        $current = $parent
    }
    if ($Recurse -and $null -ne $target -and $target.PSIsContainer) {
        $pending = @{ 0 = $Path }
        $count = 1
        for ($index = 0; $index -lt $count; $index++) {
            try { $children = @(Get-ChildItem -LiteralPath $pending[$index] -Force -ErrorAction Stop) } catch { return $true }
            $pending.Remove($index)
            foreach ($child in $children) {
                if ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $true }
                if ($child.PSIsContainer) { $pending[$count] = $child.FullName; $count++ }
            }
        }
    }
    return $false
}

function Invoke-RooIndustriesFileHost([string]$Command, [string]$Path, [hashtable]$Request = @{}, [string]$DevelopmentHost = '', [string]$DevelopmentDotNet = '') {
    $repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $hostDirectory = Join-Path $repoRoot 'backend\bin\optimizer'
    $checkout = Test-Path -LiteralPath (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -PathType Leaf
    $dotNet = ''
    if ($checkout -and $DevelopmentHost) { $hostDirectory = $DevelopmentHost; $dotNet = $DevelopmentDotNet }
    elseif ($checkout) { $dotNet = $env:ROO_INDUSTRIES_DOTNET_EXE }
    $hostArgs = @(Join-Path $hostDirectory 'Optimizer.Host.dll')
    if ((Test-Path -LiteralPath (Join-Path $hostDirectory 'hostpolicy.dll') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $hostDirectory 'Optimizer.Host.exe') -PathType Leaf)) { $dotNet = Join-Path $hostDirectory 'Optimizer.Host.exe'; $hostArgs = @() }
    elseif (-not $checkout) { throw 'App files are missing or damaged. Install the app again.' }
    if (-not $dotNet) { $dotNet = Get-RooIndustriesDevelopmentDotNet $hostDirectory }
    $Request.schemaVersion = 1; $Request.repoRoot = $repoRoot; $Request.confirm = $true; $Request.fileTargets = @([System.IO.Path]::GetFullPath($Path))
    $json = $Request | ConvertTo-Json -Compress -Depth 8
    $OutputEncoding = [Text.UTF8Encoding]::new($false)
    $previousRoot = [Environment]::GetEnvironmentVariable('DOTNET_ROOT', 'Process')
    try {
        if ($hostArgs.Count -gt 0) { $env:DOTNET_ROOT = Split-Path $dotNet -Parent }
        $output = @($json | & $dotNet @hostArgs $Command '-') -join "`n"
        $code = $LASTEXITCODE
    } finally { [Environment]::SetEnvironmentVariable('DOTNET_ROOT', $previousRoot, 'Process') }
    $result = $null
    try { $result = $output | ConvertFrom-Json } catch { }
    if ($code -ne 0 -or $null -eq $result -or $result.status -ne 'completed') { throw ('Cleanup could not finish with ' + $Path + ': ' + $(if ($result.error.message) { [string]$result.error.message } else { 'exit ' + $code })) }
    return $result.data
}

function Remove-RooIndustriesTree([string]$Path, [string]$DevelopmentHost = '', [string]$DevelopmentDotNet = '', [switch]$EmptyOnly) {
    $data = Invoke-RooIndustriesFileHost $(if ($EmptyOnly) { 'empty-folder-delete' } else { 'tree-delete' }) $Path @{} $DevelopmentHost $DevelopmentDotNet
    if ($EmptyOnly) { return [bool]$data.deleted }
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
    if($Profile -cnotmatch '^[A-Za-z]:\\' -or -not [IO.Directory]::Exists($Profile)){throw $problem}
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
    if($path -cnotmatch '^[A-Za-z]:\\.+' -or $path.Substring(3).Contains(':') -or $path.TrimEnd('\').Substring(3) -match '(^|\\)\.{1,2}(\\|$)|\\{2}|[. ](\\|$)'){throw $problem}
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
            foreach($marker in @('.migrating','.migrated')){
                $file=Get-Item -LiteralPath (Join-Path $folder.FullName $marker) -Force -ErrorAction SilentlyContinue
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
$script:RooIndustriesRelease = $false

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

function Import-RooIndustriesProcessStop {
    if('RooIndustries.Optimization.ProcessOutput.ProcessStop' -as [type]){return}
    $source=Join-Path $PSScriptRoot 'RooIndustriesProcessStop.cs'
    if(-not (Test-Path -LiteralPath $source)){$source=Join-Path $PSScriptRoot '..\native\ProcessOutput\RooIndustriesProcessStop.cs'}
    Add-Type -Path $source
}

function Stop-RooIndustriesProcesses($Targets,[int]$TimeoutMilliseconds) {
    if(@($Targets).Count -eq 0){return}
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $loadError=$null
    try {Import-RooIndustriesProcessStop} catch {$loadError=$_}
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
    $name = (Get-RooIndustriesTemporaryPrefix $Path) + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.tmp'
    return Join-RooIndustriesPathSegment ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))) $name 'The temporary file' 0
}

function Get-RooIndustriesPublicationSource {
    return @'
namespace RooIndustries.Storage
{
    using System;
    using System.IO;
    using System.Runtime.InteropServices;
    using System.Security.Cryptography;
    using System.Security.Principal;
    using System.Text;
    using System.Threading;
    using Microsoft.Win32.SafeHandles;

    public sealed class Publication : IDisposable
    {
        public const int DeleteOnClose = 0x04000000;
        const uint HardLinks = 0x00400000;
        const uint SynchronizeAndModify = 0x100001;
        readonly Mutex mutex;
#if GOVERNOR_TEST_HOOKS
        internal static Action<string> Step;
#endif

        public static bool SupportsLinks(string path)
        {
            string folder = Path.GetDirectoryName(Path.GetFullPath(path));
            string unc = new string(Path.DirectorySeparatorChar, 2);
            string extended = unc + "?" + Path.DirectorySeparatorChar;
            if (folder.StartsWith(unc, StringComparison.Ordinal)
                && (!folder.StartsWith(extended, StringComparison.Ordinal)
                    || folder.StartsWith(extended + "UNC" + Path.DirectorySeparatorChar,
                        StringComparison.OrdinalIgnoreCase))) return false;
            var volume = new StringBuilder(Math.Max(260, folder.Length + 2));
            if (!GetVolumePathName(folder, volume, volume.Capacity)) Fail();
            string root = volume.ToString();
            if (GetDriveType(root) == 4) return false;
            uint flags;
            if (!GetVolumeInformation(root, IntPtr.Zero, 0, IntPtr.Zero, IntPtr.Zero, out flags, IntPtr.Zero, 0))
                Fail();
            return (flags & HardLinks) != 0;
        }

        public static string Canonical(string path)
        {
            string existing = Path.GetFullPath(path).TrimEnd(Path.DirectorySeparatorChar);
            string rest = "";
            while (!Directory.Exists(existing))
            {
                string parent = Path.GetDirectoryName(existing);
                if (String.IsNullOrEmpty(parent)) break;
                rest = Path.Combine(Path.GetFileName(existing), rest);
                existing = parent;
            }
            var buffer = new StringBuilder(1024);
            uint length = GetLongPathName(existing, buffer, (uint)buffer.Capacity);
            string full = length == 0 || length >= buffer.Capacity ? existing : buffer.ToString();
            string combined = rest.Length == 0 ? full : Path.Combine(full, rest);
            return Path.GetFullPath(combined).TrimEnd(Path.DirectorySeparatorChar);
        }

        public static string Marker(string folder) { return Canonical(folder).ToUpperInvariant(); }

        public static string MutexName(string marker)
        {
            using (var sha = SHA256.Create())
                return "Global" + Path.DirectorySeparatorChar + "RooIndustriesGovernorSecure-" +
                    BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(marker)), 0, 16).Replace("-", "");
        }

        public static Mutex Open(string marker)
        {
            string user;
            using (var identity = WindowsIdentity.GetCurrent()) user = identity.User.Value;
            string rights = "D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;" + user + ")S:(ML;;NW;;;ME)";
            var attributes = new SecurityAttributes();
            attributes.Length = Marshal.SizeOf(attributes);
            if (!ConvertStringSecurityDescriptorToSecurityDescriptor(rights, 1, out attributes.Descriptor, IntPtr.Zero))
                Fail();
            try
            {
                var handle = CreateMutexEx(ref attributes, MutexName(marker), 0, SynchronizeAndModify);
                if (handle.IsInvalid) Fail();
                var result = new Mutex();
                result.SafeWaitHandle.Dispose();
                result.SafeWaitHandle = handle;
                return result;
            }
            finally { LocalFree(attributes.Descriptor); }
        }

        public Publication(string path)
        {
            mutex = Open(Marker(Path.GetDirectoryName(Path.GetFullPath(path))));
            try
            {
                if (!mutex.WaitOne(5000))
                    throw new IOException("The app is moving its data folder. Try saving again in a moment.");
            }
            catch (AbandonedMutexException)
            {
                try { CheckLinks(path); }
                catch { Dispose(); throw; }
            }
            catch { mutex.Dispose(); throw; }
        }

        static void CheckLinks(string path)
        {
            using (var file = CreateFile(path, 0x80, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero,
                FileMode.Open, 0x200000, IntPtr.Zero))
            {
                if (file.IsInvalid)
                {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 2 || error == 3) return;
                    Fail();
                }
                byte[] info = new byte[52];
                if (!GetFileInformationByHandle(file, info)) Fail();
                if (BitConverter.ToUInt32(info, 40) != 1)
                    throw new IOException("The interrupted save left another name for the file. It was kept.");
            }
        }

        public void Dispose()
        {
            try { mutex.ReleaseMutex(); }
            finally { mutex.Dispose(); }
        }

        public static void Link(FileStream stream, string path)
        {
            byte[] name = Encoding.Unicode.GetBytes(Path.GetFileName(path));
            int offset = IntPtr.Size == 8 ? 20 : 12;
            byte[] data = new byte[offset + 4 + name.Length];
            data[0] = 3;
            BitConverter.GetBytes(name.Length).CopyTo(data, offset - 4);
            name.CopyTo(data, offset);
            var timer = System.Diagnostics.Stopwatch.StartNew();
            for (int wait = 25; ; wait = Math.Min(wait * 2, 250))
            {
                int status;
                using (new Publication(path))
                {
#if GOVERNOR_TEST_HOOKS
                    if (Step != null) Step("locked");
#endif
                    IoStatus result;
                    status = NtSetInformationFile(stream.SafeFileHandle, out result, data, data.Length, 72);
                    if (status == 0)
                    {
#if GOVERNOR_TEST_HOOKS
                        if (Step != null) Step("linked");
#endif
                        stream.Dispose();
#if GOVERNOR_TEST_HOOKS
                        if (Step != null) Step("closed");
#endif
                        return;
                    }
                }
                int error = RtlNtStatusToDosError(status);
                var current = new FileInfo(path);
                if (error != 5 || timer.ElapsedMilliseconds >= 5000 || current.Exists && current.IsReadOnly)
                    Marshal.ThrowExceptionForHR(unchecked((int)0x80070000) | error);
                Thread.Sleep((int)Math.Max(0, Math.Min(wait, 5000 - timer.ElapsedMilliseconds)));
            }
        }

        static void Fail() { Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error()); }

        [StructLayout(LayoutKind.Sequential)]
        struct IoStatus { public IntPtr Result, Information; }
        [StructLayout(LayoutKind.Sequential)]
        struct SecurityAttributes { public int Length; public IntPtr Descriptor; public int Inherit; }

        [DllImport("ntdll.dll")]
        static extern int NtSetInformationFile(SafeFileHandle file, out IoStatus result,
            byte[] data, int size, int kind);
        [DllImport("ntdll.dll")]
        static extern int RtlNtStatusToDosError(int status);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(
            string text, int revision, out IntPtr descriptor, IntPtr size);
        [DllImport("kernel32.dll")]
        static extern IntPtr LocalFree(IntPtr block);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeWaitHandle CreateMutexEx(ref SecurityAttributes attributes,
            string name, int flags, uint access);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFile(string name, uint access, FileShare share,
            IntPtr security, FileMode mode, int flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle file, byte[] info);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern uint GetLongPathName(string path, StringBuilder full, uint length);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumePathName(string path, StringBuilder root, int length);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern int GetDriveType(string root);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumeInformation(string root, IntPtr name, int size, IntPtr number,
            IntPtr componentLength, out uint flags, IntPtr format, int capacity);
    }
}
'@
}

function Import-RooIndustriesTemporaryFile {
    if (-not ('RooIndustriesTemporaryFile' -as [type])) {
        $source = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Storage;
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
    bool link;
    string identity;
    bool held = true, finished, published;
    RooIndustriesTemporaryFile(string name, string path, FileStream stream) { Name = name; target = path; Stream = stream; }
    public static RooIndustriesTemporaryFile Create(string name, string path) {
        if (!Windows) {
            try { return new RooIndustriesTemporaryFile(name, path, new FileStream(name, FileMode.CreateNew, FileAccess.Write, FileShare.Read, 1)); }
            catch (IOException) { if (File.Exists(name)) return null; throw; }
        }
        bool links = Publication.SupportsLinks(path);
        SafeFileHandle file = CreateFileW(name, 0x40010000, FileShare.Read, IntPtr.Zero,
            FileMode.CreateNew, links ? Publication.DeleteOnClose : 0, IntPtr.Zero);
        if (!file.IsInvalid)
            return new RooIndustriesTemporaryFile(name, path, new FileStream(file, FileAccess.Write, 1))
                { link = links };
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
            if (link) {
                Publication.Link(Stream, target);
                published = true;
                return;
            }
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
            if (link || published || finished && !File.Exists(target)) return;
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
        Add-Type -TypeDefinition ($source + [Environment]::NewLine + (Get-RooIndustriesPublicationSource))
    }
}

function Enter-RooIndustriesPublication([string]$Path) {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return }
    Import-RooIndustriesTemporaryFile
    if ([RooIndustries.Storage.Publication]::SupportsLinks($Path)) {
        return [RooIndustries.Storage.Publication]::new($Path)
    }
}

function New-RooIndustriesTemporaryFile([string]$Path) {
    Import-RooIndustriesTemporaryFile
    $full = [IO.Path]::GetFullPath($Path)
    for ($attempt = 0; $attempt -lt 16; $attempt++) {
        $file = [RooIndustriesTemporaryFile]::Create([IO.Path]::GetFullPath((New-RooIndustriesTemporaryPath $full)), $full)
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

function Test-RooIndustriesHelperTempLevel([string]$Path, [bool]$Leaf) {
    $attributes = [IO.File]::GetAttributes($Path)
    if (-not ($attributes -band [IO.FileAttributes]::Directory) -or ($attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    $trusted = @('S-1-5-32-544', 'S-1-5-18', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    $security = Get-Acl -LiteralPath $Path
    if ($trusted -notcontains $security.GetOwner([Security.Principal.SecurityIdentifier]).Value) { return $false }
    $rights = if ($Leaf) { 0x50000000 -bor [int]([Security.AccessControl.FileSystemRights]'WriteData, AppendData, WriteExtendedAttributes, DeleteSubdirectoriesAndFiles, WriteAttributes, Delete, ChangePermissions, TakeOwnership') } else { 0x10000000 -bor [int]([Security.AccessControl.FileSystemRights]'DeleteSubdirectoriesAndFiles, Delete, ChangePermissions, TakeOwnership') }
    foreach ($rule in $security.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        $inheritOnly = $rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly
        if ($rule.AccessControlType -ne 'Allow' -or $trusted -contains $rule.IdentityReference.Value -or ($inheritOnly -and (-not $Leaf -or $rule.IdentityReference.Value -eq 'S-1-3-0'))) { continue }
        if ([int]$rule.FileSystemRights -band $rights) { return $false }
    }
    return $true
}

function Get-RooIndustriesProgramData {
    $drive = [IO.Path]::GetPathRoot([Environment]::GetFolderPath('Windows')).TrimEnd('\')
    $raw = $null
    try {
        $machine = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        try {
            $key = $machine.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList')
            if ($key) { try { $raw = $key.GetValue('ProgramData', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } finally { $key.Dispose() } }
        } finally { $machine.Dispose() }
    } catch [IO.IOException], [UnauthorizedAccessException], [Security.SecurityException] { $raw = $null }
    if ($raw -is [string] -and $raw.Length) {
        $path = $raw -ireplace '%SystemDrive%', $drive.Replace('$', '$$')
        if ($path.Split('%').Count -le 2 -and $path -cmatch '^(?:[\\/][\\/?]|[A-Za-z]:[\\/])') { return $path }
    }
    return [IO.Path]::Combine($drive + '\', 'ProgramData')
}

function Get-RooIndustriesHelperTemp {
    if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return $null }
    $folder = [IO.Path]::Combine((Get-RooIndustriesProgramData), 'RooIndustriesOptimizationSuite', 'temp')
    $levels = [Collections.Generic.List[string]]::new()
    for ($entry = $folder; $entry; $entry = Split-Path -Path $entry) { $levels.Insert(0, $entry) }
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
    try {
        for ($index = 0; $index -lt $levels.Count; $index++) {
            $own = $index -ge $levels.Count - 2
            if ($own -and -not [IO.Directory]::Exists($levels[$index]) -and -not [IO.File]::Exists($levels[$index])) {
                if ($PSVersionTable.PSEdition -eq 'Core') { [void][IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($levels[$index]), $security) } else { [void][IO.Directory]::CreateDirectory($levels[$index], $security) }
            }
            if (-not (Test-RooIndustriesHelperTempLevel $levels[$index] $own)) { throw 'unsafe' }
        }
    } catch {
        throw ('Another account created or can change ' + $folder + ", so the app did not use it for its helpers' temporary files. Delete that folder, then try again.")
    }
    return $folder
}

function Test-RooIndustriesProtectedScript([string]$Path) {
    if (-not $script:RooIndustriesRelease) { return $true }
    $trusted = @('S-1-5-32-544', 'S-1-5-18', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    try {
        $entry = [IO.Path]::GetFullPath($Path)
        if ($entry.StartsWith('\\') -or [IO.DriveInfo]::new([IO.Path]::GetPathRoot($entry)).DriveType -eq 'Network') { return $false }
        $directory = $false
        while ($true) {
            $root = $null -eq [IO.Path]::GetDirectoryName($entry)
            $item = Get-Item -LiteralPath $entry -Force -ErrorAction Stop
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
            if (-not $root -and $item.PSIsContainer -ne $directory) { return $false }
            $security = $item.GetAccessControl()
            if ($trusted -notcontains $security.GetOwner([Security.Principal.SecurityIdentifier]).Value) { return $false }
            foreach ($rule in $security.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
                $inheritOnly = $rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly
                if ($rule.AccessControlType -ne 'Allow' -or $trusted -contains $rule.IdentityReference.Value) { continue }
                if ($root) { if (-not $inheritOnly -and ([int64]$rule.FileSystemRights -band 0x100D0040)) { return $false } }
                elseif (-not ($inheritOnly -and $rule.IdentityReference.Value -eq 'S-1-3-0') -and ([int64]$rule.FileSystemRights -band 0x500D0156)) { return $false }
            }
            if ($root) { return $true }
            $entry = [IO.Path]::GetDirectoryName($entry)
            $directory = $true
        }
    } catch { return $false }
}

function Get-RooIndustriesPowerShellStart {
    param([Parameter(Mandatory = $true)][string]$Script, [string[]]$Arguments = @())
    if (-not (Split-Path -Path $Script -IsAbsolute)) { throw 'PowerShell helpers run by full path.' }
    if (-not (Test-RooIndustriesProtectedScript $Script)) { throw ("The app's PowerShell helper " + $Script + ' is not in an administrator-only folder, so it was not run. Install the app again.') }
    $all = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $Script) + @($Arguments)
    $temp = Get-RooIndustriesHelperTemp
    return @{
        filePath = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
        arguments = $all
        environment = $(if ($temp) { @{ TEMP = $temp; TMP = $temp } } else { @{} })
        commandLine = (@($all | ForEach-Object { if ($_ -match '^$|[\s"]') { '"' + [regex]::Replace([regex]::Replace($_, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1') + '"' } else { $_ } }) -join ' ')
    }
}
