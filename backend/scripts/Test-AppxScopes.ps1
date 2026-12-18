$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
. (Join-Path $PSScriptRoot 'InstalledAppIdentity.Common.ps1')
. (Join-Path $PSScriptRoot 'BulkUninstall.Common.ps1')
function Assert([bool]$condition,[string]$name){if(-not $condition){throw $name};Write-Host ('PASS '+$name)}
function Reject([scriptblock]$action,[string]$name){$failed=$false;try{& $action|Out-Null}catch{$failed=$true};Assert $failed $name}
$current=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$other='S-1-5-21-111-222-333-1002'
$full='RooIndustries.ScopeFixture_1.0.0.0_x64__abc123'
$package=[pscustomobject]@{PackageFullName=$full;PackageFamilyName='RooIndustries.ScopeFixture_abc123';IsFramework=$false;IsResourcePackage=$false;IsBundle=$false;NonRemovable=$false;InstallLocation='C:\Fixtures\Scope';Dependencies=@();PackageUserInformation=@(
    [pscustomobject]@{UserSecurityId=[pscustomobject]@{Sid=$current};InstallState='Installed'},
    [pscustomobject]@{UserSecurityId=[pscustomobject]@{Sid=$other};InstallState='Installed'},
    [pscustomobject]@{UserSecurityId=[pscustomobject]@{Sid='S-1-5-21-111-222-333-1003'};InstallState='Staged'})}
$ids=@(Get-RooIndustriesAppxInstalledSids $package)
Assert ($ids.Count -eq 2 -and $ids -contains $current -and $ids -contains $other) 'All-user inventory includes proven registrations and excludes staged-only entries'
$unknown=$package|Select-Object *;$unknown.PackageUserInformation=@([pscustomobject]@{UserSecurityId=[pscustomobject]@{Sid=$other};InstallState=$null})
Reject {Get-RooIndustriesAppxInstalledSids $unknown} 'A missing user install state remains unknown'
$first=New-RooIndustriesAppxIdentity $full $package.PackageFamilyName $current
$second=New-RooIndustriesAppxIdentity $full $package.PackageFamilyName $other 'registered-user'
Assert ($first.stableId -ne $second.stableId) 'One package registered for two accounts has two exact removal identities'
$bad=New-RooIndustriesAppxIdentity $full $package.PackageFamilyName $other
Reject {Assert-RooIndustriesBulkIdentity $bad} 'Current-user scope cannot silently target another account'
$script:registrations=@{};$script:registrations[$current]=@($package);$script:registrations[$other]=@($package)
function Get-AppxPackage {
    [CmdletBinding()]param([string]$User,[string[]]$PackageTypeFilter)
    if($User -eq 'S-1-5-21-111-222-333-9999'){throw 'Controlled provider query failure'}
    return $script:registrations[$User]
}
Assert (Test-RooIndustriesBulkAppPresent $first) 'Presence queries retain the captured current-user SID'
$script:registrations[$current]=@()
Assert (-not (Test-RooIndustriesBulkAppPresent $first) -and (Test-RooIndustriesBulkAppPresent $second)) 'Absence for one account cannot become all-users removal success'
$denied=New-RooIndustriesAppxIdentity $full $package.PackageFamilyName 'S-1-5-21-111-222-333-9999' 'registered-user'
Reject {Test-RooIndustriesBulkAppPresent $denied} 'A failed provider query cannot prove package absence'
$command=Get-RooIndustriesAppxRemoveCommand $second
Assert ($command -like "*-User '$other' -Package '$full' -ErrorAction Stop" -and $command -notlike '*-AllUsers*') 'Removal command freezes the exact reviewed SID and package name'
$crafted=$second|Select-Object *
$crafted.packageFullName='x'+[char]0x2019+'; New-Item -ItemType File -Path roo-industries-injected; '+[char]0x2019
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseInput((Get-RooIndustriesAppxRemoveCommand $crafted),[ref]$tokens,[ref]$errors)
$elements=@($ast.EndBlock.Statements|ForEach-Object {$_.PipelineElements})
$quoted=@($elements[0].CommandElements|Where-Object {$_.StringConstantType -eq 'SingleQuoted'}|ForEach-Object {$_.Value})
$exact=($quoted -join '|') -ceq ($other+'|'+$crafted.packageFullName)
Assert ($errors.Count -eq 0 -and $elements.Count -eq 1 -and $exact) 'A package name with a typographic apostrophe stays one quoted value'
$before=Get-RooIndustriesBulkRegistrationState $second
$app=[pscustomobject]@{sourceIdentity=$second;packageFacts=$before.displayValues}
$package.Dependencies=@([pscustomobject]@{PackageFullName='RooIndustries.Dependency_2.0.0.0_x64__abc123'})
$after=Get-RooIndustriesBulkRegistrationState $second
Assert ($before.fingerprint -ne $after.fingerprint) 'A changed dependency set invalidates the package registration fingerprint'
Reject {Assert-RooIndustriesBulkInventoryBinding $app $after} 'Dependency changes require a new removal review'
$package.NonRemovable=$true
Reject {Assert-RooIndustriesBulkInventoryBinding $app (Get-RooIndustriesBulkRegistrationState $second)} 'Windows package protection blocks dispatch even with favorable registration presence'

