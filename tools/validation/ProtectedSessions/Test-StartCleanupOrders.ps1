param([Parameter(Mandatory=$true)][string]$Frame,[Parameter(Mandatory=$true)][string]$Repo,[Parameter(Mandatory=$true)][string]$Dotnet,[string]$Result='',[string]$ExpectedMachine='',[string]$ExpectedUserSid='',[string]$Child='')
$ErrorActionPreference='Stop'
if($Child){
    $order=Get-Content -LiteralPath (Join-Path $Child 'child.json') -Raw|ConvertFrom-Json
    $hit=if($order.pattern){@(Select-String -LiteralPath $order.file -Pattern $order.pattern)[0]}
    if($hit){
        $paused=Join-Path $Child 'paused';$resume=Join-Path $Child 'resume'
        $action="[IO.File]::WriteAllText('$paused','');`$w=[Diagnostics.Stopwatch]::StartNew();while(-not(Test-Path -LiteralPath '$resume') -and `$w.Elapsed.TotalSeconds -lt 30){Start-Sleep -Milliseconds 50}"
        Set-PSBreakpoint -Script $order.file -Line $hit.LineNumber -Action ([scriptblock]::Create($action))|Out-Null
    }
    $named=@{};foreach($property in $order.arguments.PSObject.Properties){$named[$property.Name]=$property.Value}
    try{& $order.file @named *> (Join-Path $Child 'child.log')}catch{[IO.File]::WriteAllText((Join-Path $Child 'child-error.txt'),$_.Exception.Message)}
    return
}
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
if($env:COMPUTERNAME -ine $ExpectedMachine -or $identity.User.Value -cne $ExpectedUserSid -or -not[Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Native target identity or elevation does not match.'}
if($Frame -notmatch '^C:\\RooBuild\\roo-industries-start-cleanup-[a-f0-9]{32}$' -or (Test-Path -LiteralPath $Frame)){throw 'Fresh fixture frame required'}
if(-not $Result -or $Result.StartsWith($Frame,[StringComparison]::OrdinalIgnoreCase)){throw 'Provide a result file outside the fixture frame.'}
$data=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) ('roo-industries-start-cleanup-'+$Frame.Substring($Frame.Length-32))
$markerKey='Software\RooIndustriesStartCleanupFixture-'+$Frame.Substring($Frame.Length-32)
if(Test-Path -LiteralPath $data){throw 'Fresh fixture frame required'}
. (Join-Path $Repo 'backend\scripts\Validation.Common.ps1')
. (Join-Path $Repo 'backend\scripts\BrandCompatibility.Common.ps1')
$savedEnvironment=Save-RooIndustriesEnvironment 'ROO_INDUSTRIES_TEST_REGISTRY_ROOT'
$owner=$identity.User.Value
$tasks=New-Object Collections.Generic.List[string]
$children=New-Object Collections.Generic.List[Diagnostics.Process]
$live=New-Object Collections.Generic.List[object]
$results=@()
$script=Join-Path $Repo 'backend\scripts\Invoke-ProtectedGameSession.ps1'
$ast=[Management.Automation.Language.Parser]::ParseFile($script,[ref]$null,[ref]$null)
$takesToken=[bool](Select-String -LiteralPath $script -SimpleMatch "@('run',`$requestPath,`$startToken)" -Quiet)
$functions=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst]},$false)|ForEach-Object {$_.Extent.Text})
$cleanup=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -ceq '$status.hostRunning -eq $false'},$true))
if($cleanup.Count -ne 1){throw 'The Start cleanup was not found in the script.'}

