function New-SetupFixture {
    Save-Rule (New-Rule (Copy-Probe) @{cpuPriority='AboveNormal'})|Out-Null
    Core 'policy-pause' @{paused=$false}|Out-Null
    $root=[IO.Path]::GetFullPath($script:policyRoot)
    $sid=(Get-RooIndustriesOperationOwner).userSid
    $hash=[Security.Cryptography.SHA256]::Create()
    try {$suffix=([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($sid+'|'+$root.ToUpperInvariant())))).Replace('-','').Substring(0,20)}
    finally {$hash.Dispose()}
    $app=Join-Path $script:scenarioRoot 'app'
    $task='RooIndustriesOptimizationSuite.ProcessRules.'+$suffix
    $action=New-ScheduledTaskAction -Execute (Join-Path $app 'backend\bin\optimizer\Optimizer.Host.exe') -Argument ('policy-run "'+(Join-Path $root 'worker-request.json')+'"')
    $principal=New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $task -Action $action -Trigger (New-ScheduledTaskTrigger -Once -At ([DateTime]::Now.AddYears(2))) -Principal $principal -Description ('Roo Industries process rules | '+$sid+' | '+$root)|Out-Null
    $script:tasks.Add($task)
    $alone=Join-Path $app 'setup'
    [IO.Directory]::CreateDirectory($alone)|Out-Null
    Copy-Item -LiteralPath (Join-Path $scriptsRoot 'Invoke-GovernorSetup.ps1') -Destination $alone
    return [pscustomobject]@{app=$app;task=$task;setup=(Join-Path $alone 'Invoke-GovernorSetup.ps1');settings=(Join-Path $root 'governor.json')}
}

function Invoke-HeldSetup($Fixture,[string]$HoldOn,[scriptblock]$WhileHeld){
    $setup="'"+$Fixture.setup.Replace("'","''")+"'"
    $text='$null=Set-PSBreakpoint -Script '+$setup+' -Variable reader -Mode Write -Action {[Console]::Out.WriteLine(''HELD ''+$Path);$null=[Console]::In.ReadLine()}'+"`n"+
        '$null=Set-PSBreakpoint -Script '+$setup+' -Variable hasRules -Mode Write -Action {[Console]::Out.WriteLine(''READ paused=''+$paused)}'+"`n"+
        '& '+$setup+' -Action Suspend -AppRoot '''+$Fixture.app.Replace("'","''")+"'`nexit `$LASTEXITCODE"
    $start=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'),('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($text))))
    $start.UseShellExecute=$false;$start.RedirectStandardInput=$true;$start.RedirectStandardOutput=$true
    $child=[Diagnostics.Process]::Start($start)
    $script:probes.Add($child)
    $run=[pscustomobject]@{held=@();read=$null;whileHeld=$null;exit=$null;output=@()}
    while($true){
        $reading=$child.StandardOutput.ReadLineAsync()
        if(-not $reading.Wait(120000)){$run.output+='no answer within 120 seconds';break}
        if($null -eq $reading.Result){break}
        $line=[string]$reading.Result
        $run.output+=$line
        if($line.StartsWith('READ ')){$run.read=$line.Substring(5)}
        if(-not $line.StartsWith('HELD ')){continue}
        $path=$line.Substring(5)
        $run.held+=$path
        if($HoldOn -and $path -and $null -eq $run.whileHeld -and (Test-SameText (Split-Path $path -Leaf) $HoldOn)){$run.whileHeld=[string](& $WhileHeld)}
        $child.StandardInput.WriteLine()
    }
    if($child.WaitForExit(60000)){$run.exit=$child.ExitCode}
    Note 'setup' ([ordered]@{held=$run.held;read=$run.read;whileHeld=$run.whileHeld;exit=$run.exit;output=@($run.output|Select-Object -Last 4)})
    return $run
}

