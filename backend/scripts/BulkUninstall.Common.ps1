. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallCleanup.Common.ps1')
. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallOutcome.Common.ps1')
. (Join-Path $PSScriptRoot 'AppxInventory.Common.ps1')

function Assert-RooIndustriesBulkIdentity {
    param($Identity,[string]$FixtureRoot='',[string]$FixtureUninstallKey='')
    if ($null -eq $Identity) {throw 'App identity is incomplete. Refresh inventory before preview.'}
    $owner=Get-RooIndustriesOperationOwner
    switch ([string]$Identity.kind) {
        'registry' {
            $parent='Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall'
            if ($FixtureUninstallKey -and $Identity.hive -eq 'CurrentUser') {
                $parent='(?:'+$parent+'|'+[regex]::Escape((Assert-RooIndustriesFixtureKey $FixtureUninstallKey))+')'
            }
            if ($Identity.hive -notin @('LocalMachine','CurrentUser') -or $Identity.view -notin @('Registry32','Registry64') -or
                [string]$Identity.keyPath -notmatch ('^'+$parent+'\\[^\\]+$')) {throw 'Invalid registry uninstall identity.'}
            if ($Identity.hive -eq 'CurrentUser' -and $Identity.userSid -cne $owner.userSid) {throw 'Selected registry app belongs to another Windows user.'}
        }
        'appx' {
            if ($Identity.scope -notin @('current-user','registered-user') -or $Identity.userSid -notmatch '^S-1-\d+(?:-\d+)+$' -or
                $Identity.packageFullName -notmatch '^[^_]+_[^_]+_[^_]+_[^_]*_[^_]+$') {throw 'Invalid Appx user/package identity.'}
            if($Identity.scope -eq 'current-user' -and $Identity.userSid -cne $owner.userSid){throw 'The current-user package identity belongs to another Windows account.'}
            if($Identity.scope -eq 'registered-user' -and -not ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Removing another account''s Appx registration requires an administrator token.'}
        }
        'fixture' {
            if (-not $FixtureRoot -or -not (Test-RooIndustriesCleanupPathWithin ([string]$Identity.presencePath) $FixtureRoot) -or
                [IO.Path]::GetFullPath([string]$Identity.presencePath) -ieq $FixtureRoot) {throw 'Fixture identity is outside its declared fixture root.'}
        }
        default {throw 'No exact removal adapter is available for this app identity.'}
    }
}

function Test-RooIndustriesBulkAppPresent {
    param($Identity,[string]$FixtureRoot='',[string]$FixtureUninstallKey='')
    Assert-RooIndustriesBulkIdentity $Identity $FixtureRoot $FixtureUninstallKey
    if ($Identity.kind -eq 'fixture') {return [IO.File]::Exists([string]$Identity.presencePath)}
    if ($Identity.kind -eq 'appx') {
        return $null -ne (Get-RooIndustriesExactAppxPackage $Identity)
    }
    $hive=[Microsoft.Win32.RegistryHive]([string]$Identity.hive)
    $view=[Microsoft.Win32.RegistryView]([string]$Identity.view)
    $base=[Microsoft.Win32.RegistryKey]::OpenBaseKey($hive,$view); $key=$null
    try {$key=$base.OpenSubKey([string]$Identity.keyPath,$false); return $null -ne $key}
    finally {if($null -ne $key){$key.Dispose()};$base.Dispose()}
}

function Get-RooIndustriesBulkExecutableHash {
    param([string]$Path)
    if (-not [IO.Path]::IsPathRooted($Path) -or -not [IO.File]::Exists($Path)) {throw 'Removal executable must be an existing absolute file path.'}
    if (Test-RooIndustriesCleanupReparsePath $Path) {throw 'Removal executable cannot be reached through a reparse path.'}
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-RooIndustriesBulkRegistrationState {
    param($Identity,[string]$FixtureRoot='',[string]$FixtureUninstallKey='')
    Assert-RooIndustriesBulkIdentity $Identity $FixtureRoot $FixtureUninstallKey
    if($Identity.kind -eq 'fixture'){return [pscustomobject]@{fingerprint=(Get-FileHash -LiteralPath $Identity.presencePath -Algorithm SHA256).Hash.ToLowerInvariant();displayValues=$null}}
    $values=[ordered]@{identity=$Identity}
    $displayValues=@{}
    if($Identity.kind -eq 'appx'){
        $package=Get-RooIndustriesExactAppxPackage $Identity
        if($null -eq $package){throw 'The exact Appx user registration disappeared during review.'}
        $values.packageFacts=Get-RooIndustriesAppxFacts $package
        $displayValues=$values.packageFacts
    }
    if($Identity.kind -eq 'registry') {
        $base=[Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]([string]$Identity.hive),[Microsoft.Win32.RegistryView]([string]$Identity.view));$key=$null
        try {
            $key=$base.OpenSubKey([string]$Identity.keyPath,$false)
            if($null -eq $key){throw 'App registration disappeared during review.'}
            foreach($name in @('DisplayName','DisplayVersion','Publisher','InstallLocation','UninstallString','QuietUninstallString','WindowsInstaller')) {
                $values[$name]=$key.GetValue($name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                $displayValues[$name]=$values[$name]
                if($null -ne $values[$name] -and $key.GetValueKind($name) -eq [Microsoft.Win32.RegistryValueKind]::ExpandString){$displayValues[$name]=[Environment]::ExpandEnvironmentVariables([string]$values[$name])}
            }
        } finally {if($null -ne $key){$key.Dispose()};$base.Dispose()}
    }
    $sha=[Security.Cryptography.SHA256]::Create()
    try {return [pscustomobject]@{fingerprint=([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($values|ConvertTo-Json -Depth 12 -Compress))))).Replace('-','').ToLowerInvariant();displayValues=$displayValues}}
    finally {$sha.Dispose()}
}

