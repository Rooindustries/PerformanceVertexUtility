param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
function Check([bool]$Passed,[string]$Message){if(-not $Passed){throw $Message};Write-Output ('PASS '+$Message)}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){Write-Output 'SKIP Protecting a folder needs administrator rights to write its own marker value';return}
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$id=[Guid]::NewGuid().ToString('N').Substring(0,12)
$local=[Environment]::GetFolderPath('LocalApplicationData')
$data=Join-Path $local ('RooIndustriesDataFix-gate-'+$id)
$operations=Join-Path $data 'operations'
$hostDirectory=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-gate-host-'+$id)
$hookDirectory=$hostDirectory+'-hooks'
$real=Join-Path $local ('RooIndustriesDataFix-gate-'+$id+'-real')
$away=$real+'-away'
$held=$real+'-held'
$heldAway=$held+'-away'
$markerKey='SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
function Invoke-Host([string]$Action,[hashtable]$Fields,[string]$Signal=''){
    $request=@{schemaVersion=1;repoRoot=$repoRoot}
    foreach($key in $Fields.Keys){$request[$key]=$Fields[$key]}
    $dll=Join-Path $hostDirectory 'Optimizer.Host.dll'
    if($Signal){[IO.File]::WriteAllText($Signal+'.release','');$dll=Join-Path $hookDirectory 'Optimizer.Host.dll'}
    $text=Invoke-RooIndustriesWithEnvironment @{ROO_INDUSTRIES_TEST_HOLD_SIGNAL=$Signal} {@(($request|ConvertTo-Json -Depth 8 -Compress)|& $DotNetPath $dll $Action '-') -join "`n"}
    $result=$text|ConvertFrom-Json
    $held=$Signal -and (Test-Path -LiteralPath ($Signal+'.held'))
    return [pscustomobject]@{ok=($result.status -eq 'completed');message=[string]$result.error.message;held=$held}
}
function Get-Sites([string]$Root){
    return @(
        @{label='cleanup-restore';action='cleanup-restore';refusal='made by an earlier version';fields=@{journalPath=(Join-Path $Root 'cleanup-1\journal.json');confirm=$true}},
        @{label='cleanup-batch-restore';action='cleanup-batch-restore';refusal='made by an earlier version';fields=@{journalPath=(Join-Path $Root 'cleanup-batch-2\journal.json');confirm=$true}},
        @{label='process-restore';action='process-restore';refusal='saved by an older version';fields=@{journalPath=(Join-Path $Root 'process-1\journal.json');confirm=$true}},
        @{label='protected-session-recover';action='protected-session-recover';refusal='saved by an older version';fields=@{sessionRoot=(Join-Path $Root 'game-session-1\session');operationId='gate';confirm=$true}},
        @{label='cleanup-batch-apply';action='cleanup-batch-apply';refusal='saved by an older version';fields=@{previewPath=(Join-Path $Root 'cleanup-batch-1\preview.json');reviewHash='00';journalPath=(Join-Path $Root 'cleanup-batch-1\journal.json');confirm=$true}}
    )
}
$siteFiles=@('cleanup-1\journal.json','cleanup-batch-2\journal.json','process-1\journal.json','game-session-1\session\session.json','cleanup-batch-1\journal.json')
function Invoke-HeldHost($Site,[string]$Signal,[string]$Root){
    $request=@{schemaVersion=1;repoRoot=$repoRoot}
    foreach($key in $Site.fields.Keys){$request[$key]=$Site.fields[$key]}
    $start=[Diagnostics.ProcessStartInfo]::new($DotNetPath,('"'+(Join-Path $hookDirectory 'Optimizer.Host.dll')+'" '+$Site.action+' -'))
    $start.UseShellExecute=$false;$start.RedirectStandardInput=$true;$start.RedirectStandardOutput=$true;$start.CreateNoWindow=$true
    $start.EnvironmentVariables['ROO_INDUSTRIES_TEST_HOLD_SIGNAL']=$Signal
    $process=[Diagnostics.Process]::Start($start)
    try {
        $process.StandardInput.Write(($request|ConvertTo-Json -Depth 8 -Compress));$process.StandardInput.Close()
        $output=$process.StandardOutput.ReadToEndAsync()
        $deadline=[DateTime]::UtcNow.AddSeconds(60)
        while(-not (Test-Path -LiteralPath ($Signal+'.held')) -and -not $process.HasExited -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 100}
        $paused=Test-Path -LiteralPath ($Signal+'.held')
        $during=Invoke-RooIndustriesStandard 'Rename-Item -LiteralPath $env:ROO_INDUSTRIES_STANDARD_PATH -NewName $env:ROO_INDUSTRIES_STANDARD_NAME' @{PATH=$Root;NAME=(Split-Path $Root -Leaf)+'-away'}
    } finally {[IO.File]::WriteAllText($Signal+'.release','')}
    if(-not $process.WaitForExit(90000)){$process.Kill();throw ($Site.label+' did not finish after its pause')}
    $result=$output.Result|ConvertFrom-Json
    return [pscustomobject]@{held=$paused;during=$during;message=[string]$result.error.message}
}
try {
    & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -o $hostDirectory|Out-Null
    if($LASTEXITCODE -ne 0){throw 'Optimizer host publish failed'}
    & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -p:GovernorTestHooks=true -o $hookDirectory|Out-Null
    if($LASTEXITCODE -ne 0){throw 'Optimizer host publish with test hooks failed'}
    foreach($file in @('process-1\journal.json','game-session-1\session\session.json','cleanup-batch-1\journal.json')){
        $path=Join-Path $operations $file
        [IO.Directory]::CreateDirectory((Split-Path $path))|Out-Null
        [IO.File]::WriteAllText($path,'{}')
    }
    Start-Sleep -Milliseconds 300
    $secured=Invoke-Host 'operations-secure' @{operationsRoot=$operations;confirm=$true}
    Check $secured.ok ('The earlier recovery folder is protected and its journals are carried: '+$secured.message)
    $earlier='saved by an older version'
    $requests=@(
        @{label='process-restore';action='process-restore';fields=@{journalPath=(Join-Path $operations 'process-1\journal.json');confirm=$true}},
        @{label='protected-session-recover';action='protected-session-recover';fields=@{sessionRoot=(Join-Path $operations 'game-session-1\session');operationId='gate';confirm=$true}},
        @{label='cleanup-batch-apply';action='cleanup-batch-apply';fields=@{previewPath=(Join-Path $operations 'cleanup-batch-1\preview.json');reviewHash='00';journalPath=(Join-Path $operations 'cleanup-batch-1\journal.json');confirm=$true}}
    )
    foreach($item in $requests){
        $refused=Invoke-Host $item.action $item.fields
        Check ((-not $refused.ok) -and $refused.message -like ('*'+$earlier+'*')) ($item.label+' refuses a journal carried from before protection and says why: '+$refused.message)
        $accepted=Invoke-Host $item.action ($item.fields+@{acceptEarlierVersion=$true}) (Join-Path $hookDirectory ('signal-accepted-'+$item.label))
        Check ($accepted.held -and $accepted.message -notlike ('*'+$earlier+'*')) ($item.label+' goes past the confirmation once the user confirmed it: '+$accepted.message)
    }
    Start-Sleep -Milliseconds 300
    $freshPath=Join-Path $operations 'process-2\journal.json'
    [IO.Directory]::CreateDirectory((Split-Path $freshPath))|Out-Null
    [IO.File]::WriteAllText($freshPath,'{}')
    $fresh=Invoke-Host 'process-restore' @{journalPath=$freshPath;confirm=$true} (Join-Path $hookDirectory 'signal-fresh')
    Check ($fresh.held -and $fresh.message -notlike ('*'+$earlier+'*')) ('A journal written after protection needs no confirmation: '+$fresh.message)
    $protected=Invoke-Host 'operations-secure' @{operationsRoot=$real;confirm=$true}
    Check $protected.ok ('A second data folder is protected: '+$protected.message)
    Start-Sleep -Milliseconds 300
    foreach($file in $siteFiles){$path=Join-Path $real $file;[IO.Directory]::CreateDirectory((Split-Path $path))|Out-Null;[IO.File]::WriteAllText($path,'{}')}
    foreach($site in (Get-Sites $real)){
        $trusted=Invoke-Host $site.action $site.fields (Join-Path $hookDirectory ('signal-trusted-'+$site.label))
        Check ($trusted.held -and $trusted.message -notlike ('*'+$site.refusal+'*')) ($site.label+' trusts the real protected folder: '+$trusted.message)
    }
    $replace='Rename-Item -LiteralPath $env:ROO_INDUSTRIES_STANDARD_PATH -NewName $env:ROO_INDUSTRIES_STANDARD_NAME'
    $replace+='; foreach($file in $env:ROO_INDUSTRIES_STANDARD_FILES -split ''\|''){$path=Join-Path $env:ROO_INDUSTRIES_STANDARD_PATH $file'
    $replace+='; [IO.Directory]::CreateDirectory((Split-Path $path))|Out-Null; [IO.File]::WriteAllText($path,''{}'')}'
    $swapped=Invoke-RooIndustriesStandard $replace @{PATH=$real;NAME=(Split-Path $away -Leaf);FILES=$siteFiles -join '|'}
    Check ($swapped -eq 'DONE' -and (Get-Item -LiteralPath $real).GetAccessControl().GetOwner([Security.Principal.SecurityIdentifier]).Value -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) ('The data folder is replaced while the app is stopped: '+$swapped)
    $unprotected='*not protected yet*'
    foreach($site in (Get-Sites $real)){
        $refused=Invoke-Host $site.action $site.fields
        $expected=if($site.refusal -eq $earlier){$unprotected}else{'*'+$site.refusal+'*'}
        Check ((-not $refused.ok) -and $refused.message -like $expected) ($site.label+' does not trust a replaced data folder: '+$refused.message)
    }
    $outside=Join-Path $hostDirectory 'outside'
    foreach($file in $siteFiles){
        $path=Join-Path $outside $file
        [IO.Directory]::CreateDirectory((Split-Path $path))|Out-Null
        [IO.File]::WriteAllText($path,'{}')
    }
    foreach($site in @(Get-Sites $real|Where-Object {$_.refusal -eq $earlier})){
        $confirmed=Invoke-Host $site.action ($site.fields+@{acceptEarlierVersion=$true})
        Check ((-not $confirmed.ok) -and $confirmed.message -like $unprotected) ($site.label+' refuses a replaced data folder before reading it, even after the confirmation: '+$confirmed.message)
    }
    foreach($site in @(Get-Sites $outside|Where-Object {$_.refusal -eq $earlier})){
        foreach($accept in @($false,$true)){
            $refused=Invoke-Host $site.action ($site.fields+@{acceptEarlierVersion=$accept})
            Check ((-not $refused.ok) -and $refused.message -like $unprotected) ($site.label+' refuses a file outside the protected data folder before reading it (confirmed: '+$accept+'): '+$refused.message)
        }
    }
    $secured=Invoke-Host 'operations-secure' @{operationsRoot=$held;confirm=$true}
    Check $secured.ok ('A third data folder is protected: '+$secured.message)
    Start-Sleep -Milliseconds 300
    foreach($file in $siteFiles){$path=Join-Path $held $file;[IO.Directory]::CreateDirectory((Split-Path $path))|Out-Null;[IO.File]::WriteAllText($path,'{}')}
    foreach($site in (Get-Sites $held)){
        $signal=Join-Path $hookDirectory ('signal-'+$site.label)
        $run=Invoke-HeldHost $site $signal $held
        Check ($run.held -and $run.during -like 'REFUSED*') ($site.label+' keeps the protected folder in place from its check to its use: '+$run.during)
        Check ($run.message -notlike ('*'+$site.refusal+'*')) ($site.label+' then works from the protected folder it held: '+$run.message)
    }
} finally {
    $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($markerKey,$true)
    if($key){
        foreach($path in @($data,$operations,$real,$held)){$name=Get-RooIndustriesDataRootMarkerName $path;foreach($suffix in '','|protected-at','|identity'){$key.DeleteValue($name+$suffix,$false)}}
        $key.Dispose()
    }
    foreach($path in @($data,$hostDirectory,$hookDirectory,$real,$away,$held,$heldAway)){if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path -Recurse -Force}}
    foreach($leftover in @(Get-ChildItem -LiteralPath $local -Directory -Filter ('RooIndustriesDataFix-gate-'+$id+'*') -ErrorAction SilentlyContinue)){Remove-Item -LiteralPath $leftover.FullName -Recurse -Force}
}
Check (@($data,$hostDirectory,$hookDirectory,$real,$away,$held,$heldAway|Where-Object {Test-Path -LiteralPath $_}).Count -eq 0) 'The scenario removes its folders and marker values'
