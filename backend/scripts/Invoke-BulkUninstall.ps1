param(
    [ValidateSet('Apply','Status','Cancel','Reconcile','Dismiss')][string]$Action='Status',
    [string]$InputPath='', [string]$ReviewSha256='',
    [Parameter(Mandatory=$true)][string]$JournalPath,
    [ValidateRange(1,86400)][int]$TimeoutSeconds=600,
    [string]$OutputPath='',
    [switch]$ConfirmApply, [switch]$ManualReviewApproved, [switch]$AllowFixtureExecution, [string]$FixtureClaimRoot=''
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'FullLanguage.Common.ps1')
. (Join-Path $PSScriptRoot 'BulkUninstall.Common.ps1')
function Get-BulkFixtureStorage($Plan,[string[]]$Sources) {
    $root=[string](Get-RooIndustriesUninstallPropertyValue $Plan 'fixtureRoot' '')
    $key=[string](Get-RooIndustriesUninstallPropertyValue $Plan 'fixtureUninstallKey' '')
    foreach($source in $Sources){Assert-RooIndustriesFixtureSource $source @($root,$key)}
    if(($root -or $key) -and -not $AllowFixtureExecution){throw 'Disposable plans require AllowFixtureExecution.'}
    if($root){$root=Assert-RooIndustriesBulkFixtureRoot $root}
    if($key){$key=Assert-RooIndustriesFixtureKey $key}
    return @($root,$key)
}
function Assert-BulkJournalStorage($Journal) {
    $stored=Get-BulkFixtureStorage $Journal.plan @($JournalPath)
    if(-not $Journal.PSObject.Properties['claimRoot']){
        if($stored[0] -or $stored[1] -or $FixtureClaimRoot){throw 'This fixture removal list was saved by an earlier version without its claim folder. Start with a new fixture folder.'}
        $Journal|Add-Member -NotePropertyName claimRoot -NotePropertyValue ''
    }
    if($stored[0] -cne $fixtureRoot -or $stored[1] -cne $uninstallKey -or [string]$Journal.claimRoot -cne $claimRoot){throw 'Journal belongs to a different reviewed queue.'}
    Assert-BulkClaimPlanFixtureOnly $plan $fixtureRoot $uninstallKey
}
function Assert-BulkClaimPlanFixtureOnly($Plan,[string]$FixtureRoot,[string]$UninstallKey) {
    if(-not $claimRoot -and $UninstallKey){throw 'A fixture uninstall key needs a fixture claim folder.'}
    if(-not $claimRoot){return}
    $installed=@($Plan.entries|Where-Object {
        $id=$_.identity
        $inKey=$UninstallKey -and $id.kind -eq 'registry' -and $id.hive -eq 'CurrentUser' -and ([string]$id.keyPath).StartsWith($UninstallKey+'\',[StringComparison]::OrdinalIgnoreCase)
        -not (($FixtureRoot -and $id.kind -eq 'fixture') -or $inKey)
    })
    if($installed.Count){throw 'A fixture claim folder applies only to fixture apps; this plan includes installed apps.'}
}
function Complete-BulkClaimRelease($Entry,$State) {
    $kept=@(Remove-RooIndustriesBulkOwnedClaim $Entry $plan $JournalPath $claimRoot)
    $result.warnings+=$kept
    if($kept.Count -and $State.state -notin @('reboot-required','restart-initiated')){$State.state='needs-reconciliation';$State.error=$kept[0].message}
    return $kept.Count -eq 0
}
$result=[pscustomobject]@{schemaVersion=1;actionId='apps.bulkUninstall.'+$Action.ToLowerInvariant();status='failed';dryRun=$true;changed=$false;data=$null;errors=@();warnings=@()}
$lease=$null;$journal=$null
$attemptsBefore=$null
$outputSafe=$false
try {
    Assert-RooIndustriesDistinctOperationPaths @($InputPath,$JournalPath,$OutputPath)
    if($OutputPath -and [IO.Path]::GetFullPath($OutputPath) -in @(([IO.Path]::GetFullPath($JournalPath)+'.cancel'),([IO.Path]::GetFullPath($JournalPath)+'.lock'))){throw 'OutputPath cannot replace queue control files.'}
    $outputSafe=$true
    $JournalPath=[IO.Path]::GetFullPath($JournalPath)
    $cancelPath=$JournalPath+'.cancel'
    if($Action -eq 'Apply') {
        if(-not $InputPath -or $ReviewSha256 -notmatch '^[a-fA-F0-9]{64}$'){throw 'Apply requires the reviewed plan path and SHA-256.'}
        $input=Read-RooIndustriesOperationJson $InputPath $ReviewSha256
        $plan=$input.data.data
        if($input.data.status -ne 'preview' -or $plan.kind -ne 'bulk-uninstall-plan'){throw 'Input is not a successful bulk removal preview.'}
    } else {
        $journal=(Read-RooIndustriesOperationJson $JournalPath).data
        if($journal.kind -ne 'bulk-uninstall-journal'){throw 'Input is not a bulk uninstall journal.'}
        $plan=$journal.plan
    }
    Assert-RooIndustriesOperationOwner $plan.owner
    $sources=@($JournalPath)+@(if($Action -eq 'Apply'){$InputPath})
    $fixtureRoot,$uninstallKey=Get-BulkFixtureStorage $plan $sources
    $claimRoot=$fixtureRoot
    if($FixtureClaimRoot){
        if(-not $AllowFixtureExecution){throw 'A fixture claim folder requires AllowFixtureExecution.'}
        $claimRoot=Assert-RooIndustriesBulkFixtureRoot $FixtureClaimRoot
    }
    if(-not $ConfirmApply -or $Action -in @('Status','Cancel')){Assert-BulkClaimPlanFixtureOnly $plan $fixtureRoot $uninstallKey}
    if($Action -eq 'Status') {$result.status=$journal.status;$result.data=$journal}
    elseif($Action -eq 'Cancel') {
        if(-not $ConfirmApply){$result.status='preview';$result.data=$journal}
        else {Write-RooIndustriesOperationJson ([pscustomobject]@{queueId=$plan.queueId;requestedAtUtc=Get-RooIndustriesUtcStamp}) $cancelPath;$result.status='cancel-requested';$result.dryRun=$false;$result.data=$journal}
    } elseif($Action -eq 'Dismiss') {
        if(-not $ConfirmApply){$result.status='preview';$result.data=$journal}
        else {
            try {$lease=Lock-RooIndustriesOperation $JournalPath} catch {throw 'This removal is still running. Let it finish, then start over.'}
            $journal=(Read-RooIndustriesOperationJson $JournalPath).data
            if($journal.kind -ne 'bulk-uninstall-journal' -or $journal.plan.queueId -cne $plan.queueId){throw 'Journal belongs to a different reviewed queue.'}
            Assert-BulkJournalStorage $journal
            foreach($state in @($journal.entries)) {
                if(Test-RooIndustriesBulkInvocationLive $state.invocation){throw 'An app remover from this list is still running or can''t be checked. Let it finish, then start over.'}
                if($state.state -notin @('reboot-required','restart-initiated')){continue}
                try {$restarted=Test-RooIndustriesBulkRestartAfterInvocation $state.invocation}
                catch {
                    $stamp=[string]$state.updatedAtUtc;$restarted=$false
                    if($stamp){$restarted=[datetime]::Parse((Get-RooIndustriesBulkBootTime),[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() -gt [datetime]::Parse($stamp,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()}
                }
                if(-not $restarted){throw 'Restart Windows to finish this removal, then start over.'}
            }
            foreach($entry in @($plan.entries)){if($kept=Remove-RooIndustriesBulkOwnedClaim $entry $plan $JournalPath $claimRoot -CheckOnly){throw $kept.message}}
            foreach($entry in @($plan.entries)){if($kept=Remove-RooIndustriesBulkOwnedClaim $entry $plan $JournalPath $claimRoot){throw $kept.message}}
            $journal.status='dismissed'
            $journal|Add-Member -NotePropertyName updatedAtUtc -NotePropertyValue (Get-RooIndustriesUtcStamp) -Force
            Write-RooIndustriesOperationJson $journal $JournalPath
            $result.status='dismissed';$result.dryRun=$false;$result.changed=$true;$result.data=$journal
        }
    } elseif(-not $ConfirmApply) {$result.status='preview';$result.data=$plan}
    else {
        $lease=Lock-RooIndustriesOperation $JournalPath
        if(Test-Path -LiteralPath $JournalPath) {
            $journal=(Read-RooIndustriesOperationJson $JournalPath).data
            if($journal.kind -ne 'bulk-uninstall-journal' -or $journal.plan.queueId -cne $plan.queueId -or
                ($Action -eq 'Apply' -and $journal.reviewSha256 -ine $ReviewSha256)){throw 'Journal belongs to a different reviewed queue.'}
            if($journal.status -eq 'dismissed'){throw 'This removal list was cleared. Choose the apps again to start a new removal.'}
            Assert-BulkJournalStorage $journal
            $plan=$journal.plan;Assert-RooIndustriesOperationOwner $plan.owner
            if($claimRoot){Assert-BulkClaimPlanFixtureOnly $plan $fixtureRoot $uninstallKey}
        } elseif($Action -eq 'Apply') {
            Assert-BulkClaimPlanFixtureOnly $plan $fixtureRoot $uninstallKey
            $states=@($plan.entries|ForEach-Object {[pscustomobject]@{entryId=$_.entryId;appId=$_.appId;state='pending';attemptCount=0;invocation=$null;outcome=$null;error=$null;registrationAbsent=$false;updatedAtUtc=Get-RooIndustriesUtcStamp}})
            $journal=[pscustomobject]@{schemaVersion=1;kind='bulk-uninstall-journal';status='ready';reviewSha256=$input.sha256;plan=$plan;claimRoot=$claimRoot;entries=$states;bootTimeUtc=Get-RooIndustriesBulkBootTime;updatedAtUtc=Get-RooIndustriesUtcStamp}
        } else {throw 'Journal no longer exists.'}
        $attemptsBefore=($journal.entries|Measure-Object -Property attemptCount -Sum).Sum
        foreach($entry in $plan.entries) {
            Assert-RooIndustriesBulkIdentity $entry.identity $fixtureRoot $uninstallKey
            if($Action -eq 'Apply'){$null=Get-RooIndustriesBulkScript $entry}
            if($entry.protected -or ($entry.reviewRequired -and -not $ManualReviewApproved -and $Action -eq 'Apply')){throw 'This selection requires dependency review or contains a protected app.'}
        }
        $result.dryRun=$false
        if($Action -eq 'Apply' -and $journal.status -eq 'canceled' -and (Test-Path $cancelPath)) {
            # A new confirmed Apply resumes only entries that were never attempted.
            Remove-Item -LiteralPath $cancelPath -Force
        }
        Write-RooIndustriesOperationJson $journal $JournalPath
        foreach($entry in $plan.entries) {
            $state=@($journal.entries|Where-Object {$_.entryId -ceq $entry.entryId})
            if($state.Count -ne 1){throw 'Journal entry identity does not match the reviewed plan.'};$state=$state[0]
            if($state.state -in @('removed','already-absent') -and $state.registrationAbsent){continue}
            if($Action -eq 'Reconcile') {
                if($state.attemptCount -eq 0){continue}
                if($null -eq $state.invocation -and -not [bool](Get-RooIndustriesUninstallPropertyValue $state 'startFailed' $false)){$state|Add-Member -NotePropertyName launchUnconfirmed -NotePropertyValue $true -Force}
                if($null -ne $state.outcome -and $state.outcome.rebootRequired -and $state.state -in @('reboot-required','restart-initiated')) {
                    if(-not(Test-RooIndustriesBulkRestartAfterInvocation $state.invocation)){continue}
                }
                if((Test-RooIndustriesBulkInvocationLive $state.invocation)){$state.state='needs-reconciliation';$state.error='The remover is still running or can''t be checked. Let it finish, then check again.';continue}
                if(-not(Test-RooIndustriesBulkAppPresent $entry.identity $fixtureRoot $uninstallKey)){$state.registrationAbsent=$true;$state.state='needs-reconciliation';if(Complete-BulkClaimRelease $entry $state){$state.state='removed';$state.error=$null}}
                else {$state.state='needs-reconciliation'}
                continue
            }
            if($state.attemptCount -gt 0){$journal.status='needs-reconciliation';break}
            if(Test-Path -LiteralPath $cancelPath){$journal.status='canceled';break}
            if(-not(Test-RooIndustriesBulkAppPresent $entry.identity $fixtureRoot $uninstallKey)){
                $state.state='already-absent';$state.registrationAbsent=$true;Write-RooIndustriesOperationJson $journal $JournalPath;continue
            }
            $journal.status='running';Write-RooIndustriesOperationJson $journal $JournalPath
            Invoke-RooIndustriesBulkEntry $entry $state $journal $JournalPath $TimeoutSeconds $fixtureRoot $claimRoot
            if($null -ne $state.outcome -and $state.outcome.success) {
                $state.registrationAbsent=-not(Test-RooIndustriesBulkAppPresent $entry.identity $fixtureRoot $uninstallKey)
                if(-not $state.registrationAbsent -and -not $state.outcome.rebootRequired){$state.state='needs-reconciliation';$state.error='The remover reported success but the exact registration is still present.'}
                if($state.registrationAbsent){$null=Complete-BulkClaimRelease $entry $state}
            }
            Write-RooIndustriesOperationJson $journal $JournalPath
            if($state.state -notin @('removed','already-absent') -or ($null -ne $state.outcome -and $state.outcome.stopQueue)) {
                $journal.status=if($null -ne $state.outcome -and $state.outcome.rebootRequired){'reboot-required'}else{'needs-reconciliation'};break
            }
        }
        if(@($journal.entries|Where-Object {-not $_.registrationAbsent -or $_.state -notin @('removed','already-absent')}).Count -eq 0){$journal.status='cleanup-review-required'}
        elseif($Action -eq 'Reconcile'){
            $journal.status=if(@($journal.entries|Where-Object {$_.state -in @('reboot-required','restart-initiated')}).Count){'reboot-required'}elseif(@($journal.entries|Where-Object {$_.attemptCount -gt 0 -and -not ($_.registrationAbsent -and $_.state -in @('removed','already-absent'))}).Count){'needs-reconciliation'}else{'ready'}
        }
        $journal.updatedAtUtc=Get-RooIndustriesUtcStamp;Write-RooIndustriesOperationJson $journal $JournalPath
        $result.status=$journal.status;$result.data=$journal
    }
} catch {$result.errors=@([pscustomobject]@{code='BULK_OPERATION_REJECTED';message=$_.Exception.Message});$result.data=$journal}
finally {if($null -ne $lease){$lease.Dispose()}}
if($null -ne $attemptsBefore -and $null -ne $journal){$result.changed=(($journal.entries|Measure-Object -Property attemptCount -Sum).Sum -gt $attemptsBefore)}
if($OutputPath -and $outputSafe){Write-RooIndustriesOperationJson $result $OutputPath}
$result|ConvertTo-Json -Depth 32
if($result.status -eq 'failed'){exit 1}
