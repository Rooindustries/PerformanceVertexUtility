$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$shell=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$failures=[Collections.Generic.List[string]]::new()
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-language-guard-'+[guid]::NewGuid().ToString('N'))
. (Join-Path $root 'tools\validation\ConstrainedRun.Common.ps1')
function Quote([string]$Text){"'"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Text)+"'"}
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
    $given=@($Arguments|Where-Object {-not ($WithOutput -and $_ -like '-OutputPath *')})
    if($WithOutput){$given+=@('-OutputPath',(Quote (Join-Path $case 'out\result.json')))}
    $body=Join-Path $work ([guid]::NewGuid().ToString('N')+'.body.txt')
    $run=if($Constrained){"`$ExecutionContext.SessionState.LanguageMode='ConstrainedLanguage'; "+(Get-ConstrainedRun $Path ($given -join ' ') $body)}else{'& '+(Quote $Path)+' '+($given -join ' ')}
    $command='Set-Location -LiteralPath '+(Quote $case)+"; Set-StrictMode -Version Latest; `$ErrorActionPreference='SilentlyContinue'; "+$run
    $env:TEMP=Join-Path $case 'temp';$env:TMP=$env:TEMP
    $env:LOCALAPPDATA=Join-Path $case 'local';$env:APPDATA=Join-Path $case 'roaming'
    $errors=Join-Path $work ([guid]::NewGuid().ToString('N')+'.err')
    try{$output=@(& {$ErrorActionPreference='Continue';& $shell -NoProfile -NonInteractive -OutputFormat Text -ExecutionPolicy Bypass -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))) 2>$errors});$code=$LASTEXITCODE}
    finally{foreach($key in @($saved.Keys)){[Environment]::SetEnvironmentVariable($key,$saved[$key])}}
    $stderr=[IO.File]::ReadAllText($errors)
    $written=@(Get-ChildItem -LiteralPath $case -Recurse -Force -File|ForEach-Object {$_.FullName.Substring($case.Length)})
    $mode=if($Constrained){Get-ConstrainedMode $body}else{'not forced'}
    if((-not $Constrained -or $mode -ceq 'ConstrainedLanguage') -and $code -ne 0 -and $stderr.Contains($Expected) -and -not ($output -join '').Trim() -and -not $written.Count){
        Write-Output ('PASS '+$Label+' stops before its body and writes nothing, mode='+$mode)
    }else{
        $failures.Add($Label+': mode='+$mode+', exit '+$code+', wrote '+($written -join ',')+', stderr '+$stderr.Trim())
        Write-Output ('FAIL '+$Label+' mode='+$mode)
    }
}
function Invoke-Wrapper([string]$Guard,[bool]$Constrained){
    $folder=Join-Path $work ([guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($folder)
    Copy-Item -LiteralPath (Join-Path $root 'backend\native\Optimizer.Core\Invoke-RooIndustriesScript.ps1') -Destination $folder
    $script=Join-Path $folder 'action.ps1'
    [IO.File]::WriteAllText($script,"'the action ran'")
    $guardPath=Join-Path $folder 'FullLanguage.Common.ps1'
    if($Guard -ne 'missing'){Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'FullLanguage.Common.ps1') -Destination $guardPath}
    $held=if($Guard -eq 'held open'){[IO.File]::Open($guardPath,'Open','Read','None')}
    $env:ROO_INDUSTRIES_VALUE_COUNT='1';$env:ROO_INDUSTRIES_VALUE_0=$script
    $env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE=if($Constrained){'ConstrainedLanguage'}else{$null}
    $errors=Join-Path $folder 'errors.txt'
    try{$output=@(& {$ErrorActionPreference='Continue';& $shell -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $folder 'Invoke-RooIndustriesScript.ps1') 2>$errors});$code=$LASTEXITCODE}
    finally{if($held){$held.Dispose()};foreach($key in @($saved.Keys)){[Environment]::SetEnvironmentVariable($key,$saved[$key])}}
    $stderr=[IO.File]::ReadAllText($errors)
    $ran=($output -join '').Trim() -ceq 'the action ran';$refused=$stderr.Contains('FULL_LANGUAGE_REQUIRED')
    $label='The wrapper with its guard file '+$Guard+' in '+$(if($Constrained){'Constrained'}else{'Full'})+' Language '+$(if($Constrained){'refuses the action and says why'}else{'runs the action'})
    if($(if($Constrained){$code -ne 0 -and $refused -and -not $output.Count}else{$code -eq 0 -and $ran -and -not $refused})){Write-Output ('PASS '+$label)}
    else{$failures.Add($label+': exit '+$code+', output '+($output -join ' ')+', stderr '+$stderr.Trim());Write-Output ('FAIL '+$label)}
}
$saved=@{}
foreach($name in 'TEMP','TMP','LOCALAPPDATA','APPDATA','ROO_INDUSTRIES_VALUE_COUNT','ROO_INDUSTRIES_VALUE_0','ROO_INDUSTRIES_TEST_LANGUAGE_MODE'){$saved[$name]=[Environment]::GetEnvironmentVariable($name)}
try{
    $exempt=@(Get-Content -LiteralPath (Join-Path $root 'tools\validation\language-guard-exempt.txt')|ForEach-Object {$_.Trim()}|Where-Object {$_})
    $paths=@(Get-ChildItem -LiteralPath (Join-Path $root 'backend\scripts') -Filter '*.ps1' -File|Where-Object {$_.Name -notlike 'Test-*.ps1' -and $_.Name -notin $exempt}|ForEach-Object FullName)+@(Join-Path $root 'LeanClientOptimizer.ps1')
    if($paths.Count -lt 70){throw ('Only '+$paths.Count+' entry scripts were found')}
    $lone=$null
    foreach($path in $paths){
        $name=Split-Path $path -Leaf
        $tree=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$null)
        $arguments=@(Get-Arguments $path)
        $outputs=@($false)
        if(@($tree.ParamBlock.Parameters|Where-Object {$_.Name.VariablePath.UserPath -eq 'OutputPath'}).Count){$outputs+=$true;if(-not $lone){$lone=@{Path=$path;Arguments=$arguments}}}
        foreach($withOutput in $outputs){
            Invoke-Entry $path ($name+$(if($withOutput){' with OutputPath'}else{''})+' in Constrained Language') $arguments $withOutput $true 'FULL_LANGUAGE_REQUIRED'
        }
    }
    $folder=Join-Path $work 'without-guard'
    [void][IO.Directory]::CreateDirectory($folder)
    Copy-Item -LiteralPath $lone.Path -Destination $folder
    foreach($constrained in $true,$false){
        Invoke-Entry (Join-Path $folder (Split-Path $lone.Path -Leaf)) ((Split-Path $lone.Path -Leaf)+' without its guard file in '+$(if($constrained){'Constrained'}else{'Full'})+' Language') $lone.Arguments $true $constrained 'CommandNotFoundException'
    }
    foreach($guard in 'in place','missing','held open'){foreach($constrained in $true,$false){Invoke-Wrapper $guard $constrained}}
}finally{
    foreach($key in @($saved.Keys)){[Environment]::SetEnvironmentVariable($key,$saved[$key])}
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if($failures.Count){throw ('Language guard checks failed: '+($failures -join '; '))}