function Get-RooIndustriesBulkRegistrationFingerprint {
    param($Identity,[string]$FixtureRoot='',[string]$FixtureUninstallKey='')
    return (Get-RooIndustriesBulkRegistrationState $Identity $FixtureRoot $FixtureUninstallKey).fingerprint
}

function Assert-RooIndustriesBulkInventoryBinding {
    param($App,$Registration)
    if($App.sourceIdentity.kind -eq 'appx'){
        $facts=$Registration.displayValues
        if($facts.nonRemovable -or $facts.isFramework -or $facts.isResource){throw 'Windows protects this package or identifies it as a shared dependency.'}
        if($null -ne $App.PSObject.Properties['packageFacts'] -and ($App.packageFacts|ConvertTo-Json -Depth 8 -Compress) -cne ($facts|ConvertTo-Json -Depth 8 -Compress)){throw 'Appx dependency or protection information changed after inventory. Refresh before removal.'}
        return
    }
    if($App.sourceIdentity.kind -ne 'registry'){return}
    $mapping=@{displayName='DisplayName';version='DisplayVersion';publisher='Publisher';installLocation='InstallLocation';uninstallString='UninstallString';quietUninstallString='QuietUninstallString'}
    foreach($name in $mapping.Keys) {
        if([string](Get-RooIndustriesUninstallPropertyValue $App $name '') -cne [string]$Registration.displayValues[$mapping[$name]]) {
            throw 'Inventory differs from the current app registration. Refresh inventory before reviewing a removal command.'
        }
    }
    $productCode=[guid]::Empty
    $msi=($Registration.displayValues.WindowsInstaller -eq 1 -and [guid]::TryParseExact([string]$App.packageId,'B',[ref]$productCode))
    if(($App.sourceType -eq 'msi') -ne $msi){throw 'Installer identity changed after inventory capture.'}
}

function Get-RooIndustriesBulkArguments {
    param($Entry)
    if($Entry.argumentMode -eq 'raw'){return [string]$Entry.rawArguments}
    return Join-RooIndustriesWindowsArguments ([string[]]@($Entry.arguments))
}

function Get-RooIndustriesBulkCommandLine {
    param($Entry)
    return Get-RooIndustriesUninstallCommandLine ([string]$Entry.executable) (Get-RooIndustriesBulkArguments $Entry)
}