$main=[pscustomobject]@{IsBundle=$false;PackageFamilyName='RooIndustries.Bundle_abc123';Version='1.0.0.0'}
$bundle=[pscustomobject]@{IsBundle=$true;PackageFamilyName=$main.PackageFamilyName;Version='1.0.0.0';PackageUserInformation=@()}
Assert ($null -ne (Get-RooIndustriesAppxParentBundle $main @($main,$bundle) $current)) 'A current-user query collapses its bundle and main package even when per-user metadata is omitted'
Assert ($null -eq (Get-RooIndustriesAppxParentBundle $main @($main,$bundle) $current -AllUsers)) 'An all-users query cannot infer bundle registration from empty account metadata'
$bundle.PackageUserInformation=@([pscustomobject]@{UserSecurityId=[pscustomobject]@{Sid=$other};InstallState='Installed'})
Assert ($null -eq (Get-RooIndustriesAppxParentBundle $main @($main,$bundle) $current -AllUsers)) 'Another account bundle cannot hide the current account package'
Assert ($null -ne (Get-RooIndustriesAppxParentBundle $main @($main,$bundle) $other -AllUsers)) 'The matching account and version share one bundle removal choice'
$bundle.Version='2.0.0.0'
Assert ($null -eq (Get-RooIndustriesAppxParentBundle $main @($main,$bundle) $other -AllUsers)) 'A different bundle version cannot hide another installed package'
$bundle.Version='1.0.0.0'
Reject {Get-RooIndustriesAppxParentBundle $main @($main,$bundle,$bundle) $other -AllUsers} 'Ambiguous parent bundles require review instead of choosing one arbitrarily'

