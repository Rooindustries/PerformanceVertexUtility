$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-governor-recovery-'+[Guid]::NewGuid().ToString('N'))
$probe=$null
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};Write-Output ('PASS '+$Message)}
try {
    [IO.Directory]::CreateDirectory($root)|Out-Null
    $worker=Join-Path $root 'RooIndustriesGovernorRecoveryProbe.exe'
    $build=(& (Join-Path $PSScriptRoot 'Build-NativeProcessGovernor.ps1') -OutputPath $worker -Force)|ConvertFrom-Json
    if($build.status -ne 'built'){throw 'Governor fixture did not build.'}
    $assembly=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($worker))
    $type=$assembly.GetType('RooIndustriesProcessGovernor')
    $flags=[Reflection.BindingFlags]'NonPublic,Static'
    $snapshotMethod=$type.GetMethod('SnapshotProcess',$flags)
    $buildChanges=$type.GetMethod('BuildControlChanges',$flags)
    $apply=$type.GetMethod('ApplyChanges',$flags)
    $restore=$type.GetMethod('RestoreSnapshot',$flags)
    $writeBackup=$type.GetMethod('WriteBackup',$flags)
    $restraint=[RooIndustriesProcessGovernor+GovernorRestraint]::new()
    $restraint.priorityClass='BelowNormal';$restraint.affinityMask=1;$restraint.ioPriority='Low';$restraint.gpuPriority='BelowNormal'
    $unknown=[RooIndustriesProcessGovernor+ProcessSnapshot]::new()
    $changes=$buildChanges.Invoke($null,@($unknown,$restraint))
    Assert ($changes.Count -eq 4 -and @($changes|Where-Object {-not $_['blocked']}).Count -eq 0) 'Unknown originals cannot become executable native governor changes'
    $probe=Start-Process -FilePath $worker -ArgumentList '--probe sleep 0 120' -WindowStyle Hidden -PassThru
    $before=$snapshotMethod.Invoke($null,@($probe.PSObject.BaseObject))
    $priorityBefore=$probe.PriorityClass
    $priority=if($priorityBefore -eq [Diagnostics.ProcessPriorityClass]::BelowNormal){'Normal'}else{'BelowNormal'}
    $affinityBefore=$probe.ProcessorAffinity.ToInt64()
    $affinityTarget=$affinityBefore -band (-$affinityBefore)
    if($affinityTarget -eq $affinityBefore){throw 'The recovery fixture needs two available logical processors for its independent affinity writer.'}
    $changes=[Collections.Generic.List[Collections.Generic.Dictionary[string,object]]]::new()
    foreach($values in @(
        @{control='priorityClass';currentValue=$before.priorityClass;proposedValue=$priority;blocked=$false},
        @{control='ioPriority';currentValue=$before.ioPriority;proposedValue='InjectedUnsupportedPriority';blocked=$false},
        @{control='affinityMask';currentValue=$affinityBefore;proposedValue=$affinityTarget;blocked=$false}
    )){
        $change=[Collections.Generic.Dictionary[string,object]]::new()
        foreach($key in $values.Keys){$change.Add($key,$values[$key])}
        $changes.Add($change)
    }
    $backup=[RooIndustriesProcessGovernor+BackupSnapshot]::FromProcess($before,$probe,$changes,'recovery-fixture','fixture-session')
    $snapshots=[Collections.Generic.List[RooIndustriesProcessGovernor+BackupSnapshot]]::new();$snapshots.Add($backup)
    $path=Join-Path $root 'backup.json'
    $proof=[pscustomobject]@{beforeWrite=$false;afterWrite=$false}
    [Action]$checkpoint={
        $writeBackup.Invoke($null,@($path.PSObject.BaseObject,'recovery-fixture','fixture-session',[datetime]::UtcNow,$snapshots.PSObject.BaseObject))|Out-Null
        $saved=(Get-Content -LiteralPath $path -Raw|ConvertFrom-Json).snapshots[0]
        $probe.Refresh()
        if($saved.appliedControls[0].state -eq 'applyIntent' -and $probe.PriorityClass -eq $priorityBefore){$proof.beforeWrite=$true}
        if($saved.appliedControls[0].state -eq 'applied' -and $probe.PriorityClass.ToString() -eq $priority){$proof.afterWrite=$true}
    }
    $failed=$false
    try {$apply.Invoke($null,@($probe.PSObject.BaseObject,$backup.appliedControls,$checkpoint))}
    catch {if($_.Exception.GetBaseException().Message -notlike '*outside the allow-list*'){throw};$failed=$true}
    Assert ($failed -and $proof.beforeWrite -and $proof.afterWrite) 'A later setter failure retains durable before-write intent and verified earlier changes'
    Assert ($backup.appliedControls[2]['state'] -eq 'pending') 'A never-attempted field remains distinguishable from an applied field'
    $probe.ProcessorAffinity=[IntPtr]::new($affinityTarget)
    $result=$restore.Invoke($null,@($backup,0))
    $probe.Refresh()
    Assert ($probe.PriorityClass -eq $priorityBefore -and $probe.ProcessorAffinity.ToInt64() -eq $affinityTarget) 'Recovery restores an earlier applied field and preserves a foreign change to an unattempted field'

    $probe.ProcessorAffinity=[IntPtr]::new($affinityBefore)
    $before=$snapshotMethod.Invoke($null,@($probe.PSObject.BaseObject))
    $changes=[Collections.Generic.List[Collections.Generic.Dictionary[string,object]]]::new()
    foreach($values in @(
        @{control='affinityMask';currentValue=$affinityBefore;proposedValue=$affinityTarget;blocked=$false},
        @{control='priorityClass';currentValue=$before.priorityClass;proposedValue=$priority;blocked=$false}
    )){
        $change=[Collections.Generic.Dictionary[string,object]]::new()
        foreach($key in $values.Keys){$change.Add($key,$values[$key])}
        $changes.Add($change)
    }
    $backup=[RooIndustriesProcessGovernor+BackupSnapshot]::FromProcess($before,$probe,$changes,'recovery-fixture','fixture-session')
    $snapshots.Clear();$snapshots.Add($backup)
    $held=@{shell=$null;wait=$null}
    [Action]$checkpoint={
        if(-not $held.shell -and $backup.appliedControls[1]['state'] -eq 'applyIntent'){
            $stream=[IO.FileStream]::new($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
            $held.shell=[PowerShell]::Create().AddScript({
                param($Stream,$Id)
                try {
                    [Threading.Thread]::Sleep(1000)
                    [Diagnostics.Process]::GetProcessById($Id).PriorityClass='Idle'
                } finally {$Stream.Dispose()}
            }).AddArgument($stream).AddArgument($probe.Id)
            $held.wait=$held.shell.BeginInvoke()
        }
        $writeBackup.Invoke($null,@($path.PSObject.BaseObject,'recovery-fixture','fixture-session',[datetime]::UtcNow,$snapshots.PSObject.BaseObject))|Out-Null
    }
    $message=''
    try {$apply.Invoke($null,@($probe.PSObject.BaseObject,$backup.appliedControls,$checkpoint))}
    catch {$message=$_.Exception.GetBaseException().Message}
    finally {if($held.shell){try{$null=$held.shell.EndInvoke($held.wait)}finally{$held.shell.Dispose()}}}
    $probe.Refresh()
    $saved=(Get-Content -LiteralPath $path -Raw|ConvertFrom-Json).snapshots[0].appliedControls
    Assert ($held.shell -and $probe.PriorityClass -eq 'Idle' -and $message -ceq 'The reviewed original priorityClass changed or could not be read.') "A value another program sets while the governor's save waits is kept and named: priority=$($probe.PriorityClass) message=$message"
    Assert ($saved[0].state -eq 'applied' -and $saved[1].state -eq 'pending') 'The refused change is saved as never written and the earlier one as applied'
    $result=$restore.Invoke($null,@($backup,0))
    $probe.Refresh()
    Assert ($probe.PriorityClass -eq 'Idle' -and $probe.ProcessorAffinity.ToInt64() -eq $affinityBefore) 'Undo puts back the earlier change and leaves the refused one alone'

    $before=$snapshotMethod.Invoke($null,@($probe.PSObject.BaseObject))
    $changes=[Collections.Generic.List[Collections.Generic.Dictionary[string,object]]]::new()
    foreach($values in @(
        @{control='priorityClass';currentValue=$before.priorityClass;proposedValue=$priority;blocked=$false},
        @{control='affinityMask';currentValue=$affinityBefore;proposedValue=$affinityTarget;blocked=$false}
    )){
        $change=[Collections.Generic.Dictionary[string,object]]::new()
        foreach($key in $values.Keys){$change.Add($key,$values[$key])}
        $changes.Add($change)
    }
    $backup=[RooIndustriesProcessGovernor+BackupSnapshot]::FromProcess($before,$probe,$changes,'recovery-fixture','fixture-session')
    $snapshots.Clear();$snapshots.Add($backup)
    $held=@{stream=$null;outside=$false}
    [Action]$checkpoint={
        $writeBackup.Invoke($null,@($path.PSObject.BaseObject,'recovery-fixture','fixture-session',[datetime]::UtcNow,$snapshots.PSObject.BaseObject))|Out-Null
        if($backup.appliedControls[1]['state'] -eq 'applyIntent'){
            $held.stream=[IO.FileStream]::new($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
        } elseif($backup.appliedControls[0]['state'] -eq 'applied'){
            $outside=[Diagnostics.Process]::GetProcessById($probe.Id)
            try {$outside.ProcessorAffinity=[IntPtr]::new($affinityTarget);$held.outside=$true} finally {$outside.Dispose()}
        }
    }
    $message=''
    try {$apply.Invoke($null,@($probe.PSObject.BaseObject,$backup.appliedControls,$checkpoint))}
    catch {$message=$_.Exception.GetBaseException().Message}
    finally {if($held.stream){$held.stream.Dispose()}}
    $probe.Refresh()
    Assert ($held.outside -and $probe.PriorityClass.ToString() -eq $priority) 'Another program sets the proposed affinity right after the priority is written'
    $result=((& $worker --restore $path) -join [Environment]::NewLine)|ConvertFrom-Json
    $probe.Refresh()
    Assert ($result.status -eq 'completed' -and $probe.PriorityClass -eq $before.priorityClass -and $probe.ProcessorAffinity.ToInt64() -eq $affinityTarget) "Undo from the saved backup puts the priority back and keeps the other program's affinity: status=$($result.status) priority=$($probe.PriorityClass) affinity=$($probe.ProcessorAffinity) expected=$affinityTarget original=$affinityBefore"
    Assert ($message -ceq 'The reviewed original affinityMask changed or could not be read.') "The refused affinity is named: $message"
} finally {
    if($probe){if(-not $probe.HasExited){$probe.Kill()};if(-not $probe.WaitForExit(10000)){throw 'Governor fixture did not exit.'};$probe.Dispose()}
    if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}
}
Assert (-not(Test-Path -LiteralPath $root)) 'Native governor recovery validation leaves no process, backup or temporary binary'
