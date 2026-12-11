param([Parameter(Mandatory)][string]$RequestPath)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'HandoffProofTasks.ps1')
$r=Get-Content -LiteralPath $RequestPath -Raw|ConvertFrom-Json
$bom=[string][char]0xEF+[char]0xBB+[char]0xBF
$lines=[Collections.Generic.List[string]]::new()
$lines.Add((Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')+'   Installation process succeeded.')
$lines.Add((Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')+'   '+$bom+[DateTime]::UtcNow.ToString('o')+' Suspend Paused the governor')
$app=if($r.mode -ceq 'outside'){$r.outsideApp}else{$r.app}
$level=if($r.mode -ceq 'principal'){'Limited'}else{'Highest'}
Register-ProofGovernor $r.taskPath $app $r.policy $level
$lines.Add('                        '+[DateTime]::UtcNow.ToString('o')+' Resume Governor synced for '+$r.policy+': registered=True enabled=False running=False paused=False')
if($r.mode -ceq 'sddl'){
    $task=(New-Object -ComObject Schedule.Service)
    $task.Connect()
    $live=$task.GetFolder($r.taskPath.TrimEnd('\')).GetTask((Get-ProofGovernorName $r.policy))
    $live.SetSecurityDescriptor($live.GetSecurityDescriptor(4)+'(A;;FR;;;AU)',0)
}
Register-ProofTimer $r.taskPath (Join-Path $r.app 'backend\scripts\Start-RooIndustriesTimer.ps1') $r.policy
$lines.Add('                        '+[DateTime]::UtcNow.ToString('o')+' Resume Timer startup: refreshed: timer startup '+(Get-ProofTimerName))
[IO.File]::WriteAllLines($r.log,$lines,[Text.UTF8Encoding]::new($false))
