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
$saved=@{}
foreach($name in 'TEMP','TMP','LOCALAPPDATA','APPDATA'){$saved[$name]=[Environment]::GetEnvironmentVariable($name)}
try{
    $names=@(Get-Content -LiteralPath (Join-Path $root 'tools\release\shipped-scripts.txt')|ForEach-Object {$_.Trim()}|Where-Object {$_ -like '*.ps1' -and $_ -notlike '*.Common.ps1' -and $_ -notin $allowed})
    $names+=@('Start-ProcessPolicySession','Stop-ProcessPolicySession','Get-ProcessPolicyAuditHistory','Get-ProcessPolicySessionStatus')|ForEach-Object {$_+'.ps1'}
    $names+=@('Invoke-StutterOptimizationExecutor','Invoke-UninstallCleanupExecution')|ForEach-Object {$_+'.ps1'}
    if($names.Count -lt 40){throw ('Only '+$names.Count+' shipped entry scripts were found')}
    foreach($name in $names){
        $path=Join-Path $root ('backend\scripts\'+$name)
        $tree=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$null)
        $arguments=@(Get-Arguments $path)
        $outputs=@($false)
        if(@($tree.ParamBlock.Parameters|Where-Object {$_.Name.VariablePath.UserPath -eq 'OutputPath'}).Count){$outputs+=$true}
        foreach($withOutput in $outputs){
            $case=Join-Path $work ([guid]::NewGuid().ToString('N'))
            foreach($folder in 'temp','local','roaming','out'){[void][IO.Directory]::CreateDirectory((Join-Path $case $folder))}
            $call=@('&',(Quote $path))+$arguments
            if($withOutput){$call+=@('-OutputPath',(Quote (Join-Path $case 'out\result.json')))}
            $command="`$ExecutionContext.SessionState.LanguageMode='ConstrainedLanguage'; "+($call -join ' ')
            $env:TEMP=Join-Path $case 'temp';$env:TMP=$env:TEMP
            $env:LOCALAPPDATA=Join-Path $case 'local';$env:APPDATA=Join-Path $case 'roaming'
            $errors=Join-Path $work ([guid]::NewGuid().ToString('N')+'.err')
            try{$output=@(& {$ErrorActionPreference='Continue';& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command 2>$errors});$code=$LASTEXITCODE}
            finally{foreach($key in @($saved.Keys)){[Environment]::SetEnvironmentVariable($key,$saved[$key])}}
            $stderr=[IO.File]::ReadAllText($errors)
            $written=@(Get-ChildItem -LiteralPath $case -Recurse -Force -File|ForEach-Object {$_.FullName.Substring($case.Length)})
            $label=$name+$(if($withOutput){' with OutputPath'}else{''})
            if($code -ne 0 -and $stderr.Contains('FULL_LANGUAGE_REQUIRED') -and -not ($output -join '').Trim() -and -not $written.Count){
                Write-Output ('PASS '+$label+' refuses in Constrained Language and writes nothing')
            }else{
                $failures.Add($label+': exit '+$code+', wrote '+($written -join ',')+', stderr '+$stderr.Trim())
                Write-Output ('FAIL '+$label)
            }
        }
    }
}finally{
    foreach($key in @($saved.Keys)){[Environment]::SetEnvironmentVariable($key,$saved[$key])}
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if($failures.Count){throw ('Language guard checks failed: '+($failures -join '; '))}
