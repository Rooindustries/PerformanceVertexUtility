param([Parameter(Mandatory)][string]$RequestPath)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'HandoffProofTasks.ps1')
. (Join-Path $PSScriptRoot 'ProofGovernor.ps1')
$r=Get-Content -LiteralPath $RequestPath -Raw|ConvertFrom-Json
$bom=[string][char]0xEF+[char]0xBB+[char]0xBF
$lines=[Collections.Generic.List[string]]::new()
$lines.Add((Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')+'   Installation process succeeded.')
$lines.Add((Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')+'   '+$bom+[DateTime]::UtcNow.ToString('o')+' Suspend Paused the governor')
Stop-ProofGovernors $r.app
if($r.mode -cne 'restart'){Register-ProofGovernor $r.taskPath $r.app $r.policy}
$hostExe=Join-Path $r.app 'backend\bin\optimizer\Optimizer.Host.exe'
switch -CaseSensitive ($r.mode){
    'restart'{Start-ProofGovernor $r.taskPath $r.policy}
    'sync'{Start-ProofGovernor $r.taskPath $r.policy}
    'cmdline'{Start-ProofProcess $hostExe ('"'+$hostExe+'" policy-run "'+(Join-Path $r.policy 'other-request.json')+'"')}
    'image'{Start-ProofProcess (Join-Path $r.app 'backend\Optimizer.Host.exe') ('"'+$hostExe+'" policy-run "'+(Join-Path $r.policy 'worker-request.json')+'"')}
}
Start-Sleep -Milliseconds 1500
$lines.Add('                        '+[DateTime]::UtcNow.ToString('o')+' Resume Governor synced for '+$r.policy+': registered=True enabled=True running=True paused=False')
if($r.mode -cne 'restart'){
    Register-ProofTimer $r.taskPath (Join-Path $r.app 'backend\scripts\Start-RooIndustriesTimer.ps1') $r.policy
    $lines.Add('                        '+[DateTime]::UtcNow.ToString('o')+' Resume Timer startup: refreshed: timer startup '+(Get-ProofTimerName))
}
[IO.File]::WriteAllLines($r.log,$lines,[Text.UTF8Encoding]::new($false))
