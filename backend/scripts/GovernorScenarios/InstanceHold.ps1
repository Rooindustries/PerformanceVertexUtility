function Invoke-InstanceExitTimeWrite([Diagnostics.Process]$Probe,[long]$Created,[string]$Label){
    $adapter=@'
[DllImport("kernel32.dll", SetLastError = true, EntryPoint = "GetProcessTimes")]
    static extern bool ReadTimes(IntPtr p, out long c, out long e, out long k, out long u);
    public static bool GetProcessTimes(IntPtr p, out long c, out long e, out long k, out long u)
    {
        bool read = ReadTimes(p, out c, out e, out k, out u);
        e = 1;
        return read;
    }
'@
    $body=@'
$text=[IO.File]::ReadAllText((Join-Path $scriptsRoot 'ProcessProfile.Common.ps1'))
$start=$text.IndexOf('using System;',$text.IndexOf('function Ensure-RooIndustriesNativeProcessControl'))
$source=$text.Substring($start,$text.IndexOf('"@',$start)-$start)
$pattern='\[DllImport\("kernel32.dll", SetLastError = true\)\]\s*public static extern bool GetProcessTimes\([^)]*\);'
$patched=[regex]::Replace($source,$pattern,$adapter)
if($patched -eq $source){throw 'The exit-time adapter found no GetProcessTimes declaration.'}
Add-Type -TypeDefinition $patched
. (Join-Path $scriptsRoot 'ProcessProfile.Common.ps1')
$live=Get-Process -Id $processId
$real=${function:Set-RooIndustriesProcessMemoryPriority}
function Set-RooIndustriesProcessMemoryPriority {[IO.File]::WriteAllText($atSetter,'');Wait-Signal $go 60;& $real @args}
$change=[pscustomobject]@{control='memoryPriority';proposedValue=3}
$refused=$null
$lock=Enter-RooIndustriesProcessInstanceLock $processId ([Diagnostics.Stopwatch]::new()) ([long]$created)
try {Invoke-RooIndustriesProcessControlChange $live $change $lock} catch {$refused=$_.Exception.Message}
finally {Exit-RooIndustriesProcessInstanceLock $lock}
[IO.File]::WriteAllText($resultPath,(@{outcome=$change.outcome;refused=$refused}|ConvertTo-Json))
'@
    $atSetter=Join-Path $script:scenarioRoot ($Label+'-setter')
    $go=Join-Path $script:scenarioRoot ($Label+'-go')
    $child=Start-ClaimsChild $body @{adapter=$adapter;processId=$Probe.Id;created=$Created;atSetter=$atSetter;go=$go}
    $null=Wait-Until {(Test-Path -LiteralPath $atSetter) -or $child.process.HasExited} 60 5
    $setter=Test-Path -LiteralPath $atSetter
    $mutex=[Threading.Mutex]::new($false,(Get-InstanceLockName $Probe))
    try {$busy=$setter -and -not (Test-MutexFree $mutex)} finally {$mutex.Dispose()}
    [IO.File]::WriteAllText($go,'open')
    $result=Wait-ClaimsChild $child 120
    $shown=[ordered]@{setter=$setter;busy=$busy;outcome=$result.outcome;refused=$result.refused}
    Note $Label $shown
    return [pscustomobject]$shown
}

function Test-ScenarioInstanceLockExitTimeOutput {
    $probe=Start-Probe (Copy-Probe 'InstanceExitTime.exe')
    $created=[RooIndustriesGovernorScenarioOracle]::Created($probe.Handle)
    $with=Invoke-InstanceExitTimeWrite $probe $created 'exitTimeWithStart'
    $written=$with.setter -and $with.busy -and $with.outcome -eq 'applied'
    Assert ($written -and (Read-Field $probe 'memoryPriority') -eq 3) ('A live process whose exit time reads nonzero'+
        ' is still written, with its lock held at the Windows setter')
    Set-Field $probe 'memoryPriority' 5
    $without=Invoke-InstanceExitTimeWrite $probe 0 'exitTimeWithoutStart'
    $unverified='The start time of this process was not verified, so it was skipped.'
    $refused=-not $without.setter -and $without.refused -eq $unverified
    Assert ($refused -and (Read-Field $probe 'memoryPriority') -eq 5) ('Without a verified start time the shared write'+
        ' refuses before it reads or writes, so nothing is written without the lock')
}

function Test-ScenarioInstanceLockUnverifiedPolicy {
    $base=New-ClaimsLockRepo
    $common=Join-Path $base.scripts 'ProcessPolicy.Common.ps1'
    $text=[IO.File]::ReadAllText($common)
    $read='try { $startTimeUtc = $live.StartTime.ToUniversalTime().ToString(''o'') } catch { $startTimeUtc = $null }'
    Assert ($text.Contains($read)) 'The fixture finds the inventory''s start-time read'
    [IO.File]::WriteAllText($common,$text.Replace($read,'$startTimeUtc = $null'),[Text.UTF8Encoding]::new($false))
    $name='InstanceUnverified.exe'
    $path=Copy-Probe $name
    $marker='instance-unverified-marker'
    $probe=Start-Probe $path ('3600 '+$marker)
    $arguments='-ProfilePath $profilePath -StateRoot $stateRoot -MaxDurationSeconds 2 -PollIntervalSeconds 1'
    $arguments+=' -ConfirmApply -IncludeCommandLine'
    $values=@{profilePath=(New-ClaimsPolicyProfile $name $path $marker);stateRoot=$base.state}
    $session=Start-ClaimsHooked $base.scripts 'Start-ProcessPolicySession.ps1' $arguments $values '' ''
    $result=Wait-ClaimsChild $session 120
    $reasons=@($result.skippedItems|ForEach-Object {[string]$_.reason})
    $changed=@($result.changedItems).Count
    $cpu=Read-Field $probe 'cpuPriority'
    Note 'unverifiedPolicy' ([ordered]@{restorable=$result.restorable;changed=$changed;reasons=$reasons;cpu=$cpu})
    $unverified='The start time of this process was not verified, so it was skipped.'
    $skipped=$reasons -contains $unverified -and $changed -eq 0 -and $result.restorable -ne $true
    Assert ($skipped -and $cpu -eq 'Normal') ('A policy preview without a verified start time is skipped'+
        ' before any original is read, and the process is left alone')
}

