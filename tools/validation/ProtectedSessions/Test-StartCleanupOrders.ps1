param([Parameter(Mandatory=$true)][string]$Frame,[Parameter(Mandatory=$true)][string]$Repo,[Parameter(Mandatory=$true)][string]$Dotnet,[string]$ExpectedMachine='',[string]$ExpectedUserSid='',[string]$Child='')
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
if($Frame -notmatch '^C:\\RooBuild\\roo-industries-start-cleanup-[a-f0-9]{32}$'){throw 'Fresh fixture frame required'}
[IO.Directory]::CreateDirectory($Frame)|Out-Null
$bin=Join-Path $Frame 'bin'
& $Dotnet publish (Join-Path $Repo 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release -o $bin -p:GovernorTestHooks=true --nologo *> (Join-Path $Frame 'build-host.log')
if($LASTEXITCODE -ne 0){throw 'Host build failed; inspect build-host.log'}
& $Dotnet publish (Join-Path $Repo 'backend\native\Optimizer.SessionHost\Optimizer.SessionHost.csproj') -c Release -r win-x64 --self-contained true -o (Join-Path $bin 'session') --nologo *> (Join-Path $Frame 'build-session.log')
if($LASTEXITCODE -ne 0){throw 'Session worker build failed; inspect build-session.log'}
$hostDll=Join-Path $bin 'Optimizer.Host.dll'
$worker=Join-Path $bin 'session\RooIndustries.SessionHost.exe'
$script=Join-Path $Repo 'backend\scripts\Invoke-ProtectedGameSession.ps1'
$owner=$identity.User.Value
$tasks=New-Object Collections.Generic.List[string]
$children=New-Object Collections.Generic.List[Diagnostics.Process]
$results=@()

$ast=[Management.Automation.Language.Parser]::ParseFile($script,[ref]$null,[ref]$null)
$functions=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst]},$false)|ForEach-Object {$_.Extent.Text})
$cleanup=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -ceq '$status.hostRunning -eq $false'},$true))
if($cleanup.Count -ne 1){throw 'The Start cleanup was not found in the script.'}

