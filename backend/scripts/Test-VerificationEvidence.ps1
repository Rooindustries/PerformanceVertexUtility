$ErrorActionPreference='Stop'
$repoRoot=Resolve-Path (Join-Path $PSScriptRoot '..\..')
$PythonPath=$env:ROO_INDUSTRIES_PYTHON_EXE
if(-not $PythonPath){
    foreach($name in @('python3','python.exe','python')){
        $command=Get-Command $name -ErrorAction SilentlyContinue
        if($command -and $command.Source -and $command.Source -notmatch 'Microsoft\\WindowsApps'){$PythonPath=$command.Source;break}
    }
}
if(-not $PythonPath){throw 'Set ROO_INDUSTRIES_PYTHON_EXE to the validation Python interpreter.'}
$out=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-verification-evidence-'+[Guid]::NewGuid().ToString('N'))
try{
    $lines=@(& $PythonPath -I (Join-Path $repoRoot 'tools\validation\Release\Test-VerificationEvidence.py') --pwsh (Get-Process -Id $PID).Path --out $out)
    $code=$LASTEXITCODE
    $lines
    if($code -ne 0){
        foreach($line in $lines){if($line -match '^FAIL ([^:]+):'){"--- $($Matches[1]) runner output";Get-Content -LiteralPath (Join-Path $out ($Matches[1]+'.txt')) -ErrorAction SilentlyContinue}}
        throw "Verification evidence checks failed with exit code $code."
    }
} finally {
    Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue
}