function Test-ScenarioInstanceLockKeepsProcessId {
    $body=@'
. (Join-Path $scriptsRoot 'ProcessProfile.Common.ps1')
$live=Get-Process -Id $processId
$lock=Enter-RooIndustriesProcessInstanceLock $processId ([Diagnostics.Stopwatch]::new()) $created
[IO.File]::WriteAllText($heldPath,[string]$lock.outcome)
Wait-Signal $endedPath 60
$change=[pscustomobject]@{control='priorityClass';proposedValue='BelowNormal'}
$refused=$null
try {Invoke-RooIndustriesProcessControlChange $live $change $lock} catch {$refused=$_.Exception.Message}
Exit-RooIndustriesProcessInstanceLock $lock
[IO.File]::WriteAllText($resultPath,(@{outcome=[string]$lock.outcome;refused=$refused}|ConvertTo-Json))
'@
    $probe=Start-Probe (Copy-Probe 'InstanceKeepsId.exe')
    $processId=$probe.Id
    $created=[RooIndustriesGovernorScenarioOracle]::Created($probe.Handle)
    $held=Join-Path $script:scenarioRoot 'keeps-id-held'
    $ended=Join-Path $script:scenarioRoot 'keeps-id-ended'
    $child=Start-ClaimsChild $body @{processId=$processId;created=$created;heldPath=$held;endedPath=$ended}
    $arrived=Wait-Until {Test-Path -LiteralPath $held} 60 5
    Assert ($null -ne $arrived) 'The lock entry took the lock of the verified instance'
    $probe.Kill()
    $probe.WaitForExit()
    $null=$script:probes.Remove($probe)
    $probe.Dispose()
    $during=[RooIndustriesGovernorScenarioOracle]::Holder($processId)
    [IO.File]::WriteAllText($ended,'open')
    $result=Wait-ClaimsChild $child 120
    $after=[RooIndustriesGovernorScenarioOracle]::Holder($processId)
    $shown=[ordered]@{created=$created;during=$during;after=$after;outcome=$result.outcome;refused=$result.refused}
    Note 'keepsProcessId' $shown
    Assert ($during -eq $created) ('While the lock is held, the ended instance still owns its process id,'+
        ' so no other process can take it')
    Assert ($result.refused -eq 'This process has ended.') ('A write to that process id under the held lock'+
        ' is refused because the instance ended')
    Assert ($after -ne $created) 'Once the lock is released, the process id is free'
}

function Test-ScenarioInstanceLockClosedDuringRestore {
    Initialize-ClaimsRedirect
    $base=New-ClaimsLockRepo
    foreach($feature in 'Background priorities','Game priority'){
        $game=$feature -eq 'Game priority'
        $name=if($game){'ClosedDuringStop.exe'}else{'ClosedDuringRestore.exe'}
        $probe=Start-Probe (Copy-Probe $name)
        if($game){
            $session=Invoke-ClaimsGame $base $name
            $changed=$session.restorable -eq $true -and (Read-Field $probe 'cpuPriority') -eq 'AboveNormal'
        } else {
            $applied=Wait-ClaimsChild (Start-ClaimsBackground $base $name) 120
            $changed=(Read-Field $probe 'cpuPriority') -eq 'BelowNormal'
        }
        Assert $changed ($feature+' changed the CPU priority')
        $waiting=Join-Path $script:scenarioRoot ($name+'-waiting')
        $mutex=[Threading.Mutex]::new($false,(Get-InstanceLockName $probe))
        $owned=$false
        try {
            $owned=$mutex.WaitOne(10000)
            Assert $owned 'The test holds the app''s lock'
            if($game){$restore=Start-ClaimsStop $base $session $waiting}
            else {
                $values=@{backupPath=[string]$applied.backup.location}
                $arguments='-BackupPath $backupPath -ConfirmApply'
                $script='Restore-ProcessProfileBackup.ps1'
                $restore=Start-ClaimsHooked $base.scripts $script $arguments $values $waiting ''
            }
            $arrived=Wait-Until {Test-Path -LiteralPath $waiting} 60 5
            Assert ($null -ne $arrived) ($feature+' Restore waits for the app''s lock')
            $probe.Kill()
            $probe.WaitForExit()
            $mutex.ReleaseMutex()
            $owned=$false
        } finally {
            if($owned){$mutex.ReleaseMutex()}
            $mutex.Dispose()
        }
        $result=Wait-ClaimsChild $restore 120
        $closed=@(if($game){$result.skippedItems|Where-Object {$_.outcome -eq 'alreadyClosed'}}
            else {$result.result.alreadyClosedItems})
        Note ($name+' restore') $result
        Assert ($closed.Count -eq 1) ('Closing the app while '+$feature+' Restore waits for its lock'+
            ' reports the app as already closed')
    }
}