function Get-RooIndustriesBulkScript {
    param($Entry)
    if($Entry.identity.kind -ne 'appx'){return $null}
    $arguments=[string[]]@($Entry.arguments)
    $index=[Array]::IndexOf($arguments,'-File')
    if($index -lt 0 -or $index+1 -ge $arguments.Count -or -not [string](Get-RooIndustriesUninstallPropertyValue $Entry 'scriptSha256' '')){throw 'This removal list was reviewed by an earlier version of the app. Choose the apps again to review it with this version.'}
    return $arguments[$index+1]
}

function Get-RooIndustriesBulkClaimPath {
    param($Entry,[string]$FixtureRoot='')
    $root=if($FixtureRoot){Join-Path $FixtureRoot '.removal-claims'}else{Join-Path (Get-RooIndustriesLocalDataRoot -Protected) 'uninstall-claims'}
    $sha=[Security.Cryptography.SHA256]::Create()
    try {$id=([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$Entry.appId)))).Replace('-','').ToLowerInvariant()}
    finally {$sha.Dispose()}
    return Join-Path $root ($id+'.json')
}

function Test-RooIndustriesBulkClaimOwner($Claim,$Entry,$Plan,[string]$JournalPath) {
    foreach($field in 'queueId','entryId','journalPath'){if($null -eq (Get-RooIndustriesUninstallPropertyValue $Claim $field)){return $false}}
    if(-not [object]::Equals($Claim.queueId,$Plan.queueId) -or -not [object]::Equals($Claim.entryId,$Entry.entryId) -or $Claim.journalPath -isnot [string]){return $false}
    try {return [string]::Equals([IO.Path]::GetFullPath($Claim.journalPath),[IO.Path]::GetFullPath($JournalPath),[StringComparison]::OrdinalIgnoreCase)}
    catch {return $false}
}

function Remove-RooIndustriesBulkOwnedClaim {
    param($Entry,$Plan,[string]$JournalPath,[string]$FixtureRoot='',[switch]$CheckOnly)
    $path=Get-RooIndustriesBulkClaimPath $Entry $FixtureRoot
    if(-not (Test-Path -LiteralPath $path)){return}
    try {$claim=(Read-RooIndustriesOperationJson $path).data} catch {
        if($_.Exception.InnerException -is [IO.FileNotFoundException] -and $_.Exception.InnerException.FileName -eq [IO.Path]::GetFullPath($path)){return}
        return [pscustomobject]@{code='BULK_CLAIM_UNREADABLE';target=$path;message=('The removal claim at '+$path+' can''t be read, so it was left in place. Removing this app again stays blocked until that claim file is repaired or deleted: '+$_.Exception.Message)}
    }
    if($CheckOnly -or -not (Test-RooIndustriesBulkClaimOwner $claim $Entry $Plan $JournalPath)){return}
    $lease=Lock-RooIndustriesOperation $path
    try {
        if(-not (Test-Path -LiteralPath $path)){return}
        $claim=(Read-RooIndustriesOperationJson $path).data
        if(Test-RooIndustriesBulkClaimOwner $claim $Entry $Plan $JournalPath){Remove-Item -LiteralPath $path -Force}
    } finally {$lease.Dispose()}
}

function Import-RooIndustriesBulkProcessTypes {
    if($null -eq ('RooIndustries.Optimization.ProcessOutput.Capture' -as [type])) {Add-Type -Path (Join-Path $PSScriptRoot '..\native\ProcessOutput\RooIndustriesProcessOutput.cs')}
    if($null -eq ('RooIndustries.Optimization.ProcessOutput.Tree' -as [type])) {Add-Type -Path (Join-Path $PSScriptRoot '..\native\ProcessOutput\RooIndustriesProcessTree.cs')}
}