function Get-Suffix([string]$Text){$sha=[Security.Cryptography.SHA256]::Create();try{return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text.ToLowerInvariant())))).Replace('-','').Substring(0,16)}finally{$sha.Dispose()}}
function New-Token{return [guid]::NewGuid().ToString('N')}
function Write-Note([string]$Path,[hashtable]$Body){[IO.File]::WriteAllText($Path,($Body|ConvertTo-Json -Depth 5),[Text.UTF8Encoding]::new($false))}
function Get-Quoted([string]$Text){return "'"+$Text.Replace("'","''")+"'"}
function Set-FixtureTask([string]$Name,[string]$Description,[string]$Token){
    $xmlPath=Join-Path $Frame ('task-'+$Token+'.xml')
    $xml='<?xml version="1.0" encoding="UTF-16"?><Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task"><RegistrationInfo><Description>'+[Security.SecurityElement]::Escape($Description)+'</Description></RegistrationInfo><Settings><Enabled>false</Enabled></Settings><Actions><Exec><Command>cmd.exe</Command><Arguments>/c rem "?'+$Token+'"</Arguments></Exec></Actions></Task>'
    [IO.File]::WriteAllText($xmlPath,$xml,[Text.Encoding]::Unicode)
    if(-not $tasks.Contains($Name)){$tasks.Add($Name)}
    $out=& schtasks.exe /Create /TN $Name /XML $xmlPath /F 2>&1
    if($LASTEXITCODE -ne 0){throw ('The fixture task was not registered: '+($out -join ' '))}
}
function Get-FixtureToken([string]$Name){
    $task=Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    if(-not $task){return $null}
    if([string]$task.Actions[0].Arguments -cmatch '\?([0-9a-f]{32})"?\s*$'){return $Matches[1]}
    return ''
}
function Get-Session([string]$Root){return @{root=$Root;name='Roo Industries Protected Session '+(Get-Suffix $Root);description='Roo Industries protected game session | '+$owner+' | '+$Root}}
function Publish-Start($Session,[string]$Token){
    [IO.Directory]::CreateDirectory($Session.root)|Out-Null
    $clock=[Diagnostics.Stopwatch]::StartNew();$lock=$null
    while(-not $lock){try{$lock=[IO.File]::Open((Join-Path $Session.root 'worker.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)}catch [IO.IOException]{if($clock.Elapsed.TotalSeconds -ge 20){throw 'The newer start never got the worker lock.'};Start-Sleep -Milliseconds 50}}
    try{
        Set-FixtureTask $Session.name $Session.description $Token
        Write-Note (Join-Path $Session.root 'worker-request.json') @{schemaVersion=1;repoRoot=$Repo;sessionRoot=$Session.root;confirm=$true;startToken=$Token}
    }finally{$lock.Dispose()}
}
function Test-Survived($Session,[string]$Token){
    $problems=@()
    $request=Join-Path $Session.root 'worker-request.json'
    if((Get-FixtureToken $Session.name) -cne $Token){$problems+='the newer start''s task is gone'}
    if(-not(Test-Path -LiteralPath $request) -or (Get-Content -LiteralPath $request -Raw|ConvertFrom-Json).startToken -cne $Token){$problems+='the newer start''s request is gone'}
    if($problems.Count){return $problems}
    $status=(@((@{schemaVersion=1;repoRoot=$Repo;sessionRoot=$Session.root;confirm=$false}|ConvertTo-Json)|& $Dotnet $hostDll 'protected-session-status' '-') -join "`n"|ConvertFrom-Json).data
    if($status.hostRunning -ne $true){$problems+='the newer start no longer reads as starting'}
    return $problems
}
function Start-Child([string]$Dir,[string]$File,[hashtable]$Arguments,[string]$Pattern){
    Write-Note (Join-Path $Dir 'child.json') @{file=$File;arguments=$Arguments;pattern=$Pattern}
    $line=@('-NoProfile','-ExecutionPolicy','Bypass','-File',$PSCommandPath,'-Frame',$Frame,'-Repo',$Repo,'-Dotnet',$Dotnet,'-Child',$Dir)|ForEach-Object {'"'+$_+'"'}
    $process=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ($line -join ' ') -NoNewWindow -PassThru
    $children.Add($process)
    return $process
}
function Assert-PauseLine([string]$File,[string]$Pattern){if(-not(Select-String -LiteralPath $File -Pattern $Pattern -Quiet)){throw ('The cleanup pause point was not found in '+$File)}}
function Wait-Child($Process){if(-not $Process.WaitForExit(90000)){throw 'A fixture process did not finish.'}}
function Wait-Pause($Process,[string[]]$Markers){
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while(-not @($Markers|Where-Object {Test-Path -LiteralPath $_}).Count -and -not $Process.HasExited -and $clock.Elapsed.TotalSeconds -lt 30){Start-Sleep -Milliseconds 50}
    if(@($Markers|Where-Object {Test-Path -LiteralPath $_}).Count){return @()}
    return @('the cleanup never paused')
}
function Add-Result([string]$Order,[object[]]$Problems){$script:results+=[pscustomobject]@{order=$Order;passed=-not @($Problems).Count;problems=@($Problems)}}
function New-Order([string]$Name){return [IO.Directory]::CreateDirectory((Join-Path $Frame ('o\'+$Name))).FullName}
function New-StartOrder([string]$Name){
    $dir=New-Order $Name
    $session=Get-Session (Join-Path $dir 'session')
    $tokenA=New-Token
    Publish-Start $session $tokenA
    Write-Note (Join-Path $session.root 'worker-error.json') @{error='The fixture worker refused.';startToken=$tokenA}
    $lines=@('$ErrorActionPreference=''Stop''',('. '+(Get-Quoted (Join-Path $Repo 'backend\scripts\BrandCompatibility.Common.ps1'))))+$functions+@(
        ('$repoRoot='+(Get-Quoted $Repo)),'$ConfirmApply=$true',('$DotNetPath='+(Get-Quoted $Dotnet)),('$hostArgs=@('+(Get-Quoted $hostDll)+')'),
        ('$SessionRoot='+(Get-Quoted $session.root)),('$taskName='+(Get-Quoted $session.name)),('$startToken='+(Get-Quoted $tokenA)),'$madeRoot=$false',
        '$requestPath=Join-Path $SessionRoot ''worker-request.json''','$failurePath=Join-Path $SessionRoot ''worker-error.json''',
        '$noReason=''The background session program stopped before it changed anything.''','$status=[pscustomobject]@{hostRunning=$false;state=$null}',$cleanup[0].Extent.Text)
    $file=Join-Path $dir 'cleanup.ps1'
    [IO.File]::WriteAllLines($file,[string[]]$lines,[Text.UTF8Encoding]::new($true))
    return @{dir=$dir;session=$session;tokenA=$tokenA;tokenB=(New-Token);cleanup=$file}
}
function New-SavedOrder([string]$Name,[string]$FileToken,[string]$TaskToken){
    $dir=New-Order $Name
    $ops=[IO.Directory]::CreateDirectory((Join-Path $dir 'operations')).FullName
    $taskName='Performance Vertex Utility Saved Launch Settings '+(Get-Suffix ($owner+'|'+$ops))
    [IO.File]::WriteAllText((Join-Path $ops 'saved-settings-start.token'),$FileToken)
    Set-FixtureTask $taskName ('Performance Vertex Utility saved launch settings | '+$owner+' | '+$ops) $TaskToken
    return @{dir=$dir;ops=$ops;name=$taskName}
}
function Invoke-Script($Order,[string]$Action,[string]$Pattern=''){
    return Start-Child $Order.dir $script @{Action=$Action;OperationsRoot=$Order.ops;HostDirectory=$bin;DotNetPath=$Dotnet;ConfirmApply=$true} $Pattern
}

try{
    $o=New-StartOrder 'start-before'
    Publish-Start $o.session $o.tokenB
    Wait-Child (Start-Child $o.dir $o.cleanup @{} '')
    Add-Result 'start-before' (Test-Survived $o.session $o.tokenB)

    $o=New-StartOrder 'start-during'
    Assert-PauseLine $o.cleanup '^\s*Remove-SessionTask \$taskName\s*$|Remove-StartTask \$SessionRoot \$startToken -Ended -Files'
    [IO.File]::WriteAllText((Join-Path $o.session.root 'remove-pause.request'),'3000')
    $child=Start-Child $o.dir $o.cleanup @{} '^\s*Remove-SessionTask \$taskName\s*$'
    $problems=Wait-Pause $child @((Join-Path $o.dir 'paused'),(Join-Path $o.session.root 'remove-paused'))
    Publish-Start $o.session $o.tokenB
    [IO.File]::WriteAllText((Join-Path $o.dir 'resume'),'')
    Wait-Child $child
    Add-Result 'start-during' (@($problems)+@(Test-Survived $o.session $o.tokenB))

    $o=New-StartOrder 'start-after'
    Wait-Child (Start-Child $o.dir $o.cleanup @{} '')
    $problems=@()
    if($null -ne (Get-FixtureToken $o.session.name)){$problems+='the old start''s own task was kept'}
    if(Test-Path -LiteralPath (Join-Path $o.session.root 'worker-request.json')){$problems+='the old start''s own request was kept'}
    Publish-Start $o.session $o.tokenB
    Add-Result 'start-after' (@($problems)+@(Test-Survived $o.session $o.tokenB))

    foreach($case in @(@{order='worker-earlier';own=$false},@{order='worker-own';own=$true})){
        $o=New-StartOrder $case.order
        Publish-Start $o.session $o.tokenB
        $arguments=@('run',(Join-Path $o.session.root 'worker-request.json'))+@(if($case.own){$o.tokenA})
        $process=Start-Process -FilePath $worker -ArgumentList (($arguments|ForEach-Object {'"'+$_+'"'}) -join ' ') -NoNewWindow -PassThru -RedirectStandardError (Join-Path $o.dir 'worker.log')
        $children.Add($process)
        Wait-Child $process
        Add-Result $case.order (Test-Survived $o.session $o.tokenB)
    }

    $file=New-Token
    foreach($case in @(@{order='saved-stop-other';action='StopWatchAtSignIn';task=(New-Token);kept=$true},@{order='saved-stop-own';action='StopWatchAtSignIn';task=$file;kept=$false},
        @{order='saved-removeall-other';action='RemoveAll';task=(New-Token);kept=$true},@{order='saved-removeall-own';action='RemoveAll';task=$file;kept=$false})){
        $o=New-SavedOrder $case.order $file $case.task
        Wait-Child (Invoke-Script $o $case.action)
        $left=Get-FixtureToken $o.name
        $problems=@()
        if($case.kept -and $left -cne $case.task){$problems+='another start''s sign-in task was removed'}
        if(-not $case.kept -and $null -ne $left){$problems+='its own sign-in task was kept'}
        Add-Result $case.order $problems
    }

    foreach($case in @(@{order='orphan-removed';newer=$false},@{order='orphan-during';newer=$true})){
        $dir=New-Order $case.order
        $o=@{dir=$dir;ops=(Join-Path $dir 'operations')}
        $session=Get-Session (Join-Path $o.ops 'game-session-fixture\session')
        $pause=if($case.newer){'Remove-SessionTask \$leftover\.TaskName|Remove-StartTask \(@\(\[string\]\$leftover'}else{''}
        if($pause){Assert-PauseLine $script $pause}
        Set-FixtureTask $session.name $session.description (New-Token)
        $child=Invoke-Script $o 'RemoveAll' $pause
        $problems=@()
        if($case.newer){
            $problems+=@(Wait-Pause $child @(Join-Path $dir 'paused'))
            $tokenB=New-Token
            Publish-Start $session $tokenB
            [IO.File]::WriteAllText((Join-Path $dir 'resume'),'')
        }
        Wait-Child $child
        if($case.newer){$problems+=@(Test-Survived $session $tokenB)}
        else{
            if($null -ne (Get-FixtureToken $session.name)){$problems+='the leftover task was kept'}
            if(Test-Path -LiteralPath (Split-Path $session.root -Parent)){$problems+='the folders made to remove it were kept'}
        }
        Add-Result $case.order $problems
    }
}
finally{
    foreach($process in $children){if(-not $process.HasExited){try{$process.Kill()}catch{}}}
    foreach($name in $tasks){Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue}
}
ConvertTo-Json -InputObject $results -Depth 5|Set-Content -LiteralPath (Join-Path $Frame 'start-cleanup-orders.json')
$results|Format-Table -AutoSize|Out-String -Width 400
if(@($results|Where-Object {-not $_.passed}).Count){throw 'Start cleanup orders failed; see start-cleanup-orders.json'}
