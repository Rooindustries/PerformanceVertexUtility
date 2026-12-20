param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:ROO_INDUSTRIES_DOTNET_EXE=$DotNetPath
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-exclusion-host-'+[Guid]::NewGuid().ToString('N'))
$source=Join-Path $root 'source\backend'
$scripts=Join-Path $source 'scripts'
$dataFolder=Join-Path $root 'data'
$policy=Join-Path $dataFolder 'cleanup-exclusions.json'
$command=Join-Path $scripts 'Invoke-CleanupExclusions.ps1'
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};Write-Output ('PASS '+$Message)}
$savedEnvironment=Save-RooIndustriesEnvironment 'ROO_INDUSTRIES_TEST_DATA_ROOT'
try {
    Start-RooIndustriesFixtureGuard -Folders @($root)
    New-RooIndustriesFixtureFolder $root
    [IO.Directory]::CreateDirectory($source)|Out-Null
    $backend=Split-Path $PSScriptRoot -Parent
    foreach($folder in 'scripts','profiles','uninstall'){
        Copy-Item -LiteralPath (Join-Path $backend $folder) -Destination (Join-Path $source $folder) -Recurse
    }
    $publication=Join-Path $PSScriptRoot '..\native\Storage\RooIndustriesPublication.cs'
    Copy-Item -LiteralPath $publication -Destination (Join-Path $source 'scripts')
    $project=Join-Path $backend 'native\Optimizer.Host\Optimizer.Host.csproj'
    $hostOutput=Join-Path $source 'bin\optimizer'
    & $DotNetPath publish $project -c Release -r win-x64 --self-contained true -p:GovernorTestHooks=true -o $hostOutput|Out-Null
    if($LASTEXITCODE -ne 0){throw 'Cleanup host build failed'}
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$dataFolder
    $original=(& $command -Action Status -DotNetPath $DotNetPath)|ConvertFrom-Json
    $target=Join-Path $root 'sample\keep'
    [IO.Directory]::CreateDirectory($target)|Out-Null
    $sentinel=Join-Path $target 'data.txt'
    [IO.File]::WriteAllText($sentinel,'independent legacy sentinel')
    $exclusionInput=Join-Path $root 'exclusions.json'
    $exclusions=@{paths=@($original.data.exclusions.paths)+@($sentinel);registry=@($original.data.exclusions.registry)}
    Write-RooIndustriesOperationJson $exclusions $exclusionInput
    $unconfirmed=$false
    try {& $command -Action Save -InputPath $exclusionInput -DotNetPath $DotNetPath|Out-Null} catch {if($_.Exception.Message -notlike '*Confirm the new cleanup exclusion list*'){throw};$unconfirmed=$true}
    Assert $unconfirmed 'Public exclusion updates require explicit confirmation'
    $saved=(& $command -Action Save -InputPath $exclusionInput -ExpectedRevision $original.data.revision -DotNetPath $DotNetPath -ConfirmApply)|ConvertFrom-Json
    $ownedRevision=[string]$saved.data.revision
    Assert ($saved.data.exclusions.paths -contains $sentinel) 'The public command persists the requested exclusion'
    $stale=$false
    try {& $command -Action Save -InputPath $exclusionInput -ExpectedRevision $original.data.revision -DotNetPath $DotNetPath -ConfirmApply|Out-Null}
    catch {if($_.Exception.Message -notlike '*Cleanup exclusions changed*'){throw};$stale=$true}
    Assert ($stale -and (Get-FileHash $policy).Hash -eq $ownedRevision) 'A stale public writer cannot replace the current list'
    $temporary=New-RooIndustriesTemporaryPath $policy
    [IO.File]::Move($policy,$temporary)
    [IO.File]::SetLastWriteTimeUtc($temporary,[DateTime]::UtcNow.AddMinutes(1))
    $finishing=$false
    try {& $command -Action Save -InputPath $exclusionInput -ExpectedRevision $ownedRevision -DotNetPath $DotNetPath -ConfirmApply|Out-Null}
    catch {if($_.Exception.Message -notlike '*still finishing*'){throw};$finishing=$true}
    Assert ($finishing -and -not(Test-Path -LiteralPath $policy) -and (Get-FileHash $temporary).Hash -eq $ownedRevision) 'Save waits for a recent complete exclusion list without replacing it'
    [IO.File]::SetLastWriteTimeUtc($temporary,[DateTime]::UtcNow.AddMinutes(-1))
    $request=@{schemaVersion=1;repoRoot=(Split-Path $source -Parent);ownedRead=$true}|ConvertTo-Json -Compress
    $reply=@($request|& $DotNetPath (Join-Path $hostOutput 'Optimizer.Host.dll') 'cleanup-exclusions-status' '-') -join "`n"
    $recovered=($reply|ConvertFrom-Json).data
    Assert ($recovered.revision -eq $ownedRevision -and $recovered.exclusions.paths -contains $sentinel -and
        (Test-Path -LiteralPath $temporary) -and -not(Test-Path -LiteralPath $policy)) 'Read-only status shows the interrupted save and its revision without publishing it'
    $additional=Join-Path $root 'retained'
    Write-RooIndustriesOperationJson @{paths=@($sentinel,$additional);registry=@()} $exclusionInput
    $updated=(& $command -Action Save -InputPath $exclusionInput -ExpectedRevision $recovered.revision -DotNetPath $DotNetPath -ConfirmApply)|ConvertFrom-Json
    $current=(& $command -Action Status -DotNetPath $DotNetPath)|ConvertFrom-Json
    Assert ($updated.data.revision -ne $ownedRevision -and $current.data.revision -eq $updated.data.revision -and
        $current.data.exclusions.paths.Count -eq 2 -and $current.data.exclusions.paths -contains $sentinel -and
        $current.data.exclusions.paths -contains $additional) 'A confirmed save replaces the interrupted list using the revision shown'
    $denied=$false
    try {& $command -Action Check -FileTarget @($target) -DotNetPath $DotNetPath|Out-Null}
    catch {if($_.Exception.Message -notlike '*Excluded path:*'){throw};$denied=$true}
    Assert $denied 'Public target checks protect a directory containing an excluded file'
    $allowed=(& $command -Action Check -FileTarget @($target+'-different') -DotNetPath $DotNetPath)|ConvertFrom-Json
    Assert ($allowed.data.allowed -eq $true) 'A distinct sibling prefix remains eligible'

    $officialPath=Join-Path $root 'official.json'
    $manifestPath=Join-Path $root 'manifest.json'
    $scanPath=Join-Path $root 'scan.json'
    $item=@{itemId='folder';type='folder';target=$target;protected=$false;defaultSelected=$true}
    Write-RooIndustriesOperationJson @{status='preview';commands=@(@{appId='fixture:exclusion';executable=$null;blocked=$false;protected=$false;reviewRequired=$false});errors=@()} $officialPath
    Write-RooIndustriesOperationJson @{appId='fixture:exclusion';manifestId='fixture-exclusion';items=@($item);errors=@()} $manifestPath
    Write-RooIndustriesOperationJson @{appId='fixture:exclusion';scanId='fixture-scan';items=@($item);errors=@()} $scanPath
    $manifest=(& (Join-Path $scripts 'New-CleanupDeletionManifest.ps1') -ScanPath $scanPath -ItemId @('folder') -FixtureDataRoot $dataFolder -AllowFixtureExecution)|ConvertFrom-Json
    Assert (@($manifest.errors).Count -eq 1 -and $manifest.errors[0].message -like '*Excluded path:*') 'Legacy manifest creation respects native cleanup exclusions'
    $arguments=@{OfficialPreviewPath=$officialPath;CleanupManifestPath=$manifestPath;ApprovedAppId='fixture:exclusion';ExecutorMode='Real';
        OfficialPreviewSha256=(Get-FileHash $officialPath).Hash;CleanupManifestSha256=(Get-FileHash $manifestPath).Hash;
        ExactTargetAllowlist=@($target);BackupRoot=(Join-Path $root 'backup');RollbackManifestPath=(Join-Path $root 'backup\journal.json');DataRoot=$dataFolder;
        ConfirmApply=$true;OfficialUninstallCommandApproved=$true;CleanupDeletionManifestApproved=$true;UserApproved=$true;AllowRealSystemExecution=$true}
    $blocked=(& (Join-Path $scripts 'Invoke-UninstallCleanupApplyPackage.ps1') @arguments)|ConvertFrom-Json
    Assert ($blocked.status -eq 'failed' -and $blocked.dryRun -and $blocked.errors[0].message -like '*Excluded path:*' -and
        [IO.File]::ReadAllText($sentinel) -eq 'independent legacy sentinel' -and -not(Test-Path $arguments.RollbackManifestPath)) 'Legacy execution cannot bypass the current exclusion list'
    $empty=Join-Path $root 'roo-industries-no-policy'
    New-RooIndustriesFixtureFolder $empty
    $crossed=$arguments.Clone()
    $crossed.DataRoot=Join-Path $empty 'data'
    $crossed.BackupRoot=Join-Path $empty 'backup'
    $crossed.RollbackManifestPath=Join-Path $empty 'journal.json'
    $blocked=(& (Join-Path $scripts 'Invoke-UninstallCleanupApplyPackage.ps1') @crossed)|ConvertFrom-Json
    $destination=Join-Path $empty 'restored.txt'
    $restorePath=Join-Path $root 'restore.json'
    Write-RooIndustriesOperationJson @{realSystemRollback=$true;backupRoot=$target;exactTargetAllowlist=@($destination);fileBackups=@(@{source=$destination;backupPath=$sentinel;type='file';copied=$true})} $restorePath
    $markerKey='Software\RooIndustriesExclusionFixture-'+[guid]::NewGuid().ToString('N')
    $restore=(& (Join-Path $scripts 'Restore-UninstallCleanupExecution.ps1') -RollbackManifestPath $restorePath -AllowDisposableFixtureApply -FixtureMarkerKey $markerKey)|ConvertFrom-Json
    Assert ($blocked.status -eq 'failed' -and $blocked.dryRun -and $blocked.errors[0].message -like '*same test fixture*' -and
        $restore.status -eq 'failed' -and $restore.dryRun -and $restore.errors[0].message -like '*crosses into another test fixture*' -and -not(Test-Path -LiteralPath $destination) -and
        [IO.File]::ReadAllText($sentinel) -eq 'independent legacy sentinel' -and -not(Test-Path $crossed.RollbackManifestPath)) 'Another fixture cannot bypass exclusions or receive restored files'
    $canary=Join-Path $root 'canary';New-RooIndustriesAdminCanary $canary
    $linked=Join-Path $root 'sample\linked';New-RooIndustriesJunction $linked $canary
    $other=Join-Path $root 'sample\other';[IO.Directory]::CreateDirectory($other)|Out-Null;[IO.File]::WriteAllText((Join-Path $other 'data.txt'),'other')
    Write-RooIndustriesOperationJson @{appId='fixture:exclusion';manifestId='fixture-linked';items=@(@{itemId='linked';type='folder';target=$linked;protected=$false},@{itemId='other';type='folder';target=$other;protected=$false});errors=@()} $manifestPath
    $arguments.CleanupManifestSha256=(Get-FileHash $manifestPath).Hash;$arguments.ExactTargetAllowlist=@($linked,$other)
    $arguments.BackupRoot=Join-Path $root 'backup-linked';$arguments.RollbackManifestPath=Join-Path $root 'backup-linked\journal.json'
    $linkedRun=(& (Join-Path $scripts 'Invoke-UninstallCleanupApplyPackage.ps1') @arguments)|ConvertFrom-Json
    Assert ($linkedRun.status -eq 'success' -and @($linkedRun.skipped).Count -eq 1 -and $linkedRun.skipped[0].target -eq $linked -and -not(Test-Path -LiteralPath $other) -and (Test-RooIndustriesAdminCanary $canary)) 'With exclusions saved, a linked leftover is named as left in place and the other leftovers are removed'
} finally {
    Restore-RooIndustriesEnvironment $savedEnvironment
    Remove-RooIndustriesFixtureLinks $root
    if(Test-Path $root){Remove-Item -LiteralPath $root -Recurse -Force}
}
Assert (-not(Test-Path $root)) 'Exclusion validation removes its fixture and its exclusion list'