function Test-RooIndustriesBulkInvocationLive {
    param($Invocation)
    if ($null -eq $Invocation -or $null -eq $Invocation.processId) {return $false}
    Import-RooIndustriesBulkProcessTypes
    $members=@($Invocation)
    if($null -ne $Invocation.PSObject.Properties['descendants']){$members+=@($Invocation.descendants)}
    $recordedBoot=[string](Get-RooIndustriesUninstallPropertyValue $Invocation 'bootId' '')
    $currentBoot=$null; $boot=$null
    foreach($member in $members){
        $state=[RooIndustries.Optimization.ProcessOutput.Tree]::Probe([int]$member.processId,[string]$member.creationTimeFileTimeUtc)
        if($state -eq 1){return $true}
        if($state -eq 0){continue}
        if($null -eq $currentBoot){$currentBoot=Get-RooIndustriesBootId}
        $created=[long]0
        if(-not([long]::TryParse([string]$member.creationTimeFileTimeUtc,[ref]$created)) -or $created -le 0){return $true}
        if($null -eq $boot){
            try {$boot=[datetime]::Parse((Get-RooIndustriesBulkBootTime),[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()}
            catch {return $true}
        }
        $createdUtc=[datetime]::FromFileTimeUtc($created)
        if($recordedBoot -and $currentBoot){
            if($recordedBoot -cne $currentBoot -and $boot -gt $createdUtc){continue}
            return $true
        }
        if($createdUtc -lt $boot.AddMinutes(-30)){continue}
        return $true
    }
    return $false
}

function Test-RooIndustriesBulkClaimLive {
    param($Claim)
    return Test-RooIndustriesBulkInvocationLive (Get-RooIndustriesUninstallPropertyValue $Claim 'invocation' $null)
}

function Get-RooIndustriesBootId {
    try {
        $value=(Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters' -Name BootId -ErrorAction Stop).BootId
        if($null -eq $value){return ''}
        return [string]$value
    } catch {return ''}
}

function ConvertTo-RooIndustriesRemoverMembers {
    param($Tree)
    return @($Tree.Descendants()|ForEach-Object {[pscustomobject]@{processId=$_.ProcessId;creationTimeFileTimeUtc=$_.CreationTimeFileTimeUtc;name=$_.Name}})
}

function Wait-RooIndustriesRemoverTree {
    param($Process,$Tree,[int]$TimeoutSeconds,[scriptblock]$OnChange)
    $deadline=[DateTime]::UtcNow.AddSeconds($TimeoutSeconds); $recorded=1; $waitingFor=''
    while($true) {
        $Tree.Refresh()
        $live=@($Tree.Live()); $settled=$false
        if($live.Count -eq 0){$known=$Tree.Count;$Tree.Refresh();$settled=($Tree.Count -eq $known)}
        $names=(@($live|Where-Object {$_.ProcessId -ne $Process.Id}|ForEach-Object {$_.Name}|Sort-Object -Unique) -join ', ')
        if($Tree.Count -ne $recorded -or ($Process.HasExited -and $names -cne $waitingFor)) {
            $recorded=$Tree.Count; $waitingFor=if($Process.HasExited){$names}else{''}
            if($null -ne $OnChange){& $OnChange $waitingFor}
        }
        if($settled){return [pscustomobject]@{completed=$true;rootRunning=$false;running=''}}
        if([DateTime]::UtcNow -ge $deadline){return [pscustomobject]@{completed=$false;rootRunning=(-not $Process.HasExited);running=$names}}
        Start-Sleep -Milliseconds 250
    }
}

function Get-RooIndustriesRemoverTimeoutMessage {
    param($Wait)
    if($Wait.rootRunning){return 'Removal exceeded the observation timeout. It may still be running; it was not killed or automatically repeated.'}
    if(-not $Wait.running){return 'The remover kept starting short-lived helper processes until the observation timeout. They were not killed or automatically repeated.'}
    return "The remover handed off to $($Wait.running), which was still running at the observation timeout. It was not killed or automatically repeated."
}

function Invoke-RooIndustriesObservedRemover {
    param([string]$FilePath,[string]$Arguments,[string]$WorkingDirectory,[int]$TimeoutSeconds,[scriptblock]$OnProgress,[string]$ExpectedCommandLine,[IDisposable]$ExecutableLease)
    $commandLine=Get-RooIndustriesUninstallCommandLine $FilePath $Arguments
    if($commandLine -cne $ExpectedCommandLine){throw 'The remover command differs from the reviewed command. Check the removal path again.'}
    Import-RooIndustriesBulkProcessTypes
    $result=[ordered]@{startedAtUtc=Get-RooIndustriesUtcStamp;completedAtUtc=$null;filePath=$FilePath;rawArguments=$Arguments
        commandLine=$commandLine;processStarted=$false;startError=$null;exitCode=$null
        timedOut=$false;processExitVerified=$false;descendantExitVerified=$false;outputIncomplete=$false;stillRunning='';error=$null
        timeoutSeconds=$TimeoutSeconds;invocation=$null;stdout='';stderr=''}
    $launch=$null; $capture=$null; $tree=$null
    try {
        try {
            $launch=[RooIndustries.Optimization.ProcessOutput.Launch]::Suspended($FilePath,$Arguments,$WorkingDirectory)
            $tree=[RooIndustries.Optimization.ProcessOutput.Tree]::new($launch)
            $capture=[RooIndustries.Optimization.ProcessOutput.Capture]::new($launch.Stdout,$launch.Stderr,65536)
        } catch {$result.startError=$_.Exception.Message}
        if($null -eq $result.startError) {
            if($null -ne $ExecutableLease){$ExecutableLease.Dispose()}
            $result.invocation=[pscustomobject]@{processId=$launch.Id;creationTimeFileTimeUtc=$launch.CreationTimeFileTimeUtc;startedAtUtc=$result.startedAtUtc;bootId=(Get-RooIndustriesBootId);treeContained=$tree.Contained;resumed=$false;descendants=@()}
            if($null -ne $OnProgress){& $OnProgress $result.invocation}
            try {$launch.Resume()} catch {$result.startError=$_.Exception.Message;throw}
            $result.processStarted=$true
            $result.invocation.resumed=$true
            if($null -ne $OnProgress){& $OnProgress $result.invocation}
            $wait=Wait-RooIndustriesRemoverTree $launch $tree $TimeoutSeconds {
                param($waitingFor)
                $result.invocation.descendants=ConvertTo-RooIndustriesRemoverMembers $tree
                if($null -ne $OnProgress){& $OnProgress $result.invocation}
            }
            if($wait.completed) {
                $result.processExitVerified=$true; $result.descendantExitVerified=$true; $result.exitCode=$launch.ExitCode
                if(-not $capture.Complete(2000)){$result.outputIncomplete=$true}
            } else {
                $result.timedOut=$true; $result.processExitVerified=-not $wait.rootRunning; $result.stillRunning=$wait.running
                $result.error=Get-RooIndustriesRemoverTimeoutMessage $wait
            }
        }
    } catch {
        $result.error=$_.Exception.Message
        if($result.processStarted){$result.timedOut=$true}
    } finally {
        if($null -ne $capture){$result.stdout=$capture.Stdout;$result.stderr=$capture.Stderr;$capture.Dispose()}
        if($null -ne $tree){$tree.Dispose()}
        if($null -ne $ExecutableLease){$ExecutableLease.Dispose()}
        if($null -ne $launch){$launch.Dispose()}
        $result.completedAtUtc=Get-RooIndustriesUtcStamp
    }
    return [pscustomobject]$result
}

function Get-RooIndustriesBulkBootTime {
    # Preserve the reboot boundary separately from command/registration success.
    $system=Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    return $system.LastBootUpTime.ToUniversalTime().ToString('o')
}

function Test-RooIndustriesBulkRestartAfterInvocation {
    param($Invocation)
    $createdFileTime=[long]0
    if($null -eq $Invocation -or -not [long]::TryParse([string]$Invocation.creationTimeFileTimeUtc,[ref]$createdFileTime) -or $createdFileTime -le 0){
        throw 'The remover creation time is missing; a later restart cannot be verified.'
    }
    $recordedBoot=[string](Get-RooIndustriesUninstallPropertyValue $Invocation 'bootId' '')
    $currentBoot=Get-RooIndustriesBootId
    $created=[datetime]::FromFileTimeUtc($createdFileTime)
    $boot=[datetime]::Parse((Get-RooIndustriesBulkBootTime),[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    if($recordedBoot -and $currentBoot){return $recordedBoot -cne $currentBoot -and $boot -gt $created}
    return $boot -gt $created
}

function Invoke-RooIndustriesBulkEntry {
    param($Entry,$JournalEntry,$Journal,[string]$JournalPath,[int]$TimeoutSeconds,[string]$FixtureRoot='',[string]$ClaimRoot=$FixtureRoot)
    $process=$null; $executableLease=$null; $scriptLease=$null; $claimLease=$null; $capture=$null; $tree=$null; $saved=@{}
    try {
        Import-RooIndustriesBulkProcessTypes
        $claimPath=Get-RooIndustriesBulkClaimPath $Entry $ClaimRoot
        try {$claimLease=Lock-RooIndustriesOperation $claimPath} catch [IO.IOException] {throw 'Another removal of this app is running right now. Let it finish, then try again.'}
        if(Test-Path -LiteralPath $claimPath) {
            $claim=(Read-RooIndustriesOperationJson $claimPath).data
            if([string](Get-RooIndustriesUninstallPropertyValue $claim 'kind' '') -eq 'cleanup-apply') {
                if(Test-RooIndustriesBulkClaimLive $claim){throw 'An earlier removal of this app from Leftover cleanup is still running or can''t be checked. Let it finish, then try again.'}
                Remove-Item -LiteralPath $claimPath -Force
            } elseif(-not (Test-RooIndustriesBulkClaimOwner $claim $Entry $Journal.plan $JournalPath)){throw 'Another queue has an unresolved removal claim for this app. Reconcile that queue before starting a new one.'}
        }
        $uninstallKey=[string](Get-RooIndustriesUninstallPropertyValue $Journal.plan 'fixtureUninstallKey' '')
        $registration=Get-RooIndustriesBulkRegistrationFingerprint $Entry.identity $FixtureRoot $uninstallKey
        if($registration -cne $Entry.registrationFingerprint){throw 'App registration changed after review. Create a fresh plan for the current installed version.'}
        if((Get-RooIndustriesBulkCommandLine $Entry) -cne [string]$Entry.commandLine){throw 'The removal command differs from the reviewed command. Create a fresh plan.'}
        # Retain a read lease through CreateProcess so the reviewed executable
        # cannot be replaced between its hash check and launch.
        $executableLease=[IO.File]::Open($Entry.executable,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        $sha=[Security.Cryptography.SHA256]::Create()
        try {$digest=([BitConverter]::ToString($sha.ComputeHash($executableLease))).Replace('-','').ToLowerInvariant()} finally {$sha.Dispose()}
        if ($digest -cne $Entry.executableSha256) {throw 'Removal executable changed after review.'}
        if (Test-RooIndustriesCleanupReparsePath ([string]$Entry.executable)) {throw 'The removal executable is now reached through a link. Create a fresh plan.'}
        if($script=Get-RooIndustriesBulkScript $Entry){
            $scriptLease=[IO.File]::Open($script,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
            $sha=[Security.Cryptography.SHA256]::Create()
            try {$digest=([BitConverter]::ToString($sha.ComputeHash($scriptLease))).Replace('-','').ToLowerInvariant()} finally {$sha.Dispose()}
            if ($digest -cne $Entry.scriptSha256 -or (Test-RooIndustriesCleanupReparsePath $script)) {throw 'The removal script changed after review. Create a fresh plan.'}
            $helper=(Get-RooIndustriesPowerShellStart $script).environment
            foreach($name in $helper.Keys){$saved[$name]=[Environment]::GetEnvironmentVariable($name);[Environment]::SetEnvironmentVariable($name,$helper[$name])}
            $env:ROO_INDUSTRIES_APPX_USER_SID=[string]$Entry.identity.userSid
            $env:ROO_INDUSTRIES_APPX_PACKAGE=[string]$Entry.identity.packageFullName
        }
        $JournalEntry.state='dispatching'; $JournalEntry.attemptCount++; $JournalEntry.updatedAtUtc=Get-RooIndustriesUtcStamp
        Write-RooIndustriesOperationJson $Journal $JournalPath
        Write-RooIndustriesOperationJson ([pscustomobject]@{queueId=$Journal.plan.queueId;entryId=$Entry.entryId;journalPath=$JournalPath}) $claimPath
        try {
            $process=[RooIndustries.Optimization.ProcessOutput.Launch]::Suspended([string]$Entry.executable,(Get-RooIndustriesBulkArguments $Entry),[string]$Entry.workingDirectory)
            $executableLease.Dispose();$executableLease=$null
            $tree=[RooIndustries.Optimization.ProcessOutput.Tree]::new($process)
            $capture=[RooIndustries.Optimization.ProcessOutput.Capture]::new($process.Stdout,$process.Stderr,65536)
        } catch {$JournalEntry|Add-Member -NotePropertyName startFailed -NotePropertyValue $true -Force;throw}
        $JournalEntry.invocation=[pscustomobject]@{processId=$process.Id; creationTimeFileTimeUtc=$process.CreationTimeFileTimeUtc; startedAtUtc=Get-RooIndustriesUtcStamp; bootId=(Get-RooIndustriesBootId); treeContained=$tree.Contained; resumed=$false; descendants=@()}
        Write-RooIndustriesOperationJson $Journal $JournalPath
        try {$process.Resume()} catch {$JournalEntry|Add-Member -NotePropertyName startFailed -NotePropertyValue $true -Force;throw}
        $JournalEntry.invocation.resumed=$true
        $JournalEntry.state='running'; Write-RooIndustriesOperationJson $Journal $JournalPath
        $wait=Wait-RooIndustriesRemoverTree $process $tree $TimeoutSeconds {
            param($waitingFor)
            $JournalEntry.invocation.descendants=ConvertTo-RooIndustriesRemoverMembers $tree
            $JournalEntry.error=if($waitingFor){"Waiting for $waitingFor to finish."}else{$null}
            $JournalEntry.updatedAtUtc=Get-RooIndustriesUtcStamp; Write-RooIndustriesOperationJson $Journal $JournalPath
        }
        if(-not $wait.completed) {
            $JournalEntry.state='needs-reconciliation'
            $JournalEntry.error=Get-RooIndustriesRemoverTimeoutMessage $wait
            return
        }
        $JournalEntry.error=$null
        $JournalEntry.outcome=Get-RooIndustriesUninstallOutcome $Entry.exitCodePolicy $process.ExitCode
        $JournalEntry.state=$JournalEntry.outcome.state
        if(-not $capture.Complete(2000)) {
            $JournalEntry.state='needs-reconciliation'
            $JournalEntry.error='The parent exited but output pipes did not finish. A descendant may still be running.'
        }
    } catch {
        $JournalEntry.error=$_.Exception.Message
        $JournalEntry.state=if($JournalEntry.state -in @('dispatching','running')){'needs-reconciliation'}else{'failed-before-start'}
    } finally {
        if($null -ne $executableLease){$executableLease.Dispose()}
        if($null -ne $scriptLease){$scriptLease.Dispose()}
        Remove-Item -LiteralPath Env:ROO_INDUSTRIES_APPX_USER_SID,Env:ROO_INDUSTRIES_APPX_PACKAGE -ErrorAction SilentlyContinue
        foreach($name in $saved.Keys){[Environment]::SetEnvironmentVariable($name,$saved[$name])}
        if($null -ne $capture){
            $JournalEntry|Add-Member -NotePropertyName output -NotePropertyValue ([pscustomobject]@{stdout=$capture.Stdout;stderr=$capture.Stderr;truncated=$capture.Truncated}) -Force
            $capture.Dispose()
        }
        if($null -ne $tree){$tree.Dispose()}
        if($null -ne $process){$process.Dispose()}
        if($null -ne $claimLease){$claimLease.Dispose()}
        $JournalEntry.updatedAtUtc=Get-RooIndustriesUtcStamp
        Write-RooIndustriesOperationJson $Journal $JournalPath
    }
}