function Test-ScenarioSetupTaskReadDuringRemove {
    $fixture=New-SetupFixture
    $run=Invoke-HeldSetup $fixture $fixture.task {
        try {$removed=Worker 'Remove'} catch {return $_.Exception.Message}
        $listed=$null -ne (Get-ScheduledTask -TaskName $fixture.task -ErrorAction SilentlyContinue)
        $stored=Test-Path -LiteralPath (Join-Path ([Environment]::SystemDirectory) ('Tasks\'+$fixture.task))
        if($removed.registered -or $listed -or $stored){'registered='+$removed.registered+' listed='+$listed+' stored='+$stored}else{''}
    }
    Assert ($null -ne $run.whileHeld) 'Setup holds the governor task definition open while the app removes the governor'
    Assert ($run.whileHeld -eq '') ('Removing the governor while setup reads its task definition unregisters the task and deletes its stored definition: '+$run.whileHeld)
    Assert ($run.exit -eq 4) 'Setup without a setup folder leaves the governor tasks alone after reading them'
}

function Test-ScenarioSetupSettingsReadDuringPause {
    $fixture=New-SetupFixture
    $run=Invoke-HeldSetup $fixture 'governor.json' {try {Worker 'Pause'|Out-Null;''} catch {$_.Exception.Message}}
    Assert ($null -ne $run.whileHeld) 'Setup holds governor.json open while the app pauses the governor'
    Assert ($run.whileHeld -eq '' -and (Core 'policy-summary').paused) ('Pausing the governor while setup reads governor.json saves the pause: '+$run.whileHeld)
    Assert ($run.read -eq 'paused=False' -and $run.exit -eq 4) 'Setup reads the value saved before the pause'
}

function Test-ScenarioSetupReadDuringHeldPause {
    $fixture=New-SetupFixture
    $release=Join-Path $script:scenarioRoot 'pause.release'
    $output=Join-Path $script:scenarioRoot 'pause.out'
    $command=('& ''{0}'' -Action Pause -PolicyRoot ''{1}'' -DotNetPath ''{2}'' -HostDirectory ''{3}'' -ConfirmApply *> ''{4}''' -f (Join-Path $scriptsRoot 'Invoke-ProcessPolicyWorker.ps1'),$script:policyRoot,$DotNetPath,$hostDirectory,$output)
    $env:ROO_INDUSTRIES_TEST_PUBLISH_HOLD=$fixture.settings;$env:ROO_INDUSTRIES_TEST_PUBLISH_RELEASE=$release
    try {$pause=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))) -WindowStyle Hidden -PassThru}
    finally {Remove-Item -LiteralPath Env:\ROO_INDUSTRIES_TEST_PUBLISH_HOLD,Env:\ROO_INDUSTRIES_TEST_PUBLISH_RELEASE}
    $script:probes.Add($pause)
    $pending={@(Get-ChildItem -LiteralPath $script:policyRoot -Filter '*.tmp' -File).Count -gt 0}
    Assert ($null -ne (Wait-Until $pending 60)) 'The app''s pause is held after writing the new governor.json and before publishing it'
    $run=Invoke-HeldSetup $fixture 'governor.json' {
        if(-not (& $pending)){return 'the pause published before setup opened governor.json'}
        [IO.File]::WriteAllText($release,'')
        if(-not $pause.WaitForExit(60000)){return 'the pause did not finish'}
        $result=if(Test-Path -LiteralPath $output){(Get-Content -LiteralPath $output -Raw)|ConvertFrom-Json}else{$null}
        if($result.status -eq 'completed' -and (Core 'policy-summary').paused){''}else{'pause='+$result.status+' '+(@($result.errors|ForEach-Object {$_.message}) -join '; ')}
    }
    if(-not $pause.HasExited){[IO.File]::WriteAllText($release,'');$null=$pause.WaitForExit(60000)}
    Assert ($null -ne $run.whileHeld) 'Setup holds governor.json open, opened before the held pause published, while the pause publishes'
    Assert ($run.whileHeld -eq '') ('The held pause publishes while setup reads governor.json: '+$run.whileHeld)
    Assert ($run.read -eq 'paused=False' -and $run.exit -eq 4) 'Setup reads the value it opened before the publish'
}
