$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$shell=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$allowed=@('Invoke-GovernorSetup.ps1')
$failures=[Collections.Generic.List[string]]::new()
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-language-guard-'+[guid]::NewGuid().ToString('N'))
function Quote([string]$Text){"'"+$Text.Replace("'","''")+"'"}
function Get-Arguments([string]$Path){
    $tree=[Management.Automation.Language.Parser]::ParseFile($Path,[ref]$null,[ref]$null)
    foreach($parameter in @($tree.ParamBlock.Parameters)){
        $mandatory=@($parameter.Attributes|Where-Object {$_.TypeName.Name -eq 'Parameter' -and @($_.NamedArguments|Where-Object ArgumentName -eq 'Mandatory').Count})
        if(-not $mandatory.Count){continue}
        $set=@($parameter.Attributes|Where-Object {$_.TypeName.Name -eq 'ValidateSet'})
        $range=@($parameter.Attributes|Where-Object {$_.TypeName.Name -eq 'ValidateRange'})
        $value=if($set.Count){$set[0].PositionalArguments[0].Value}elseif($range.Count){[string]$range[0].PositionalArguments[0].Value}else{'fixture'}
        '-'+$parameter.Name.VariablePath.UserPath+' '+(Quote $value)
    }
}
function Invoke-Entry([string]$Path,[string]$Label,[string[]]$Arguments,[bool]$WithOutput,[bool]$Constrained,[string]$Expected){
    $case=Join-Path $work ([guid]::NewGuid().ToString('N'))
    foreach($folder in 'temp','local','roaming','out'){[void][IO.Directory]::CreateDirectory((Join-Path $case $folder))}
    $call=@('&',(Quote $Path))+$Arguments
    if($WithOutput){$call+=@('-OutputPath',(Quote (Join-Path $case 'out\result.json')))}
    $mode=if($Constrained){"`$ExecutionContext.SessionState.LanguageMode='ConstrainedLanguage'; "}else{''}
    $command='Set-Location -LiteralPath '+(Quote $case)+"; Set-StrictMode -Version Latest; `$ErrorActionPreference='SilentlyContinue'; "+$mode+($call -join ' ')
    $env:TEMP=Join-Path $case 'temp';$env:TMP=$env:TEMP
    $env:LOCALAPPDATA=Join-Path $case 'local';$env:APPDATA=Join-Path $case 'roaming'
    $errors=Join-Path $work ([guid]::NewGuid().ToString('N')+'.err')
    try{$output=@(& {$ErrorActionPreference='Continue';& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command 2>$errors});$code=$LASTEXITCODE}
    finally{foreach($key in @($saved.Keys)){[Environment]::SetEnvironmentVariable($key,$saved[$key])}}
    $stderr=[IO.File]::ReadAllText($errors)
    $written=@(Get-ChildItem -LiteralPath $case -Recurse -Force -File|ForEach-Object {$_.FullName.Substring($case.Length)})
    if($code -ne 0 -and $stderr.Contains($Expected) -and -not ($output -join '').Trim() -and -not $written.Count){
        Write-Output ('PASS '+$Label+' stops before its body and writes nothing')
    }else{
        $failures.Add($Label+': exit '+$code+', wrote '+($written -join ',')+', stderr '+$stderr.Trim())
        Write-Output ('FAIL '+$Label)
    }
}
$saved=@{}
foreach($name in 'TEMP','TMP','LOCALAPPDATA','APPDATA'){$saved[$name]=[Environment]::GetEnvironmentVariable($name)}
try{
    $names=@(Get-Content -LiteralPath (Join-Path $root 'tools\release\shipped-scripts.txt')|ForEach-Object {$_.Trim()}|Where-Object {$_ -like '*.ps1' -and $_ -notlike '*.Common.ps1' -and $_ -notin $allowed})
    $names+=@('Start-ProcessPolicySession','Stop-ProcessPolicySession','Get-ProcessPolicyAuditHistory','Get-ProcessPolicySessionStatus')|ForEach-Object {$_+'.ps1'}
    $names+=@('Invoke-StutterOptimizationExecutor','Invoke-UninstallCleanupExecution')|ForEach-Object {$_+'.ps1'}
    if($names.Count -lt 40){throw ('Only '+$names.Count+' shipped entry scripts were found')}
    $lone=$null
    foreach($name in $names){
        $path=Join-Path $root ('backend\scripts\'+$name)
        $tree=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$null)
        $arguments=@(Get-Arguments $path)
        $outputs=@($false)
        if(@($tree.ParamBlock.Parameters|Where-Object {$_.Name.VariablePath.UserPath -eq 'OutputPath'}).Count){$outputs+=$true;if(-not $lone){$lone=@{Name=$name;Arguments=$arguments}}}
        foreach($withOutput in $outputs){
            Invoke-Entry $path ($name+$(if($withOutput){' with OutputPath'}else{''})+' in Constrained Language') $arguments $withOutput $true 'FULL_LANGUAGE_REQUIRED'
        }
    }
    $folder=Join-Path $work 'without-guard'
    [void][IO.Directory]::CreateDirectory($folder)
    Copy-Item -LiteralPath (Join-Path $root ('backend\scripts\'+$lone.Name)) -Destination $folder
    foreach($constrained in $true,$false){
        Invoke-Entry (Join-Path $folder $lone.Name) ($lone.Name+' without its guard file in '+$(if($constrained){'Constrained'}else{'Full'})+' Language') $lone.Arguments $true $constrained 'CommandNotFoundException'
    }
}finally{
    foreach($key in @($saved.Keys)){[Environment]::SetEnvironmentVariable($key,$saved[$key])}
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if($failures.Count){throw ('Language guard checks failed: '+($failures -join '; '))}