function Get-Suffix([string]$Text){$sha=[Security.Cryptography.SHA256]::Create();try{return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text.ToLowerInvariant())))).Replace('-','').Substring(0,16)}finally{$sha.Dispose()}}
function New-Token{return [guid]::NewGuid().ToString('N')}
function Write-Note([string]$Path,[hashtable]$Body){[IO.File]::WriteAllText($Path,($Body|ConvertTo-Json -Depth 5),[Text.UTF8Encoding]::new($false))}
function Get-Quoted([string]$Text){return "'"+$Text.Replace("'","''")+"'"}
function Invoke-Host([string]$Operation,[hashtable]$Fields){$Fields.schemaVersion=1;$Fields.repoRoot=$Repo;return (@(($Fields|ConvertTo-Json -Depth 10)|& $Dotnet $hostDll $Operation '-') -join "`n"|ConvertFrom-Json)}
function Set-FixtureTask([string]$Name,[string]$Description,[string]$Tail){
    $xmlPath=Join-Path $Frame ('task-'+(New-Token)+'.xml')
    $xml='<?xml version="1.0" encoding="UTF-16"?><Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task"><RegistrationInfo><Description>'+[Security.SecurityElement]::Escape($Description)+'</Description></RegistrationInfo><Settings><Enabled>false</Enabled></Settings><Actions><Exec><Command>cmd.exe</Command><Arguments>/c rem "?'+[Security.SecurityElement]::Escape($Tail)+'"</Arguments></Exec></Actions></Task>'
    [IO.File]::WriteAllText($xmlPath,$xml,[Text.Encoding]::Unicode)
    if(-not $tasks.Contains($Name)){$tasks.Add($Name)}
    $out=& schtasks.exe /Create /TN $Name /XML $xmlPath /F 2>&1
    if($LASTEXITCODE -ne 0){throw ('The fixture task was not registered: '+($out -join ' '))}
}
function Set-DefinedTask([string]$Name,[string]$Description,[string]$Exe,[string[]]$Arguments){
    if(-not $tasks.Contains($Name)){$tasks.Add($Name)}
    $principal=New-ScheduledTaskPrincipal -UserId $owner -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $Name -Description $Description -Action (New-RooIndustriesElevatedTaskAction $Exe $Arguments (Split-Path $Exe -Parent)) -Principal $principal -Settings (New-ScheduledTaskSettingsSet -Disable) -Force|Out-Null
}
function Get-FixtureToken([string]$Name){
    $task=Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    if(-not $task){return $null}
    if([string]$task.Actions[0].Arguments -cmatch '\?([0-9a-f]{32})"?\s*$'){return $Matches[1]}
    return ''
}
function Get-RequestToken($Session){$request=Join-Path $Session.root 'worker-request.json';if(Test-Path -LiteralPath $request){return [string](Get-Content -LiteralPath $request -Raw|ConvertFrom-Json).startToken};return $null}
function Get-Session([string]$Root){$name='Roo Industries Protected Session '+(Get-Suffix $Root);if(-not $tasks.Contains($name)){$tasks.Add($name)};return @{root=$Root;name=$name;description='Roo Industries protected game session | '+$owner+' | '+$Root}}
function New-Ops([string]$Name){
    $ops=Join-Path $data ($Name+'\operations')
    $secured=Invoke-Host 'operations-secure' @{operationsRoot=$ops;confirm=$true}
    if($secured.status -ne 'completed'){throw ('The fixture operations folder was not secured: '+$secured.error.message)}
    return $ops
}
function New-Session([string]$Ops,[string]$Name){
    $dir=[IO.Directory]::CreateDirectory((Join-Path $Ops ('game-session-'+$Name))).FullName
    $game=Join-Path ([IO.Directory]::CreateDirectory((Join-Path $Frame ('g\'+$Name))).FullName) 'OrderGame.exe'
    Copy-Item -LiteralPath $pingExe -Destination $game
    $preview=Join-Path $dir 'preview.json'
    $out=(@(& $script -Action Preview -LauncherProcessId $launcher.Id -GamePath $game -ControlsPath $controls -PreviewPath $preview -AcceptLauncherScope -HostDirectory $bin -DotNetPath $Dotnet) -join "`n")|ConvertFrom-Json
    if($out.status -ne 'completed'){throw 'The fixture preview failed.'}
    $session=Get-Session (Join-Path $dir 'session')
    $session.preview=$preview;$session.hash=$out.data.reviewHash
    return $session
}
function Publish-Start($Session,[string]$Token){
    [IO.Directory]::CreateDirectory($Session.root)|Out-Null
    $lock=[IO.File]::Open((Join-Path $Session.root 'worker.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try{
        Set-FixtureTask $Session.name $Session.description $Token
        Write-Note (Join-Path $Session.root 'worker-request.json') @{schemaVersion=1;repoRoot=$Repo;sessionRoot=$Session.root;confirm=$true;startToken=$Token}
    }finally{$lock.Dispose()}
}
function Start-Real($Session){
    $live.Add($Session)
    try{& $script -Action Start -PreviewPath $Session.preview -ReviewHash $Session.hash -SessionRoot $Session.root -HostDirectory $bin -DotNetPath $Dotnet -ConfirmApply|Out-Null;return ''}catch{return $_.Exception.Message}
}
function Stop-Real($Session){try{& $script -Action Stop -SessionRoot $Session.root -HostDirectory $bin -DotNetPath $Dotnet -ConfirmApply|Out-Null;$live.Remove($Session)|Out-Null;return @()}catch{return @('the newer start did not stop: '+$_.Exception.Message)}}
function Test-Armed($Session,[string]$Token){
    if(-not $Token){return @('the newer start published no request')}
    $problems=@()
    if((Get-FixtureToken $Session.name) -cne $Token){$problems+='the newer start''s task is gone'}
    if((Get-RequestToken $Session) -cne $Token){$problems+='the newer start''s request is gone'}
    $status=(Invoke-Host 'protected-session-status' @{sessionRoot=$Session.root;confirm=$false}).data
    if($status.hostRunning -ne $true -or $status.state.status -notin @('armed','active','partial')){$problems+='the newer start is not armed'}
    return $problems
}
function Start-Child([string]$Dir,[string]$File,[hashtable]$Arguments,[string]$Pattern){
    [IO.Directory]::CreateDirectory($Dir)|Out-Null
    foreach($marker in @('paused','resume','child-error.txt')){Remove-Item -LiteralPath (Join-Path $Dir $marker) -Force -ErrorAction SilentlyContinue}
    Write-Note (Join-Path $Dir 'child.json') @{file=$File;arguments=$Arguments;pattern=$Pattern}
    $line=@('-NoProfile','-ExecutionPolicy','Bypass','-File',$PSCommandPath,'-Frame',$Frame,'-Repo',$Repo,'-Dotnet',$Dotnet,'-Child',$Dir)|ForEach-Object {'"'+$_+'"'}
    $process=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ($line -join ' ') -NoNewWindow -PassThru
    $children.Add($process)
    return $process
}
function Wait-Child($Process,[string]$Dir){
    if(-not $Process.WaitForExit(120000)){throw 'A fixture process did not finish.'}
    $note=Join-Path $Dir 'child-error.txt'
    if(Test-Path -LiteralPath $note){return [IO.File]::ReadAllText($note)};return ''
}
function Wait-Marker([string[]]$Markers,[int]$Seconds,$Process){
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while(-not @($Markers|Where-Object {Test-Path -LiteralPath $_}).Count -and -not $Process.HasExited -and $clock.Elapsed.TotalSeconds -lt $Seconds){Start-Sleep -Milliseconds 50}
    return [bool]@($Markers|Where-Object {Test-Path -LiteralPath $_}).Count
}
function Assert-PauseLine([string]$File,[string]$Pattern){if(-not(Select-String -LiteralPath $File -Pattern $Pattern -Quiet)){throw ('The pause point was not found in '+$File)}}
function Add-Result([string]$Order,[object[]]$Problems){$script:results+=[pscustomobject]@{order=$Order;passed=-not @($Problems|Where-Object {$_}).Count;problems=@($Problems|Where-Object {$_})}}
function Test-Ran([string]$Text,[string]$Expected){if(-not $Text.StartsWith($Expected,[StringComparison]::Ordinal)){return @('the intended branch did not run: '+$Text)};return @()}
function Invoke-Worker([string]$Request,[string[]]$Tokens,[string]$Log){
    $arguments=@('run',$Request)+$Tokens
    $process=Start-Process -FilePath $worker -ArgumentList (($arguments|ForEach-Object {'"'+$_+'"'}) -join ' ') -NoNewWindow -PassThru -RedirectStandardError $Log
    $children.Add($process)
    if(-not $process.WaitForExit(90000)){throw 'A fixture worker did not finish.'}
    return [IO.File]::ReadAllText($Log)
}
function New-StartOrder([string]$Name,[bool]$Made=$false,[string]$NoteToken=''){
    $dir=Join-Path $Frame $Name
    $session=New-Session (New-Ops $Name) $Name
    $tokenA=New-Token
    Publish-Start $session $tokenA
    if($Made){[IO.File]::WriteAllText((Join-Path $session.root ('folder-owner.'+$tokenA)),'')}
    Write-Note (Join-Path $session.root 'worker-error.json') @{error='The fixture worker refused.';startToken=$(if($NoteToken){$NoteToken}else{$tokenA})}
    $lines=@('$ErrorActionPreference=''Stop''',('. '+(Get-Quoted (Join-Path $Repo 'backend\scripts\BrandCompatibility.Common.ps1'))))+$functions+@(
        ('$repoRoot='+(Get-Quoted $Repo)),'$ConfirmApply=$true',('$DotNetPath='+(Get-Quoted $Dotnet)),('$hostArgs=@('+(Get-Quoted $hostDll)+')'),
        ('$SessionRoot='+(Get-Quoted $session.root)),('$taskName='+(Get-Quoted $session.name)),('$startToken='+(Get-Quoted $tokenA)),
        '$requestPath=Join-Path $SessionRoot ''worker-request.json''','$failurePath=Join-Path $SessionRoot ''worker-error.json''',
        '$noReason=''The background session program stopped before it changed anything.''','$status=[pscustomobject]@{hostRunning=$false;state=$null}',$cleanup[0].Extent.Text)
    $file=Join-Path $dir 'cleanup.ps1'
    [IO.File]::WriteAllLines($file,[string[]]$lines,[Text.UTF8Encoding]::new($true))
    return @{dir=$dir;session=$session;tokenA=$tokenA;cleanup=$file}
}
function Start-Paused($Order,[string]$Pause){
    Assert-PauseLine $script $Pause
    $dir=Join-Path $Order.dir 'start'
    $live.Add($Order.session)
    $process=Start-Child $dir $script @{Action='Start';PreviewPath=$Order.session.preview;ReviewHash=$Order.session.hash;SessionRoot=$Order.session.root;HostDirectory=$bin;DotNetPath=$Dotnet;ConfirmApply=$true} $Pause
    $problems=@()
    if(-not(Wait-Marker @(Join-Path $dir 'paused') 60 $process)){$problems+='the newer start never paused'}
    return @{dir=$dir;process=$process;problems=$problems;token=(Get-RequestToken $Order.session)}
}
function Resume-Paused($Start){[IO.File]::WriteAllText((Join-Path $Start.dir 'resume'),'');return Wait-Child $Start.process $Start.dir}
function Invoke-Cleanup($Order){return Wait-Child (Start-Child $Order.dir $Order.cleanup @{} '') $Order.dir}
function Test-AGone($Order){
    $problems=@()
    if($null -ne (Get-FixtureToken $Order.session.name)){$problems+='the old start''s own task was kept'}
    foreach($note in @('worker-request.json','worker-error.json')){if(Test-Path -LiteralPath (Join-Path $Order.session.root $note)){$problems+=('the old start''s own '+$note+' was kept')}}
    return $problems
}
function New-SavedOrder([string]$Name,[string]$FileToken,[string]$Tail,[string]$Description='',[bool]$Defined=$false){
    $dir=Join-Path $Frame $Name
    $ops=[IO.Directory]::CreateDirectory((Join-Path $dir 'operations')).FullName
    $taskName='Performance Vertex Utility Saved Launch Settings '+(Get-Suffix ($owner+'|'+$ops))
    [IO.File]::WriteAllText((Join-Path $ops 'saved-settings-start.token'),$FileToken)
    if(-not $Description){$Description='Performance Vertex Utility saved launch settings | '+$owner+' | '+$ops}
    if($Defined){Set-DefinedTask $taskName $Description $launcherExe @($Tail)}else{Set-FixtureTask $taskName $Description $Tail}
    return @{dir=$dir;ops=$ops;name=$taskName}
}
function Invoke-Script($Order,[string]$Action,[string]$Pattern='',[hashtable]$Extra=@{}){
    $arguments=@{Action=$Action;OperationsRoot=$Order.ops;HostDirectory=$bin;DotNetPath=$Dotnet;ConfirmApply=$true}
    foreach($key in $Extra.Keys){$arguments[$key]=$Extra[$key]}
    return Start-Child $Order.dir $script $arguments $Pattern
}

try{
    Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -Folders @($Frame,$data)
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$markerKey
    [IO.Directory]::CreateDirectory($Frame)|Out-Null
    $bin=Join-Path $Frame 'bin'
    & $Dotnet publish (Join-Path $Repo 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release -o $bin -p:GovernorTestHooks=true --nologo *> (Join-Path $Frame 'build-host.log')
    if($LASTEXITCODE -ne 0){throw 'Host build failed.'}
    & $Dotnet publish (Join-Path $Repo 'backend\native\Optimizer.SessionHost\Optimizer.SessionHost.csproj') -c Release -r win-x64 --self-contained true -p:GovernorTestHooks=true -o (Join-Path $bin 'session') --nologo *> (Join-Path $Frame 'build-session.log')
    if($LASTEXITCODE -ne 0){throw 'Session worker build failed.'}
    $hostDll=Join-Path $bin 'Optimizer.Host.dll'
    $worker=Join-Path $bin 'session\RooIndustries.SessionHost.exe'
    $pingExe=Join-Path ([Environment]::SystemDirectory) 'PING.EXE'
    $launcherExe=Join-Path $Frame 'OrderLauncher.exe'
    Copy-Item -LiteralPath $pingExe -Destination $launcherExe
    $launcher=Start-Process -FilePath $launcherExe -ArgumentList '-n 3600 127.0.0.1' -WindowStyle Hidden -PassThru
    $children.Add($launcher)
    $controls=Join-Path $Frame 'controls.json'
    [IO.File]::WriteAllText($controls,'{"gpuPriority":3}',[Text.UTF8Encoding]::new($false))
    $failed='Session startup failed: The fixture worker refused.'

    $o=New-StartOrder 'start-before'
    $b=Start-Paused $o 'Start-ScheduledTask -TaskName \$taskName'
    $problems=@($b.problems)
    $cancel=(Invoke-Host 'protected-session-cancel' @{sessionRoot=$o.session.root;startToken=$o.tokenA;confirm=$true}).data
    $replaced=@()
    if($cancel.replaced -ne $true -or $cancel.cancelled -eq $true){$replaced+='cancelling the old start did not report that a newer one replaced it'}
    if(Test-Path -LiteralPath (Join-Path $o.session.root 'start-cancelled.json')){$replaced+='cancelling the old start wrote a cancel note'}
    Add-Result 'cancel-replaced' $replaced
    $problems+=Test-Ran (Invoke-Cleanup $o) $failed
    $problems+=Resume-Paused $b
    $problems+=Test-Armed $o.session $b.token
    Add-Result 'start-before' (@($problems)+@(Stop-Real $o.session))

    $o=New-StartOrder 'start-during'
    [IO.File]::WriteAllText((Join-Path $o.session.root 'remove-pause.request'),'')
    $child=Start-Child $o.dir $o.cleanup @{} ''
    $problems=@()
    if(-not(Wait-Marker @(Join-Path $o.session.root 'remove-paused') 60 $child)){$problems+='the cleanup never paused under the lock'}
    $refused=Start-Real $o.session
    if($refused -notlike '*Try again in a moment.'){$problems+=('a start that lost the lock did not say try again: '+$refused)}
    if((Get-RequestToken $o.session) -cne $o.tokenA){$problems+='a start that lost the lock changed the request'}
    [IO.File]::WriteAllText((Join-Path $o.session.root 'remove-resume'),'')
    $problems+=Test-Ran (Wait-Child $child $o.dir) $failed
    $problems+=Test-AGone $o
    $problems+=Start-Real $o.session
    $problems+=Test-Armed $o.session (Get-RequestToken $o.session)
    Add-Result 'start-during' (@($problems)+@(Stop-Real $o.session))

    $o=New-StartOrder 'start-folder-removed' $true
    $b=Start-Paused $o '^\s*try\{\$lock=\[IO\.File\]::Open\(\$lockPath'
    $problems=@($b.problems)
    $problems+=Test-Ran (Invoke-Cleanup $o) $failed
    if(Test-Path -LiteralPath $o.session.root){$problems+='the cleanup did not remove the empty folder before the newer start opened its lock'}
    $problems+=Resume-Paused $b
    $problems+=Test-Armed $o.session (Get-RequestToken $o.session)
    Add-Result 'start-folder-removed' (@($problems)+@(Stop-Real $o.session))

    $o=New-StartOrder 'start-after'
    $problems=@(Test-Ran (Invoke-Cleanup $o) $failed)+@(Test-AGone $o)
    if(-not(Test-Path -LiteralPath $o.session.root)){$problems+='the cleanup removed a folder its start did not make'}
    $problems+=Start-Real $o.session
    $problems+=Test-Armed $o.session (Get-RequestToken $o.session)
    Add-Result 'start-after' (@($problems)+@(Stop-Real $o.session))

    $o=New-StartOrder 'folder-own' $true
    $problems=@(Test-Ran (Invoke-Cleanup $o) $failed)+@(Test-AGone $o)
    if(Test-Path -LiteralPath $o.session.root){$problems+='the folder its start made was kept'}
    Add-Result 'folder-own' $problems

    $o=New-StartOrder 'folder-unowned' $true
    [IO.File]::WriteAllText((Join-Path $o.session.root 'keep.txt'),'')
    $problems=@(Test-Ran (Invoke-Cleanup $o) $failed)+@(Test-AGone $o)
    if(-not(Test-Path -LiteralPath (Join-Path $o.session.root 'keep.txt'))){$problems+='a file its start did not write was deleted'}
    Add-Result 'folder-unowned' $problems

    $tokenB=New-Token
    $o=New-StartOrder 'folder-newer-note' $true $tokenB
    $problems=@(Test-Ran (Invoke-Cleanup $o) 'Session startup failed: The background session program stopped before it changed anything. Its session files were kept')
    $note=Join-Path $o.session.root 'worker-error.json'
    if(-not(Test-Path -LiteralPath $note) -or (Get-Content -LiteralPath $note -Raw|ConvertFrom-Json).startToken -cne $tokenB){$problems+='the newer start''s failure note was deleted'}
    Add-Result 'folder-newer-note' $problems

    $o=New-StartOrder 'publish-keeps-earlier'
    (Get-Item -LiteralPath (Join-Path $o.session.root 'worker-request.json')).IsReadOnly=$true
    $problems=@(Test-Ran (Start-Real $o.session) 'Session startup failed: ')
    $live.Remove($o.session)|Out-Null
    if((Get-RequestToken $o.session) -cne $o.tokenA){$problems+='a failed publication deleted the earlier start''s request'}
    if(@(Get-ChildItem -LiteralPath $o.session.root -Filter 'worker-request.*.tmp').Count){$problems+='a failed publication left its draft'}
    if($null -ne (Get-FixtureToken $o.session.name)){$problems+='a failed publication kept the task it registered'}
    Add-Result 'publish-keeps-earlier' $problems

    $o=New-StartOrder 'publish-refused-keeps-earlier'
    Remove-Item -LiteralPath (Join-Path $o.session.root 'worker-error.json')
    $problems=@(Test-Ran (Start-Real $o.session) 'Session startup failed: The session is still starting.')
    $live.Remove($o.session)|Out-Null
    if((Get-RequestToken $o.session) -cne $o.tokenA){$problems+='a refused start deleted the earlier start''s request'}
    if((Get-FixtureToken $o.session.name) -cne $o.tokenA){$problems+='a refused start removed the earlier start''s task'}
    Add-Result 'publish-refused-keeps-earlier' $problems

    $o=New-StartOrder 'worker-own'
    Remove-Item -LiteralPath (Join-Path $o.session.root 'worker-error.json')
    Invoke-Worker (Join-Path $o.session.root 'worker-request.json') @($o.tokenA) (Join-Path $o.dir 'worker-own.log')|Out-Null
    $note=Join-Path $o.session.root 'worker-error.json'
    $written=if(Test-Path -LiteralPath $note){Get-Content -LiteralPath $note -Raw|ConvertFrom-Json}
    $problems=@(Test-Ran ([string]$written.error) 'Missing preview.')
    if($null -ne (Get-FixtureToken $o.session.name)){$problems+='a worker that refused kept its own task'}
    if($written.startToken -cne $o.tokenA){$problems+='a worker that refused wrote no note of its own'}
    Add-Result 'worker-own' $problems

    foreach($case in @('worker-earlier','worker-tokenless')){
        $o=New-StartOrder $case
        $b=Start-Paused $o 'Start-ScheduledTask -TaskName \$taskName'
        $problems=@($b.problems)
        Remove-Item -LiteralPath (Join-Path $o.session.root 'worker-error.json') -Force -ErrorAction SilentlyContinue
        $request=@{schemaVersion=1;repoRoot=$Repo;sessionRoot=$o.session.root;previewPath=$o.session.preview;reviewHash=$o.session.hash;confirm=$true}
        $tokens=@()
        if($case -eq 'worker-earlier'){$request.startToken=$o.tokenA;if($takesToken){$tokens=@($o.tokenA)}}
        $copy=Join-Path $o.session.root ('worker-request.'+$case+'.json')
        Write-Note $copy $request
        $problems+=Test-Ran (Invoke-Worker $copy $tokens (Join-Path $o.dir ($case+'.log'))) 'A newer start replaced this one'
        foreach($left in @('session.json','worker-error.json')){if(Test-Path -LiteralPath (Join-Path $o.session.root $left)){$problems+=('the replaced worker wrote '+$left)}}
        $problems+=Resume-Paused $b
        $problems+=Test-Armed $o.session $b.token
        Add-Result $case (@($problems)+@(Stop-Real $o.session))
    }

    $o=@{dir=(Join-Path $Frame 'removeall-live');ops=(New-Ops 'removeall-live')}
    $session=New-Session $o.ops 'live'
    $problems=@(Start-Real $session)
    $tokenLive=Get-RequestToken $session
    $problems+=Test-Armed $session $tokenLive
    $problems+=Wait-Child (Invoke-Script $o 'RemoveAll') $o.dir
    if($null -ne (Get-FixtureToken $session.name)){$problems+='RemoveAll kept the live session''s task'}
    $status=(Invoke-Host 'protected-session-status' @{sessionRoot=$session.root;confirm=$false}).data
    if($status.hostRunning -or $status.state.restored -ne $true){$problems+='RemoveAll did not restore the live session'}else{$live.Remove($session)|Out-Null}
    Add-Result 'removeall-live' $problems
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while(@(Get-CimInstance Win32_Process -Filter "Name='RooIndustries.SessionHost.exe'"|Where-Object {$_.ExecutablePath -ieq $worker}).Count -and $clock.Elapsed.TotalSeconds -lt 30){Start-Sleep -Milliseconds 200}
    $removal=(Invoke-Host 'protected-session-remove-restored' @{sessionRoot=$session.root;startToken=(New-Token);confirm=$true}).data
    $problems=@()
    if($removal.removed -ne $false -or -not $removal.note -or -not(Test-Path -LiteralPath $session.root)){$problems+='a restored session was removed for a start that does not own it'}
    Add-Result 'remove-restored-token' $problems
    Set-FixtureTask $session.name $session.description (New-Token)
    $problems=@()
    if((Invoke-Host 'protected-session-remove-restored' @{sessionRoot=$session.root;startToken=$tokenLive;confirm=$true}).data.removed -ne $false -or -not(Test-Path -LiteralPath $session.root)){$problems+='a restored session was removed while its task was registered'}
    Unregister-ScheduledTask -TaskName $session.name -Confirm:$false
    if((Invoke-Host 'protected-session-remove-restored' @{sessionRoot=$session.root;startToken=$tokenLive;confirm=$true}).data.removed -ne $true -or (Test-Path -LiteralPath $session.root)){$problems+='the restored session was kept after its task was gone'}
    Add-Result 'remove-restored-task' $problems

    foreach($case in @(@{order='orphan-removed';tail='token'},@{order='orphan-during';tail='token';newer=$true},@{order='upgrade-tokenless';tail='legacy'},@{order='upgrade-other';tail='other'},@{order='upgrade-loose';tail='loose'})){
        $o=@{dir=(Join-Path $Frame $case.order);ops=(New-Ops $case.order)}
        $session=if($case.newer){New-Session $o.ops 'fixture'}else{Get-Session (Join-Path $o.ops 'game-session-fixture\session')}
        $request=$session.root+$(if($case.tail -eq 'other'){'-other'})+'\worker-request.json'
        switch($case.tail){'token'{Set-FixtureTask $session.name $session.description (New-Token)}'loose'{Set-FixtureTask $session.name $session.description ('run?'+$request)}default{Set-DefinedTask $session.name $session.description $worker @('run',$request)}}
        $pause=if($case.newer){'Remove-StartTask \(@\(\[string\]\$leftover'}else{''}
        if($pause){Assert-PauseLine $script $pause}
        $child=Invoke-Script $o 'RemoveAll' $pause
        $problems=@()
        if($case.newer){
            if(-not(Wait-Marker @(Join-Path $o.dir 'paused') 60 $child)){$problems+='RemoveAll never paused'}
            $problems+=Start-Real $session
            [IO.File]::WriteAllText((Join-Path $o.dir 'resume'),'')
        }
        $problems+=Wait-Child $child $o.dir
        if($case.newer){$problems+=@(Test-Armed $session (Get-RequestToken $session))+@(Stop-Real $session)}
        elseif($case.tail -in @('other','loose')){if($null -eq (Get-FixtureToken $session.name)){$problems+='a task that is not this folder''s own start was removed'}}
        else{
            if($null -ne (Get-FixtureToken $session.name)){$problems+='the leftover task was kept'}
            if(Test-Path -LiteralPath (Split-Path $session.root -Parent)){$problems+='the folders made to remove it were kept'}
        }
        Add-Result $case.order $problems
    }

    $file=New-Token
    foreach($case in @(@{order='saved-stop-other';action='StopWatchAtSignIn';tail=(New-Token);kept=$true},@{order='saved-stop-own';action='StopWatchAtSignIn';tail=$file;kept=$false},
        @{order='saved-stop-legacy';action='StopWatchAtSignIn';tail='--saved-settings';defined=$true;kept=$false},@{order='saved-stop-legacy-other';action='StopWatchAtSignIn';tail='--saved-settings';defined=$true;description='Performance Vertex Utility saved launch settings | other';kept=$true},
        @{order='saved-stop-loose';action='StopWatchAtSignIn';tail='--saved-settings';kept=$true},
        @{order='saved-removeall-other';action='RemoveAll';tail=(New-Token);kept=$true},@{order='saved-removeall-own';action='RemoveAll';tail=$file;kept=$false},
        @{order='saved-stop-waits';action='StopWatchAtSignIn';tail=$file;kept=$false;held=$true},
        @{order='saved-stop-held-unverified';action='StopWatchAtSignIn';tail=$file;kept=$true;extra=@{ProfilesLockHeld=$true};error='Saved launch settings were not changed, because the app does not hold their lock.'},
        @{order='saved-stop-receipt-locked';action='StopWatchAtSignIn';tail=$file;kept=$true;receipt=$true})){
        $o=New-SavedOrder $case.order $file $case.tail $case.description ([bool]$case.defined)
        $problems=@()
        if($case.receipt){
            $receipt=[IO.File]::Open((Join-Path $o.ops 'saved-settings-start.token'),[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None)
            try{$refusal=Wait-Child (Invoke-Script $o $case.action) $o.dir}finally{$receipt.Dispose()}
            $output=try{Get-Content -LiteralPath (Join-Path $o.dir 'child.log') -Raw|ConvertFrom-Json}catch{$null}
            if(-not $output.data.note){$problems+='the unreadable receipt was not reported'}
        }elseif($case.held){
            $pause='^\s*\$existing=Get-ScheduledTask -TaskName \$start\.taskName'
            Assert-PauseLine $script $pause
            $held=[IO.File]::Open((Join-Path $o.ops 'launch-profiles.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
            try{$child=Invoke-Script $o $case.action $pause;if(Wait-Marker @(Join-Path $o.dir 'paused') 5 $child){$problems+='the standalone route read the task while the save lock was held'}}finally{$held.Dispose()}
            if(-not(Wait-Marker @(Join-Path $o.dir 'paused') 60 $child)){$problems+='the standalone route never went on after the save lock was free'}
            [IO.File]::WriteAllText((Join-Path $o.dir 'resume'),'')
        }else{$child=Invoke-Script $o $case.action '' $(if($case.extra){$case.extra}else{@{}})}
        if(-not $case.receipt){$refusal=Wait-Child $child $o.dir}
        if($case.error){$problems+=Test-Ran $refusal $case.error}else{$problems+=$refusal}
        $left=Get-FixtureToken $o.name
        if($case.kept -and $null -eq $left){$problems+='another sign-in task was removed'}
        if(-not $case.kept -and $null -ne $left){$problems+='its own sign-in task was kept'}
        Add-Result $case.order $problems
    }
}
catch{Add-Result 'fixture' @('The check stopped: '+$_.Exception.Message)}
finally{
    foreach($session in $live.ToArray()){$failed=Stop-Real $session;if($failed){Add-Result 'fixture-cleanup' $failed}}
    foreach($name in $tasks){Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue}
    $workerExe=Join-Path $Frame 'bin\session\RooIndustries.SessionHost.exe'
    foreach($worker in @(Get-CimInstance Win32_Process -Filter "Name='RooIndustries.SessionHost.exe'"|Where-Object {$_.ExecutablePath -ieq $workerExe})){Stop-Process -Id $worker.ProcessId -Force -ErrorAction SilentlyContinue}
    foreach($process in $children){if(-not $process.HasExited){try{$process.Kill()}catch{}}}
    foreach($name in $tasks){Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue}
    Restore-RooIndustriesEnvironment $savedEnvironment
    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey,$false)
    ConvertTo-Json -InputObject $results -Depth 5|Set-Content -LiteralPath $Result
    foreach($folder in @($Frame,$data)){if(Test-Path -LiteralPath $folder){Remove-Item -LiteralPath $folder -Recurse -Force}}
}
$results|Format-Table -AutoSize|Out-String -Width 400
if(@($results|Where-Object {-not $_.passed}).Count){throw ('Start cleanup orders failed; see '+$Result)}
