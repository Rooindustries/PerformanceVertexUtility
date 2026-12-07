function Test-ScenarioPinnedHashCache {
    $path=Copy-Probe
    $stream=[IO.File]::Open($path,'Open','ReadWrite')
    try {$stream.SetLength($stream.Length+1500MB)} finally {$stream.Dispose()}
    $hash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    $rule=New-Rule $path @{cpuPriority='AboveNormal'} 'Pinned executable'
    $rule.executableHash=$hash
    Use-Rule $rule|Out-Null
    $worker=Get-WorkerProcess
    if($null -eq $worker){throw 'The pinned-cache fixture governor is not running'}
    $null=$worker.Handle
    $workerId=$worker.Id
    $times=@()
    $marks=@()
    for($index=0;$index -lt 3;$index++){
        $mark=[ordered]@{index=$index}
        $mark.suspend=[DateTime]::UtcNow.ToString('o')
        [RooIndustriesGovernorScenarioOracle]::Suspend($worker.Handle)
        try {
            $probe=Start-Probe $path
            $mark.pid=$probe.Id
            $baseline=Read-Controls $probe
            Assert ($baseline.cpuPriority -ceq 'Normal' -and $baseline.ioPriority -eq 2 -and $baseline.memoryPriority -eq 5) ('Pinned fixture '+$index+' confirms its exact normal baseline before governor enforcement')
            $clock=[Diagnostics.Stopwatch]::StartNew()
            $mark.clock=[DateTime]::UtcNow.ToString('o')
        } finally {[RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle);$mark.resume=[DateTime]::UtcNow.ToString('o')}
        $null=Wait-Field $probe 'cpuPriority' 'AboveNormal' 20 20
        $times+=[Math]::Round($clock.Elapsed.TotalSeconds,2)
        $mark.seen=[DateTime]::UtcNow.ToString('o')
        $marks+=$mark
        Start-Sleep -Seconds 2
    }
    Start-Sleep -Seconds 4
    $beat=Get-Heartbeat
    Note 'captureMarks' $marks
    Note 'captureDiagnostics' $beat.diagnostics
    $reader=[IO.StreamReader]::new([IO.FileStream]::new((Join-Path $script:policyRoot 'trace.log'),'Open','Read','ReadWrite,Delete'))
    try {$text=$reader.ReadToEnd()} finally {$reader.Dispose()}
    Note 'captureTrace' ([string[]]@($text -split "`n"|Where-Object {$_}))
    Assert ((Get-WorkerProcess).Id -eq $workerId) 'The same governor keeps its pinned hash cache through all fixture starts'
    Note 'secondsToApplyPinnedExecutable' $times
    Assert ($times[1] -lt 0.8 -and $times[2] -lt 0.8) 'A pinned 1.5 GB executable is hashed once, so later starts get their rules quickly'
}