$work=Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-appx-queue-'+[guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($work)|Out-Null
try {
    $removed=Join-Path $work 'removed.txt';$received=Join-Path $work 'received.txt';$oldRan=Join-Path $work 'old-ran.txt'
    $package.Dependencies=@();$package.NonRemovable=$false
    function Get-AppxPackage {[CmdletBinding()]param([string]$User,[string[]]$PackageTypeFilter) if($User -eq $current -and -not (Test-Path -LiteralPath $removed)){$package}}
    $app=[pscustomobject]@{appId='appx:roo-industries-queue-fixture';displayName='Roo Industries package fixture';publisher='Roo Industries Fixture';sourceType='appx';packageId=$full
        sourceIdentity=$first;packageFacts=(Get-RooIndustriesAppxFacts $package);risk='low';protected=$false;categories=@('application')}
    $inventory=Join-Path $work 'inventory.json';Write-RooIndustriesOperationJson @{schemaVersion=1;apps=@($app)} $inventory
    $planPath=Join-Path $work 'plan.json'
    $preview=(& (Join-Path $PSScriptRoot 'New-BulkUninstallPlan.ps1') -AppId $app.appId -InventoryPath $inventory -OutputPath $planPath)|Out-String|ConvertFrom-Json
    $entry=$preview.data.entries[0];$remover=Join-Path $PSScriptRoot 'Remove-RooIndustriesAppx.ps1'
    Assert ($preview.status -eq 'preview' -and ($entry.arguments -join '|') -ceq ((Get-RooIndustriesPowerShellStart $remover).arguments -join '|') -and $entry.commandLine -notlike ('*'+$current+'*') -and $entry.commandLine -notlike ('*'+$full+'*') -and $entry.scriptSha256 -ceq (Get-FileHash -LiteralPath $remover -Algorithm SHA256).Hash.ToLowerInvariant()) 'A new package removal plan runs the shipped script with no account or package on its command line and records the script hash'
    $recorder=Join-Path $work 'Remove-RooIndustriesAppx.ps1'
    [IO.File]::WriteAllText($recorder,"[IO.File]::WriteAllText('$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($received))',([string]`$args.Count+'|'+`$env:ROO_INDUSTRIES_APPX_USER_SID+'|'+`$env:ROO_INDUSTRIES_APPX_PACKAGE));[IO.File]::WriteAllText('$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($removed))','removed');exit 0")
    function New-QueueEntry {
        $copy=$entry|ConvertTo-Json -Depth 20|ConvertFrom-Json
        $copy.arguments=@($copy.arguments|ForEach-Object {if($_ -ceq $remover){$recorder}else{$_}})
        $copy.commandLine=Get-RooIndustriesBulkCommandLine $copy;$copy.scriptSha256=(Get-FileHash -LiteralPath $recorder -Algorithm SHA256).Hash.ToLowerInvariant()
        return $copy
    }
    function Invoke-QueueEntry($Entry) {
        $state=[pscustomobject]@{entryId=$Entry.entryId;appId=$Entry.appId;state='pending';attemptCount=0;invocation=$null;outcome=$null;error=$null;registrationAbsent=$false;updatedAtUtc=Get-RooIndustriesUtcStamp}
        $journal=[pscustomobject]@{schemaVersion=1;kind='bulk-uninstall-journal';status='running';plan=[pscustomobject]@{queueId=$preview.data.queueId;fixtureUninstallKey=''};entries=@($state)}
        Assert-RooIndustriesValidationScript $recorder
        $journalPath=Join-Path $work ('journal-'+[guid]::NewGuid().ToString('N')+'.json')
        Invoke-RooIndustriesBulkEntry $Entry $state $journal $journalPath 60 '' $work
        if($null -ne $state.outcome -and $state.outcome.success -and -not (Test-RooIndustriesBulkAppPresent $Entry.identity)){Remove-RooIndustriesBulkOwnedClaim $Entry $journal.plan $journalPath $work}
        return $state
    }
    $state=Invoke-QueueEntry (New-QueueEntry)
    $values=if(Test-Path -LiteralPath $received){[IO.File]::ReadAllText($received)}else{''}
    Assert ($state.outcome.success -and $values -ceq ('0|'+$current+'|'+$full) -and (Test-Path -LiteralPath $removed) -and -not (Test-Path Env:ROO_INDUSTRIES_APPX_USER_SID) -and -not (Test-Path Env:ROO_INDUSTRIES_APPX_PACKAGE)) ('A package removal runs the reviewed script with the reviewed account and package passed only through its environment: '+$values)
    Remove-Item -LiteralPath $removed,$received
    $changed=New-QueueEntry
    [IO.File]::AppendAllText($recorder,"`r`n")
    $state=Invoke-QueueEntry $changed
    Assert ($state.state -eq 'failed-before-start' -and $state.error -ceq 'The removal script changed after review. Create a fresh plan.' -and $state.attemptCount -eq 0 -and -not (Test-Path -LiteralPath $received) -and -not (Test-Path -LiteralPath $removed)) 'A package removal script changed after review is refused before anything starts'
    $old=$entry|ConvertTo-Json -Depth 20|ConvertFrom-Json
    $old.PSObject.Properties.Remove('scriptSha256')
    $old.arguments=@('-NoProfile','-NonInteractive','-EncodedCommand',[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("[IO.File]::WriteAllText('$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($oldRan))','ran')")))
    $old.commandLine=Get-RooIndustriesBulkCommandLine $old
    $oldPlan=Join-Path $work 'old-plan.json';$oldResult=$preview|ConvertTo-Json -Depth 32|ConvertFrom-Json;$oldResult.data.entries=@($old)
    $oldResult.data.PSObject.Properties.Remove('fixtureRoot')
    Write-RooIndustriesOperationJson $oldResult $oldPlan
    $oldHash=(Get-FileHash -LiteralPath $oldPlan).Hash;$oldJournal=Join-Path $work 'old-journal.json'
    $review=(& (Join-Path $PSScriptRoot 'Invoke-BulkUninstall.ps1') -Action Apply -InputPath $oldPlan -ReviewSha256 $oldHash -JournalPath $oldJournal)|Out-String|ConvertFrom-Json
    $apply=(& (Join-Path $PSScriptRoot 'Invoke-BulkUninstall.ps1') -Action Apply -InputPath $oldPlan -ReviewSha256 $oldHash -JournalPath $oldJournal -ConfirmApply -ManualReviewApproved)|Out-String|ConvertFrom-Json
    $state=Invoke-QueueEntry $old
    $earlier='This removal list was reviewed by an earlier version of the app. Choose the apps again to review it with this version.'
    Assert ($review.status -eq 'preview' -and $apply.status -eq 'failed' -and $apply.errors[0].message -ceq $earlier -and -not (Test-Path -LiteralPath $oldJournal) -and $state.state -eq 'failed-before-start' -and $state.error -ceq $earlier -and -not (Test-Path -LiteralPath $oldRan) -and -not (Test-Path -LiteralPath $removed)) 'A saved plan with an encoded package removal command still opens for review, but Apply refuses it before anything is written or run'
    $oldState=[pscustomobject]@{entryId=$old.entryId;appId=$old.appId;state='needs-reconciliation';attemptCount=1;invocation=$null;outcome=$null;error=$null;registrationAbsent=$false;updatedAtUtc=Get-RooIndustriesUtcStamp}
    Set-StrictMode -Version Latest
    function Get-QueueDataRoot {param([switch]$Protected) $work}
    Set-Alias Get-RooIndustriesLocalDataRoot Get-QueueDataRoot
    $legacy=[pscustomobject]@{schemaVersion=1;kind='bulk-uninstall-journal';status='needs-reconciliation';reviewSha256=$oldHash;plan=$oldResult.data;entries=@($oldState);bootTimeUtc=Get-RooIndustriesBulkBootTime;updatedAtUtc=Get-RooIndustriesUtcStamp}
    Write-RooIndustriesOperationJson $legacy $oldJournal
    $status=(& (Join-Path $PSScriptRoot 'Invoke-BulkUninstall.ps1') -Action Status -JournalPath $oldJournal)|Out-String|ConvertFrom-Json
    $check=(& (Join-Path $PSScriptRoot 'Invoke-BulkUninstall.ps1') -Action Reconcile -JournalPath $oldJournal -ConfirmApply)|Out-String|ConvertFrom-Json
    Assert ($status.status -eq 'needs-reconciliation' -and $check.status -eq 'needs-reconciliation' -and -not $check.errors.Count -and $check.data.entries[0].attemptCount -eq 1 -and -not (Test-Path -LiteralPath $oldRan)) 'A journal an earlier version wrote for such a plan still reports and checks its removal without running anything'
    Write-RooIndustriesOperationJson $legacy $oldJournal
    $claim=Get-RooIndustriesBulkClaimPath $old
    if(-not (Test-RooIndustriesCleanupPathWithin $claim $work)){throw 'The package claim must stay in the test folder.'}
    Write-RooIndustriesOperationJson @{queueId=$legacy.plan.queueId;entryId=$old.entryId;journalPath=$oldJournal} $claim
    $dismiss=(& (Join-Path $PSScriptRoot 'Invoke-BulkUninstall.ps1') -Action Dismiss -JournalPath $oldJournal -ConfirmApply)|Out-String|ConvertFrom-Json
    Assert ($dismiss.status -eq 'dismissed' -and $check.data.claimRoot -ceq '' -and $dismiss.data.claimRoot -ceq '' -and -not (Test-Path -LiteralPath $claim)) 'Checking and dismissing an older list use the default claim folder and release its claim in the test folder'
    $oldResult.data.entries=@(New-QueueEntry)
    Write-RooIndustriesOperationJson $oldResult $oldPlan
    $legacy.reviewSha256=(Get-FileHash -LiteralPath $oldPlan).Hash
    $legacy.status='ready';$oldState.state='pending';$oldState.attemptCount=0
    Write-RooIndustriesOperationJson $legacy $oldJournal
    [IO.File]::WriteAllText($removed,'removed')
    $resume=(& (Join-Path $PSScriptRoot 'Invoke-BulkUninstall.ps1') -Action Apply -InputPath $oldPlan -ReviewSha256 $legacy.reviewSha256 -JournalPath $oldJournal -ConfirmApply -ManualReviewApproved)|Out-String|ConvertFrom-Json
    Assert ($resume.status -eq 'cleanup-review-required' -and $resume.data.claimRoot -ceq '' -and $resume.data.entries[0].state -eq 'already-absent' -and -not (Test-Path -LiteralPath $received)) 'An older journal with a reviewed script resumes and skips an absent package without launching its remover'
} finally {
    Remove-Item -LiteralPath Env:ROO_INDUSTRIES_APPX_USER_SID,Env:ROO_INDUSTRIES_APPX_PACKAGE -ErrorAction SilentlyContinue
    if(Test-Path -LiteralPath $work){Remove-Item -LiteralPath $work -Recurse -Force}
}
Assert (-not (Test-Path -LiteralPath $work)) 'The package queue fixtures are removed'
