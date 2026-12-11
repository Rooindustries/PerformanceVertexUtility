$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-final-stop-proof-'+[guid]::NewGuid().ToString('N'))
$misses=0
function Check([bool]$Condition,[string]$Name){if($Condition){Write-Output ('PASS '+$Name)}else{Write-Output ('FAIL '+$Name);$script:misses++}}
New-Item -ItemType Directory -Path $work|Out-Null
try{
    $exe=Join-Path $work 'FinalStopProof.exe'
    Add-Type -OutputAssembly $exe -OutputType WindowsApplication -ReferencedAssemblies System.Windows.Forms -TypeDefinition 'public static class FinalStopProof{[System.STAThread]public static int Main(){var f=new System.Windows.Forms.Form();f.Text="Roo Industries final stop proof";System.Windows.Forms.Application.Run(f);return 3;}}'
    $out=Join-Path $work 'out'
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tools\validation\LoadTimes\Measure-AppLoadTimes.ps1') -Label proof -OutDir $out -Exe $exe -ColdRuns 1 -Tours 0 -ColdTweaksRuns 0
    Write-Output ('measure exit code '+$LASTEXITCODE)
    $log=[IO.File]::ReadAllText((Join-Path $out 'loadtimes.log'))
    Write-Output $log
    Check ($log -match '(?m)^\S+ ROW cold1 Start: window ') 'the real Measure-AppLoadTimes run opened the planted app window'
    Check (@([regex]::Matches($log,'(?m)^\S+ FATAL ')).Count -eq 1) 'exactly one FATAL line in the run log'
    Check ($log -match '(?m)^\S+ FATAL The app ended with exit code 0x00000003 instead of 0') 'the failed final stop of an app that ended with exit code 3 is logged as FATAL'
    Check ([IO.File]::Exists((Join-Path $out 'measure.done')) -and [IO.File]::Exists((Join-Path $out 'LOADTIMES.md')) -and [IO.File]::Exists((Join-Path $out 'procmon.stop'))) 'the cleanup after the failed final stop still ran'
    Check (@(Get-Process FinalStopProof -ErrorAction SilentlyContinue).Count -eq 0) 'no planted app process remains'
}finally{
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue
}
if($misses){Write-Output ('RESULT failures='+$misses);exit 1}
Write-Output 'RESULT failures=0'
