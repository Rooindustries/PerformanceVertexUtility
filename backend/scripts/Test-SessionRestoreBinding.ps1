$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')

$failures = New-Object System.Collections.Generic.List[string]
$passes = New-Object System.Collections.Generic.List[string]
function Add-Check([bool]$Condition, [string]$Pass, [string]$Fail) {
    if ($Condition) { $passes.Add($Pass) | Out-Null; Write-Host "PASS $Pass" }
    else { $failures.Add($Fail) | Out-Null; Write-Host "FAIL $Fail" }
}
function Write-Json([string]$Path, [object]$Value) {
    [IO.Directory]::CreateDirectory((Split-Path $Path -Parent)) | Out-Null
    [IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Depth 16), (New-Object Text.UTF8Encoding $true))
}
function Invoke-Stop([string]$Script, [string]$SessionId, [string]$SessionPath, [string]$BackupPath, [string]$OutputPath, [switch]$Confirm, [string]$StateRoot = '') {
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script, '-OutputPath', $OutputPath)
    foreach ($pair in @(@('-SessionId', $SessionId), @('-SessionPath', $SessionPath), @('-BackupPath', $BackupPath), @('-StateRoot', $StateRoot))) { if ($pair[1]) { $arguments += $pair } }
    if ($Confirm) { $arguments += '-ConfirmApply' }
    & powershell.exe @arguments | Out-Null
    $exitCode = $LASTEXITCODE
    $json = if (Test-Path -LiteralPath $OutputPath) { Get-Content -LiteralPath $OutputPath -Raw | ConvertFrom-Json } else { $null }
    return [pscustomobject]@{ ExitCode = $exitCode; Json = $json }
}
function Invoke-InProcess([string]$Name, [hashtable]$Arguments) {
    $output = Join-Path $tempRoot ([guid]::NewGuid().ToString('N') + '.json')
    try { & (Join-Path $PSScriptRoot $Name) @Arguments -OutputPath $output | Out-Null } catch { if (-not (Test-Path -LiteralPath $output)) { Add-Check $false '' "$Name stopped without writing its result: $($_.Exception.Message)" } }
    if (Test-Path -LiteralPath $output) { return Get-Content -LiteralPath $output -Raw | ConvertFrom-Json }
    return $null
}
function Test-Refused([object]$Json) { return [string]$Json.errors[0].message -clike 'STATE_ID_NOT_SEGMENT:*' }
function Test-Mismatch([object]$Json) { return [string]$Json.errors[0].message -clike 'STATE_ID_MISMATCH:*' }
function Get-Bytes([string]$Path) { return [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path)) }
function Test-SamePath([string]$Left, [string]$Right) { return $Left -ne '' -and $Right -ne '' -and [string]::Equals([IO.Path]::GetFullPath($Left), [IO.Path]::GetFullPath($Right), [StringComparison]::OrdinalIgnoreCase) }
function Add-RouteCheck([string]$Name, [bool]$Refused, [bool]$Reached, [string]$Effect) {
    if ($Refused -and -not $Reached) { Add-Check $true $Name '' }
    elseif ($Reached) { Add-Check $false '' "REACHED $Name`: $Effect" }
    else { Add-Check $false '' "UNREACHED $Name`: neither refused by name nor reached its join" }
}
function New-SessionFixture([string]$Root, [string]$Kind, [string]$SessionId, [string]$ProfileId) {
    $directory = Join-Path $Root $SessionId
    $sessionPath = Join-Path $directory 'session.json'
    $backupPath = Join-Path $directory 'backup.json'
    $actionId = if ($Kind -eq 'game') { 'performance.gameTune.startSession' } else { 'performance.governor.startSession' }
    Write-Json $backupPath ([pscustomobject]@{
        schemaVersion = 1; backupId = "$Kind-$SessionId-backup"; actionId = $actionId
        sessionId = $SessionId; profileId = $ProfileId; dryRun = $false; snapshots = @()
    })
    Write-Json $sessionPath ([pscustomobject]@{
        schemaVersion = 1; sessionId = $SessionId; profileId = $ProfileId; dryRun = $false
        sessionStatus = 'completed'; status = 'completed'; sessionPath = $sessionPath
        backupManifestPath = $backupPath; restorable = $true; restoredItems = @(); skippedItems = @(); activeRestraints = @(); activeApplications = @(); completedAtUtc = $null
    })
    return [pscustomobject]@{ SessionId = $SessionId; ProfileId = $ProfileId; SessionPath = $sessionPath; BackupPath = $backupPath }
}
function New-InterruptedFixture([string]$Root, [string]$SessionId) {
    $record = New-SessionFixture $Root 'game' $SessionId "$SessionId-profile"
    $interrupted = Get-Content -LiteralPath $record.SessionPath -Raw | ConvertFrom-Json
    $interrupted | Add-Member -Force -NotePropertyMembers @{ recoverWhenOwnerEnds = $true; ownerProcessId = 2147483646; ownerStartTimeUtc = '2000-01-01T00:00:00Z'; logs = @(); errors = @() }
    Write-Json $record.SessionPath $interrupted
    return $record
}

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$stateRoot = Join-Path $repoRoot 'backend\state'
$stateBefore = if (Test-Path -LiteralPath $stateRoot) { @(Get-ChildItem -LiteralPath $stateRoot -Force -Recurse).Count } else { 0 }
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-session-binding-' + [guid]::NewGuid().ToString('N'))
$unreadable = Join-Path $tempRoot 'cleanup-name-before-read\unreadable'
$fixture = $null
$junctions = New-Object System.Collections.Generic.List[string]
try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    foreach ($kind in @('game', 'governor')) {
        $script = Join-Path $PSScriptRoot $(if ($kind -eq 'game') { 'Stop-GameTuneSession.ps1' } else { 'Stop-ProcessGovernorSession.ps1' })
        $a = New-SessionFixture $tempRoot $kind "$kind-a" "$kind-profile-a"
        $b = New-SessionFixture $tempRoot $kind "$kind-b" "$kind-profile-b"
        $aSessionHash = (Get-FileHash -LiteralPath $a.SessionPath -Algorithm SHA256).Hash
        $bSessionHash = (Get-FileHash -LiteralPath $b.SessionPath -Algorithm SHA256).Hash

        $matchedOutput = Join-Path $tempRoot "$kind-matched.json"
        $matched = Invoke-Stop $script $a.SessionId $a.SessionPath $a.BackupPath $matchedOutput
        Add-Check ($matched.ExitCode -eq 0 -and $matched.Json.status -eq 'preview' -and $matched.Json.sessionId -ceq $a.SessionId -and [string]::Equals([IO.Path]::GetFullPath($matched.Json.sessionPath), [IO.Path]::GetFullPath($a.SessionPath), [StringComparison]::OrdinalIgnoreCase) -and [string]::Equals([IO.Path]::GetFullPath($matched.Json.backupManifestPath), [IO.Path]::GetFullPath($a.BackupPath), [StringComparison]::OrdinalIgnoreCase)) "$kind restore preview retains exact session and backup identity" "$kind restore preview lost its exact session/backup identity"

        $mismatchOutput = Join-Path $tempRoot "$kind-mismatch.json"
        $mismatch = Invoke-Stop $script $b.SessionId $b.SessionPath $a.BackupPath $mismatchOutput
        Add-Check ($mismatch.ExitCode -ne 0 -and $mismatch.Json.status -eq 'failed' -and $mismatch.Json.errors[0].blocking -eq $true -and (Get-FileHash -LiteralPath $a.SessionPath -Algorithm SHA256).Hash -eq $aSessionHash -and (Get-FileHash -LiteralPath $b.SessionPath -Algorithm SHA256).Hash -eq $bSessionHash) "$kind restore rejects cross-session backup binding without changing either session" "$kind restore accepted or mutated a cross-session backup binding"

        $idMismatchOutput = Join-Path $tempRoot "$kind-id-mismatch.json"
        $idMismatch = Invoke-Stop $script $b.SessionId $a.SessionPath $a.BackupPath $idMismatchOutput
        Add-Check ($idMismatch.ExitCode -ne 0 -and $idMismatch.Json.status -eq 'failed' -and (Get-FileHash -LiteralPath $a.SessionPath -Algorithm SHA256).Hash -eq $aSessionHash) "$kind restore rejects a SessionId that disagrees with SessionPath and backup" "$kind restore accepted a mismatched SessionId"
        $backupBytes = [IO.File]::ReadAllBytes($a.BackupPath)
        foreach ($invalid in @('wrong-action','dry-run','missing-dry-run')) {
            $changedBackup = Get-Content -LiteralPath $a.BackupPath -Raw | ConvertFrom-Json
            if ($invalid -eq 'wrong-action') { $changedBackup.actionId = 'performance.applyProfile' }
            elseif ($invalid -eq 'dry-run') { $changedBackup.dryRun = $true }
            else { $changedBackup.PSObject.Properties.Remove('dryRun') }
            Write-Json $a.BackupPath $changedBackup
            $invalidResult = Invoke-Stop $script $a.SessionId $a.SessionPath $a.BackupPath (Join-Path $tempRoot "$kind-$invalid.json") -Confirm
            Add-Check ($invalidResult.ExitCode -ne 0 -and $invalidResult.Json.status -eq 'failed' -and (Get-FileHash -LiteralPath $a.SessionPath -Algorithm SHA256).Hash -eq $aSessionHash) "$kind rejects $invalid backup before updating the session" "$kind accepted $invalid backup"
            [IO.File]::WriteAllBytes($a.BackupPath, $backupBytes)
        }
        $retry = New-SessionFixture $tempRoot $kind "$kind-retry" "$kind-retry-profile"
        $retryBackup = Get-Content -LiteralPath $retry.BackupPath -Raw | ConvertFrom-Json
        $retryBackup.snapshots = @([pscustomobject]@{ processId=2147483646; processName='RooIndustriesAbsentSessionFixture'; executablePath=(Join-Path $tempRoot 'never-created.exe'); originalPriorityClass='Normal'; processStartTimeUtc='2000-01-01T00:00:00Z'; capturedAtUtc='2000-01-01T00:01:00Z' })
        Write-Json $retry.BackupPath $retryBackup
        $failedRestore = Invoke-Stop $script $retry.SessionId $retry.SessionPath $retry.BackupPath (Join-Path $tempRoot "$kind-incomplete.json") -Confirm
        $retrySaved = Get-Content -LiteralPath $retry.SessionPath -Raw | ConvertFrom-Json
        Add-Check ($failedRestore.Json.result.status -eq 'rolledBack' -and -not $failedRestore.Json.restorable -and -not $retrySaved.restorable -and $failedRestore.Json.result.changedItems.Count -eq 0 -and @($failedRestore.Json.skippedItems | Where-Object { $_.outcome -eq 'alreadyClosed' }).Count -eq 1) "$kind restore of an app that already closed finishes without changing a process" "$kind restore of an app that already closed did not finish"
        $runner = Get-Process -Id $PID
        $unverified = New-SessionFixture $tempRoot $kind "$kind-unverified" "$kind-unverified-profile"
        $unverifiedBackup = Get-Content -LiteralPath $unverified.BackupPath -Raw | ConvertFrom-Json
        $unverifiedBackup.snapshots = @([pscustomobject]@{ processId=$PID; processName=$runner.ProcessName; executablePath=$runner.Path; originalPriorityClass='Normal'; processStartTimeUtc='not-recorded'; capturedAtUtc=[DateTime]::UtcNow.ToString('o') })
        Write-Json $unverified.BackupPath $unverifiedBackup
        $priorityBefore = [string]$runner.PriorityClass
        $unverifiedRestore = Invoke-Stop $script $unverified.SessionId $unverified.SessionPath $unverified.BackupPath (Join-Path $tempRoot "$kind-unverified.json") -Confirm
        $unverifiedSaved = Get-Content -LiteralPath $unverified.SessionPath -Raw | ConvertFrom-Json
        $runner.Refresh()
        Add-Check ($unverifiedRestore.Json.status -eq 'failed' -and $unverifiedRestore.Json.errors[0].message -like '*backup.json*' -and $unverifiedRestore.Json.restorable -and $unverifiedSaved.restorable -and $unverifiedRestore.Json.changedItems.Count -eq 0 -and [string]$runner.PriorityClass -eq $priorityBefore) "$kind incomplete restore of a running app it can't verify keeps its recovery record without changing it" "$kind incomplete restore of an unverified running app discarded recovery evidence or changed it"
        $confirmedOutput = Join-Path $tempRoot "$kind-confirmed.json"
        $confirmed = Invoke-Stop $script $a.SessionId $a.SessionPath $a.BackupPath $confirmedOutput -Confirm
        $saved = Get-Content -LiteralPath $a.SessionPath -Raw | ConvertFrom-Json
        Add-Check ($confirmed.ExitCode -eq 0 -and -not $confirmed.Json.dryRun -and $confirmed.Json.result.status -eq 'rolledBack' -and $confirmed.Json.sessionPath -eq $a.SessionPath -and -not $saved.restorable -and $saved.status -eq 'completed') "$kind confirmed empty restore updates the exact session record" "$kind confirmed empty restore failed to update its session record"
        $twin = New-SessionFixture $tempRoot $kind "$kind-profile-twin" "$kind-twin-profile"
        $twinSession = Get-Content -LiteralPath $twin.SessionPath -Raw | ConvertFrom-Json
        $twinSession.profileId = "$kind-twin-profile$([char]0xAD)"
        Write-Json $twin.SessionPath $twinSession
        $twinBytes = Get-Bytes $twin.SessionPath
        $twinStop = Invoke-Stop $script $twin.SessionId $twin.SessionPath $twin.BackupPath (Join-Path $tempRoot "$kind-profile-twin.json") -Confirm
        Add-RouteCheck "$kind restore refuses a session whose profile id differs from its backup's only by an ignorable character" ($twinStop.ExitCode -ne 0 -and [string]$twinStop.Json.errors[0].message -clike '*session and backup identity do not match*') ((Get-Bytes $twin.SessionPath) -cne $twinBytes) 'the session record was rewritten'
        $bare = New-SessionFixture $tempRoot $kind "$kind-no-profile" "$kind-no-profile"
        foreach ($path in $bare.SessionPath, $bare.BackupPath) {
            $record = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $record.PSObject.Properties.Remove('profileId')
            Write-Json $path $record
        }
        $bareBytes = Get-Bytes $bare.SessionPath
        $bareStop = Invoke-Stop $script $bare.SessionId $bare.SessionPath $bare.BackupPath (Join-Path $tempRoot "$kind-no-profile.json") -Confirm
        Add-RouteCheck "$kind restore refuses a session and backup that both leave out the profile id" ($bareStop.ExitCode -ne 0 -and [string]$bareStop.Json.errors[0].message -clike '*backup identity is incomplete*') ((Get-Bytes $bare.SessionPath) -cne $bareBytes) 'the session record was rewritten'

        $stateFolder = Join-Path $tempRoot "$kind-state"
        $crafted = New-SessionFixture (Join-Path $stateFolder $(if ($kind -eq 'game') { 'game-tune-sessions' } else { 'process-governor-sessions' })) $kind "$kind-crafted" "$kind-crafted-profile"
        $outsideId = "..\..\$kind-outside."
        $outsideSession = Join-Path $tempRoot "$kind-outside\session.json"
        $craftedBackup = Get-Content -LiteralPath $crafted.BackupPath -Raw | ConvertFrom-Json
        $craftedBackup.sessionId = $outsideId
        Write-Json $crafted.BackupPath $craftedBackup
        $decoy = Get-Content -LiteralPath $crafted.SessionPath -Raw | ConvertFrom-Json
        $decoy.sessionId = $outsideId
        $decoy.sessionPath = ''
        Write-Json $outsideSession $decoy
        $outsideHash = (Get-FileHash -LiteralPath $outsideSession -Algorithm SHA256).Hash
        $escape = Invoke-Stop $script '' '' $crafted.BackupPath (Join-Path $tempRoot "$kind-outside.json") -Confirm -StateRoot $stateFolder
        $rewritten = (Get-FileHash -LiteralPath $outsideSession -Algorithm SHA256).Hash -ne $outsideHash -or (Test-Path -LiteralPath (Join-Path $tempRoot "$kind-outside\events.jsonl"))
        Add-RouteCheck "$kind restore refuses a saved session id that is not one folder name" ($escape.ExitCode -ne 0 -and (Test-Refused $escape.Json)) $rewritten 'the session outside its state folder was rewritten'
        foreach ($saved in @('', ' ')) {
            $blankSaved = New-SessionFixture (Join-Path $stateFolder 'blank-saved') $kind "$kind-blank-saved" "$kind-blank-profile"
            $blankBackup = Get-Content -LiteralPath $blankSaved.BackupPath -Raw | ConvertFrom-Json
            $blankBackup.sessionId = $saved
            Write-Json $blankSaved.BackupPath $blankBackup
            $savedResult = Invoke-InProcess (Split-Path $script -Leaf) @{ BackupPath = $blankSaved.BackupPath; StateRoot = $stateFolder }
            Add-RouteCheck "$kind restore refuses a saved $(if ($saved) { 'blank' } else { 'empty' }) session id by name" (Test-Refused $savedResult) ([string]$savedResult.errors[0].message -clike '*identity is incomplete*') 'refused with the older incomplete-identity message'
        }
    }
    $policyOutput = Join-Path $tempRoot 'policy-outside.json'
    Write-Json (Join-Path $tempRoot 'policy-outside\session.json') ([pscustomobject]@{ schemaVersion = 1; sessionId = '..\..\policy-outside.'; profileId = 'policy-profile'; sessionStatus = 'completed'; status = 'completed'; restorable = $true })
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Get-ProcessPolicySessionStatus.ps1') -SessionId '..\..\policy-outside.' -StateRoot (Join-Path $tempRoot 'policy-state') -OutputPath $policyOutput | Out-Null
    $policy = Get-Content -LiteralPath $policyOutput -Raw | ConvertFrom-Json
    Add-RouteCheck 'process policy status refuses a session id that is not one folder name' (Test-Refused $policy) ($policy.status -ne 'failed' -and (Test-SamePath ([string]$policy.sessionPath) (Join-Path $tempRoot 'policy-outside\session.json'))) "returned $($policy.status) $($policy.sessionPath)"

    $routes = @(
        @{ Status = 'Get-GameTuneSessionStatus.ps1'; Stop = 'Stop-GameTuneSession.ps1'; Folder = 'game-tune-sessions'; Kind = 'game' },
        @{ Status = 'Get-ProcessGovernorSessionStatus.ps1'; Stop = 'Stop-ProcessGovernorSession.ps1'; Folder = 'process-governor-sessions'; Kind = 'governor' },
        @{ Status = 'Get-ProcessPolicySessionStatus.ps1'; Stop = 'Stop-ProcessPolicySession.ps1'; Folder = 'process-policy-sessions'; Kind = 'governor' })
    foreach ($route in $routes) {
        $statusRoot = Join-Path $tempRoot ('selector-' + $route.Folder)
        $latest = New-SessionFixture (Join-Path $statusRoot $route.Folder) $route.Kind 'latest-session' 'latest-profile'
        $omitted = Invoke-InProcess $route.Status @{ StateRoot = $statusRoot }
        Add-Check ($omitted.sessionId -ceq 'latest-session' -and $omitted.status -eq 'restorable') "$($route.Status) keeps the latest session when no id is given" "$($route.Status) lost the latest session when no id was given: returned $($omitted.status) $($omitted.sessionId)"
        $foundRoot = Join-Path $tempRoot ('found-' + $route.Folder)
        $found = New-SessionFixture (Join-Path $foundRoot $route.Folder) $route.Kind 'found-session' 'found-profile'
        foreach ($path in $found.SessionPath, $found.BackupPath) {
            $record = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $record.sessionId = 'other-session'
            Write-Json $path $record
        }
        $foundBytes = (Get-Bytes $found.SessionPath) + (Get-Bytes $found.BackupPath)
        $foundStatus = Invoke-InProcess $route.Status @{ StateRoot = $foundRoot }
        Add-RouteCheck "$($route.Status) refuses the latest session when its saved id is not its folder's name" (Test-Mismatch $foundStatus) ($null -ne $foundStatus -and $foundStatus.status -ne 'failed') "returned $($foundStatus.sessionId) from $($foundStatus.sessionPath)"
        foreach ($confirm in $false, $true) {
            $foundStop = Invoke-InProcess $route.Stop @{ StateRoot = $foundRoot; ConfirmApply = $confirm }
            $foundKept = (Get-Bytes $found.SessionPath) + (Get-Bytes $found.BackupPath) -ceq $foundBytes -and -not (Test-Path -LiteralPath (Join-Path (Split-Path $found.SessionPath -Parent) 'events.jsonl'))
            Add-RouteCheck "a $(if ($confirm) { 'confirmed' } else { 'preview' }) $($route.Stop) refuses the latest session when its saved id is not its folder's name and leaves its files as they were" ((Test-Mismatch $foundStop) -and $foundKept) (($null -ne $foundStop -and $foundStop.status -ne 'failed') -or -not $foundKept) "went ahead with $($foundStop.status) $($foundStop.sessionPath)"
        }
        $ignorable = New-SessionFixture (Join-Path $statusRoot $route.Folder) $route.Kind ([string][char]0xAD) 'latest-profile'
        foreach ($pair in @(@('', 'empty', $latest), @(' ', 'blank', $latest), @([string][char]0xAD, 'ignorable', $ignorable))) {
            $given = $pair[0]; $label = $pair[1]
            $blank = Invoke-InProcess $route.Status @{ SessionId = $given; StateRoot = $statusRoot }
            Add-RouteCheck "$($route.Status) refuses a supplied $label session id by name" (Test-Refused $blank) ($blank.status -eq 'restorable') "returned the session $($blank.sessionId)"
            foreach ($withBackup in @($false, $true)) {
                $arguments = @{ SessionId = $given; StateRoot = $statusRoot }
                if ($withBackup) { $arguments.BackupPath = $pair[2].BackupPath }
                $stop = Invoke-InProcess $route.Stop $arguments
                Add-RouteCheck "$($route.Stop) refuses a supplied $label session id by name $(if ($withBackup) { 'with' } else { 'without' }) a backup path" (Test-Refused $stop) ($null -ne $stop -and $stop.status -ne 'failed') "went ahead with $($stop.status) $($stop.sessionPath)"
            }
        }
        foreach ($form in @(@('other-session', 'another id'), @(('latest-session' + [char]0xAD), 'an id that differs only by a character a linguistic comparison ignores'))) {
            Write-Json (Join-Path $statusRoot "$($route.Folder)\$($form[0])\session.json") (Get-Content -LiteralPath $latest.SessionPath -Raw | ConvertFrom-Json)
            $alias = Invoke-InProcess $route.Status @{ SessionId = $form[0]; StateRoot = $statusRoot }
            Add-RouteCheck "$($route.Status) refuses a folder whose saved session has $($form[1])" (Test-Mismatch $alias) ($alias.status -eq 'restorable' -and $alias.sessionId -ceq 'latest-session') "returned another session's record $($alias.sessionPath)"
        }
        $aliasRecord = New-SessionFixture (Join-Path $statusRoot $route.Folder) $route.Kind 'alias-session' 'alias-profile'
        foreach ($path in $aliasRecord.SessionPath, $aliasRecord.BackupPath) {
            $record = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $record.sessionId = 'ALIAS-SESSION'
            Write-Json $path $record
        }
        $aliasRuns = @(@($route.Status, 'a supplied session id', @{ SessionId = 'ALIAS-SESSION'; StateRoot = $statusRoot }), @($route.Stop, 'a supplied session id', @{ SessionId = 'ALIAS-SESSION'; StateRoot = $statusRoot }))
        if ($route.Stop -ne 'Stop-ProcessPolicySession.ps1') { $aliasRuns += , @($route.Stop, 'the session id its backup saved', @{ BackupPath = $aliasRecord.BackupPath; StateRoot = $statusRoot }) }
        foreach ($run in $aliasRuns) {
            $aliasResult = Invoke-InProcess $run[0] $run[2]
            Add-RouteCheck "$($run[0]) refuses $($run[1]) that is another spelling of its folder's name" (Test-Refused $aliasResult) ($null -ne $aliasResult -and $aliasResult.status -ne 'failed') "went ahead with $($aliasResult.status) $($aliasResult.sessionPath)"
        }
        $linkTarget = New-SessionFixture (Join-Path $tempRoot "link-target-$($route.Folder)") $route.Kind 'link-session' 'link-profile'
        $junctions.Add((New-Item -ItemType Junction -Path (Join-Path $statusRoot "$($route.Folder)\link-session") -Target (Split-Path $linkTarget.SessionPath -Parent)).FullName)
        $recordTarget = New-SessionFixture (Join-Path $tempRoot "record-target-$($route.Folder)") $route.Kind 'record-session' 'record-profile'
        $recordFolder = New-Item -ItemType Directory -Path (Join-Path $statusRoot "$($route.Folder)\record-session") -Force
        try { New-Item -ItemType SymbolicLink -Path (Join-Path $recordFolder.FullName 'session.json') -Target $recordTarget.SessionPath | Out-Null } catch { Add-Check $false '' "The symbolic link record row for $($route.Status) needs an administrator shell: $($_.Exception.Message)" }
        foreach ($link in @(@($linkTarget, 'a session folder that is a junction to another folder'), @($recordTarget, 'a session record that is a symbolic link to another file'))) {
            $linkBytes = Get-Bytes $link[0].SessionPath
            $linkStatus = Invoke-InProcess $route.Status @{ SessionId = $link[0].SessionId; StateRoot = $statusRoot }
            $linkStop = Invoke-InProcess $route.Stop @{ SessionId = $link[0].SessionId; StateRoot = $statusRoot; ConfirmApply = $true }
            Add-RouteCheck "$($route.Status) and a confirmed $($route.Stop) refuse $($link[1]) and leave its target as it was" ((Test-Refused $linkStatus) -and (Test-Refused $linkStop)) (($null -ne $linkStatus -and $linkStatus.status -ne 'failed') -or (Get-Bytes $link[0].SessionPath) -cne $linkBytes) "read the session behind the link ($($linkStatus.status)) or rewrote it"
        }
        foreach ($name in 'backup.json', 'events.jsonl', 'outside') {
            $fileId = "$($name.Split('.')[0])-file-session"
            $fileSession = New-SessionFixture (Join-Path $statusRoot $route.Folder) $route.Kind $fileId 'file-profile'
            $fileTarget = New-SessionFixture (Join-Path $tempRoot "file-target-$($route.Folder)") $route.Kind $fileId 'file-profile'
            if ($name -eq 'outside') {
                $targetFile = $fileTarget.BackupPath
                $record = Get-Content -LiteralPath $fileSession.SessionPath -Raw | ConvertFrom-Json
                $record.backupManifestPath = $targetFile
                Write-Json $fileSession.SessionPath $record
                $label = 'a saved backup path outside its session folder'
            } else {
                $targetFile = Join-Path (Split-Path $fileTarget.SessionPath -Parent) $name
                if (-not (Test-Path -LiteralPath $targetFile)) { Set-Content -LiteralPath $targetFile -Value '{"message":"behind the link"}' -Encoding UTF8 }
                $linkPath = Join-Path (Split-Path $fileSession.SessionPath -Parent) $name
                Remove-Item -LiteralPath $linkPath -Force -ErrorAction SilentlyContinue
                try { New-Item -ItemType SymbolicLink -Path $linkPath -Target $targetFile | Out-Null } catch { Add-Check $false '' "The symbolic link $name row for $($route.Stop) needs an administrator shell: $($_.Exception.Message)" }
                $label = "a session $name that is a symbolic link to another file"
            }
            $targetBytes = Get-Bytes $targetFile
            $fileSessionBytes = Get-Bytes $fileSession.SessionPath
            if ($name -eq 'events.jsonl') {
                $fileStatus = Invoke-InProcess $route.Status @{ SessionId = $fileId; StateRoot = $statusRoot }
                Add-RouteCheck "$($route.Status) refuses $label" (Test-Refused $fileStatus) ($null -ne $fileStatus -and $fileStatus.status -ne 'failed') "read the events behind the link ($($fileStatus.status))"
            }
            $fileStop = Invoke-InProcess $route.Stop @{ SessionId = $fileId; StateRoot = $statusRoot; ConfirmApply = $true }
            $fileRefused = if ($name -eq 'outside') { Test-Mismatch $fileStop } else { Test-Refused $fileStop }
            $fileKept = (Get-Bytes $targetFile) -ceq $targetBytes -and (Get-Bytes $fileSession.SessionPath) -ceq $fileSessionBytes
            Add-RouteCheck "a confirmed $($route.Stop) refuses $label before changing anything and leaves the file it names and its session as they were" ($fileRefused -and $fileKept) (($null -ne $fileStop -and $fileStop.status -ne 'failed') -or -not $fileKept) "went ahead with $($fileStop.status) or changed $targetFile or its session"
        }
        if ($route.Stop -eq 'Stop-ProcessPolicySession.ps1') {
            foreach ($pair in @(@('policy-pair', 'sessionId', 'other-policy', 'holds another session id'), @('policy-profile-pair', 'profileId', "policy-pair-profile$([char]0xAD)", 'holds a profile id that differs only by an ignorable character'), @('policy-no-session', 'sessionId', $null, 'leaves out the session id'), @('policy-no-profile', 'profileId', $null, 'leaves out the profile id'), @('policy-no-profile-either', 'profileId', $null, 'leaves out the profile id as the session does', $true))) {
                $paired = New-SessionFixture (Join-Path $statusRoot $route.Folder) $route.Kind $pair[0] 'policy-pair-profile'
                foreach ($path in @($paired.BackupPath) + @($paired.SessionPath | Where-Object { $pair[4] })) {
                    $record = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
                    if ($null -eq $pair[2]) { $record.PSObject.Properties.Remove($pair[1]) } else { $record.($pair[1]) = $pair[2] }
                    Write-Json $path $record
                }
                $pairBytes = Get-Bytes $paired.SessionPath
                $pairStop = Invoke-InProcess $route.Stop @{ SessionId = $pair[0]; StateRoot = $statusRoot; ConfirmApply = $true }
                Add-RouteCheck "a confirmed $($route.Stop) refuses a backup its session names that $($pair[3])" ((Test-Mismatch $pairStop) -and (Get-Bytes $paired.SessionPath) -ceq $pairBytes) (($null -ne $pairStop -and $pairStop.status -ne 'failed') -or (Get-Bytes $paired.SessionPath) -cne $pairBytes) "went ahead with $($pairStop.status) $($pairStop.backupManifestPath)"
            }
        }
    }

    $global:RooIndustriesSwap = @{ Path = ''; At = 0; Seen = 0; Decoy = ''; InWrite = $false; Join = ''; Joined = '' }
    function global:Test-Path {
        $swap = $global:RooIndustriesSwap
        if ($swap.Join -and @($args | Where-Object { "$_".StartsWith($swap.Join, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) { $swap.Joined = "$($args[-1])"; throw 'START_JOIN_REACHED' }
        if ($swap.Path -and $args -contains $swap.Path) {
            $swap.Seen++
            if ($swap.Seen -eq $swap.At) { $swap.InWrite = @(Get-PSCallStack | Where-Object { $_.FunctionName -like 'Write-RooIndustries*JsonFile' }).Count -gt 0; Copy-Item -LiteralPath $swap.Decoy -Destination $swap.Path -Force }
        }
        Microsoft.PowerShell.Management\Test-Path @args
    }
    $orderRoutes = @(@('Get-GameTuneSessionStatus.ps1', 'game-tune-sessions', '', 'governor', $false), @('Get-ProcessGovernorSessionStatus.ps1', 'process-governor-sessions', '', 'governor', $false), @('Get-ProcessPolicySessionStatus.ps1', 'process-policy-sessions', '', 'governor', $false))
    foreach ($confirm in $false, $true) { $orderRoutes += @(@('Stop-ProcessPolicySession.ps1', 'process-policy-sessions', '', 'governor', $confirm), @('Stop-ProcessPolicySession.ps1', 'process-policy-sessions', ' to pair its backup', 'governor', $confirm)) }
    $orderRoutes += @(@('Stop-GameTuneSession.ps1', 'game-tune-sessions', '', 'game', $true), @('Stop-ProcessGovernorSession.ps1', 'process-governor-sessions', '', 'governor', $true))
    foreach ($route in $orderRoutes) {
        $orderRoot = Join-Path $tempRoot ('order-' + $route[0] + $route[2].Length + $route[4])
        $kept = New-SessionFixture (Join-Path $orderRoot $route[1]) $route[3] 'order-session' 'order-profile'
        $decoyRecord = Get-Content -LiteralPath $kept.SessionPath -Raw | ConvertFrom-Json
        $decoyRecord.sessionId = 'decoy-session'
        $decoyBackup = Join-Path $orderRoot 'decoy-backup.json'
        Copy-Item -LiteralPath $kept.BackupPath -Destination $decoyBackup
        $decoyRecord.backupManifestPath = if ($route[2]) { $kept.BackupPath } else { $decoyBackup }
        $decoyFile = Join-Path $orderRoot 'decoy-session.json'
        Write-Json $decoyFile $decoyRecord
        $decoyBytes = Get-Bytes $decoyFile
        $original = [IO.File]::ReadAllBytes($kept.SessionPath)
        $orders = @()
        $reads = 0
        for ($at = 0; $at -le $reads; $at++) {
            [IO.File]::WriteAllBytes($kept.SessionPath, $original)
            $global:RooIndustriesSwap.Path = $kept.SessionPath; $global:RooIndustriesSwap.At = $at; $global:RooIndustriesSwap.Seen = 0; $global:RooIndustriesSwap.InWrite = $false; $global:RooIndustriesSwap.Decoy = $decoyFile
            $json = Invoke-InProcess $route[0] @{ SessionId = 'order-session'; StateRoot = $orderRoot; ConfirmApply = $route[4] }
            $global:RooIndustriesSwap.Path = ''
            if ($at -eq 0) { $reads = $global:RooIndustriesSwap.Seen }
            $paired = [string]$json.errors[0].message -clike '*belongs to another session*'
            $untouched = $at -gt 0 -and (Get-Bytes $kept.SessionPath) -ceq $decoyBytes
            $saved = Get-Content -LiteralPath $kept.SessionPath -Raw | ConvertFrom-Json
            $own = [string]$saved.sessionId -ceq 'order-session' -and ($at -eq 0 -or $global:RooIndustriesSwap.InWrite)
            $restored = $at -gt 0 -or -not $route[4] -or ([string]$json.result.status -ceq 'rolledBack' -and $json.dryRun -eq $false -and $saved.restorable -eq $false)
            $orders += [pscustomobject]@{ At = $at; Refused = (Test-Mismatch $json) -and -not $paired -and $untouched; Kept = (Test-SamePath ([string]$json.backupManifestPath) $kept.BackupPath) -and ($own -or $untouched) -and $restored; Decoy = $paired -or (Test-SamePath ([string]$json.backupManifestPath) $decoyBackup) -or -not ($own -or $untouched) }
        }
        $checked = $reads -gt 0 -and $orders[0].Kept -and @($orders | Where-Object { -not ($_.Refused -or $_.Kept) }).Count -eq 0
        $decoyOrders = @($orders | Where-Object { $_.Decoy } | ForEach-Object { $_.At })
        Add-RouteCheck "$(if ($route[4]) { 'a confirmed ' })$($route[0]) uses only the session record it checked$($route[2]), whichever read the file changes before" $checked ($decoyOrders.Count -gt 0) "used or wrote over the replaced record when it changed before read $($decoyOrders -join ', ') of $reads"
    }
    $recoverOrderRoot = Join-Path $tempRoot 'order-recover'
    $null = New-InterruptedFixture (Join-Path $recoverOrderRoot 'game-tune-sessions') 'order-plain'
    $recoverKept = New-InterruptedFixture (Join-Path $recoverOrderRoot 'game-tune-sessions') 'order-session'
    $decoyRecord = Get-Content -LiteralPath $recoverKept.SessionPath -Raw | ConvertFrom-Json
    $decoyRecord.sessionId = 'decoy-session'
    $decoyFile = Join-Path $recoverOrderRoot 'decoy-session.json'
    Write-Json $decoyFile $decoyRecord
    $decoyBytes = Get-Bytes $decoyFile
    $original = [IO.File]::ReadAllBytes($recoverKept.SessionPath)
    $originalBackup = [IO.File]::ReadAllBytes($recoverKept.BackupPath)
    $orders = @()
    $reads = 0
    for ($at = 0; $at -le $reads; $at++) {
        [IO.File]::WriteAllBytes($recoverKept.SessionPath, $original)
        [IO.File]::WriteAllBytes($recoverKept.BackupPath, $originalBackup)
        $global:RooIndustriesSwap.Path = $recoverKept.SessionPath; $global:RooIndustriesSwap.At = $at; $global:RooIndustriesSwap.Seen = 0; $global:RooIndustriesSwap.InWrite = $false; $global:RooIndustriesSwap.Decoy = $decoyFile
        $json = Invoke-InProcess 'Get-GameTuneSessionStatus.ps1' @{ StateRoot = $recoverOrderRoot; RecoverInterrupted = $true }
        $global:RooIndustriesSwap.Path = ''
        if ($at -eq 0) { $reads = $global:RooIndustriesSwap.Seen }
        $saved = Get-Content -LiteralPath $recoverKept.SessionPath -Raw | ConvertFrom-Json
        $untouched = $at -gt 0 -and (Get-Bytes $recoverKept.SessionPath) -ceq $decoyBytes
        $own = [string]$saved.sessionId -ceq 'order-session'
        $named = @($json.errors | Where-Object { [string]$_.message -clike 'STATE_ID_MISMATCH:*' -and (Test-SamePath ([string]$_.target) $recoverKept.SessionPath) }).Count -eq 1
        $recovered = $own -and [string]$saved.sessionStatus -ceq 'completed' -and -not [bool]$saved.restorable -and ($at -eq 0 -or $global:RooIndustriesSwap.InWrite)
        $orders += [pscustomobject]@{ At = $at; Refused = $named -and $untouched; Kept = $recovered; Decoy = -not ($untouched -or $recovered) -and ($at -gt 0 -or -not $own) }
    }
    $checked = $reads -gt 0 -and $orders[0].Kept -and @($orders | Where-Object { -not ($_.Refused -or $_.Kept) }).Count -eq 0
    $decoyOrders = @($orders | Where-Object { $_.Decoy } | ForEach-Object { $_.At })
    Add-RouteCheck 'Game Tune recovery uses only the session record it checked, whichever read the file changes before' $checked ($decoyOrders.Count -gt 0) "used or wrote over the replaced record when it changed before read $($decoyOrders -join ', ') of $reads"
    $stopFails = New-InterruptedFixture (Join-Path $tempRoot 'recover-stop-fails\game-tune-sessions') 'stop-fails'
    $unconfirmed = Get-Content -LiteralPath $stopFails.BackupPath -Raw | ConvertFrom-Json
    $unconfirmed.dryRun = $true
    Write-Json $stopFails.BackupPath $unconfirmed
    $stopFailsBackup = Get-Bytes $stopFails.BackupPath
    $null = Invoke-InProcess 'Get-GameTuneSessionStatus.ps1' @{ StateRoot = (Join-Path $tempRoot 'recover-stop-fails'); RecoverInterrupted = $true }
    $saved = Get-Content -LiteralPath $stopFails.SessionPath -Raw | ConvertFrom-Json
    $loggedRestored = @($saved.logs | Where-Object { [string]$_.message -clike 'Restored the interrupted game session*' }).Count -gt 0
    $attention = @($saved.errors | Where-Object { [string]$_.code -ceq 'GAME_TUNE_RECOVERY_NEEDS_ATTENTION' -and [string]$_.message -clike 'The interrupted session could not be fully restored*' }).Count -eq 1
    Add-RouteCheck 'Game Tune recovery whose restore fails keeps the session restorable and marked as needing attention and never logs it as restored' ($attention -and [string]$saved.sessionStatus -ceq 'failed' -and $saved.restorable -eq $true -and (Get-Bytes $stopFails.BackupPath) -ceq $stopFailsBackup) $loggedRestored "logged the failed restore as restored; status=$($saved.sessionStatus) attention=$attention"
    foreach ($start in @(@('Start-GameTuneSession.ps1', 'game-session', 'game-tune-sessions', 'game-tune-', 'The Game Tune session id'), @('Start-ProcessGovernorSession.ps1', 'probalance-governor', 'process-governor-sessions', 'process-governor-', 'The governor session id'), @('Start-ProcessPolicySession.ps1', 'persistent-policy', 'process-policy-sessions', 'process-policy-', 'The process policy session id'))) {
        $startState = Join-Path $tempRoot ('start-' + $start[1])
        $joinParent = [IO.Path]::GetFullPath((Join-Path $startState $start[2])) + '\'
        $startProfile = Get-Content -LiteralPath (Join-Path $repoRoot "backend\profiles\$($start[1]).profile.json") -Raw | ConvertFrom-Json
        $startProfile | Add-Member -Force -NotePropertyMembers @{ profileId = 's' * (240 - $joinParent.Length - $start[3].Length - 16); protectedCatalogPath = (Join-Path $repoRoot 'backend\profiles\protected-processes.json') }
        $startProfilePath = Join-Path $tempRoot "$($start[1]).profile.json"
        Write-Json $startProfilePath $startProfile
        $global:RooIndustriesSwap.Join = $joinParent; $global:RooIndustriesSwap.Joined = ''
        $json = Invoke-InProcess $start[0] @{ ProfilePath = $startProfilePath; StateRoot = $startState; ConfirmApply = $true }
        $global:RooIndustriesSwap.Join = ''
        $joined = $global:RooIndustriesSwap.Joined
        Add-RouteCheck "$($start[0]) refuses a session id that makes its folder path too long before making anything" ([string]$json.errors[0].message -clike "STATE_ID_NOT_SEGMENT: $($start[4]) *" -and -not (Test-Path -LiteralPath $startState)) ($joined -ne '') "went on to make its session folder $joined"
    }
    Remove-Item -LiteralPath Function:\Test-Path -Force
    Remove-Variable -Name RooIndustriesSwap -Scope Global

    $recoverRoot = Join-Path $tempRoot 'recover-scan'
    $good, $bad, $moved = @(foreach ($name in 'scan-good', 'scan-bad', 'scan-moved') { New-InterruptedFixture (Join-Path $recoverRoot 'game-tune-sessions') $name })
    foreach ($pair in @($bad, 'scan-bad.'), @($moved, 'scan-elsewhere')) {
        foreach ($path in $pair[0].SessionPath, $pair[0].BackupPath) {
            $record = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $record.sessionId = $pair[1]
            Write-Json $path $record
        }
    }
    $badBytes = (Get-Bytes $bad.SessionPath) + (Get-Bytes $bad.BackupPath)
    $movedBytes = (Get-Bytes $moved.SessionPath) + (Get-Bytes $moved.BackupPath)
    $scan = Invoke-InProcess 'Get-GameTuneSessionStatus.ps1' @{ StateRoot = $recoverRoot; RecoverInterrupted = $true }
    $movedNamed = @($scan.errors | Where-Object { [string]$_.message -clike 'STATE_ID_MISMATCH:*' -and (Test-SamePath ([string]$_.target) $moved.SessionPath) }).Count -eq 1
    $movedChanged = (Get-Bytes $moved.SessionPath) + (Get-Bytes $moved.BackupPath) -cne $movedBytes
    $goodRecovered = -not (Get-Content -LiteralPath $good.SessionPath -Raw | ConvertFrom-Json).restorable
    Add-RouteCheck 'Game Tune recovery scan refuses a session whose saved id is not its folder''s name before changing anything, leaves it as it was and still recovers the others' ($movedNamed -and $goodRecovered -and -not $movedChanged) $movedChanged "changed the refused session or its backup; named=$movedNamed recovered=$goodRecovered"
    $global:RooIndustriesReads = @{ Path = [IO.Path]::GetFullPath($bad.SessionPath); Seen = 0 }
    function global:Convert-Path {
        if ("$($args[-1])" -eq $global:RooIndustriesReads.Path) { $global:RooIndustriesReads.Seen++ }
        Microsoft.PowerShell.Management\Convert-Path @args
    }
    $badScan = Invoke-InProcess 'Get-GameTuneSessionStatus.ps1' @{ SessionPath = $bad.SessionPath; StateRoot = $recoverRoot; RecoverInterrupted = $true }
    Remove-Item -LiteralPath Function:\Convert-Path -Force
    $badReads = $global:RooIndustriesReads.Seen
    Remove-Variable -Name RooIndustriesReads -Scope Global
    $badChanged = (Get-Bytes $bad.SessionPath) + (Get-Bytes $bad.BackupPath) -cne $badBytes
    $named = @($badScan.errors | Where-Object { [string]$_.message -clike 'STATE_ID_NOT_SEGMENT:*' -and (Test-SamePath ([string]$_.target) $bad.SessionPath) }).Count -eq 1
    Add-RouteCheck 'Game Tune recovery names a session given by path whose saved id is not one folder name before it rereads it and leaves it as it was' ($named -and -not $badChanged -and $badReads -eq 1) ($badChanged -or $badReads -gt 1) "changed the refused session or its backup or read it again; reads=$badReads named=$named"
    $linkScanFolder = Join-Path $tempRoot 'recover-links\game-tune-sessions'
    $scanLinked = New-InterruptedFixture $linkScanFolder 'scan-linked'
    $scanPlain = New-InterruptedFixture $linkScanFolder 'scan-plain'
    $scanBackup = New-InterruptedFixture (Join-Path $tempRoot 'recover-link-backup') 'scan-linked'
    $scanFolder = New-InterruptedFixture (Join-Path $tempRoot 'recover-link-folder') 'scan-junction'
    Remove-Item -LiteralPath $scanLinked.BackupPath -Force
    try { New-Item -ItemType SymbolicLink -Path $scanLinked.BackupPath -Target $scanBackup.BackupPath | Out-Null } catch { Add-Check $false '' "The linked backup recovery row needs an administrator shell: $($_.Exception.Message)" }
    $junctions.Add((New-Item -ItemType Junction -Path (Join-Path $linkScanFolder 'scan-junction') -Target (Split-Path $scanFolder.SessionPath -Parent)).FullName)
    $linkedBytes = (Get-Bytes $scanBackup.BackupPath) + (Get-Bytes $scanLinked.SessionPath)
    $folderBytes = Get-Bytes $scanFolder.SessionPath
    $linkScan = Invoke-InProcess 'Get-GameTuneSessionStatus.ps1' @{ StateRoot = (Split-Path $linkScanFolder -Parent); RecoverInterrupted = $true }
    $linkNamed = @($linkScan.errors | Where-Object { [string]$_.message -clike 'STATE_ID_NOT_SEGMENT:*' -and (Test-SamePath ([string]$_.target) $scanLinked.SessionPath) }).Count -eq 1
    $plainRecovered = -not (Get-Content -LiteralPath $scanPlain.SessionPath -Raw | ConvertFrom-Json).restorable
    $linkedChanged = (Get-Bytes $scanBackup.BackupPath) + (Get-Bytes $scanLinked.SessionPath) -cne $linkedBytes
    $folderChanged = (Get-Bytes $scanFolder.SessionPath) -cne $folderBytes
    Add-RouteCheck 'Game Tune recovery scan refuses by name a session whose backup.json is a symbolic link before changing anything, leaves that session and the file behind it as they were and still recovers the others' ($linkNamed -and $plainRecovered -and -not $linkedChanged) $linkedChanged "restored through the linked backup; named=$linkNamed recovered=$plainRecovered"
    Add-RouteCheck 'Game Tune recovery scan skips a session folder that is a junction and leaves the session behind it as it was' ($plainRecovered -and -not $folderChanged) $folderChanged 'recovered the session behind the junction'

    New-RooIndustriesFixtureFolder $tempRoot
    $fixtureExe = Join-Path $tempRoot 'RooIndustriesStateIdFixture.exe'
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') -Destination $fixtureExe
    $fixture = Start-Process -FilePath $fixtureExe -ArgumentList '-t 127.0.0.1' -WindowStyle Hidden -PassThru
    $applyProfile = Get-Content -LiteralPath (Join-Path $repoRoot 'backend\profiles\game-session.profile.json') -Raw | ConvertFrom-Json
    $applyProfile.protectedCatalogPath = Join-Path $repoRoot 'backend\profiles\protected-processes.json'
    $applyProfile.foregroundGame.processNames = @(); $applyProfile.targetGames = @()
    $applyProfile.rules = @(@{ ruleId = 'state-id-fixture'; enabled = $true; match = @{ processNames = @('RooIndustriesStateIdFixture.exe') }; action = @{ actionType = 'setPriority'; priorityClass = 'BelowNormal' } })
    $applyProfilePath = Join-Path $tempRoot 'apply-profile.json'
    function Invoke-Apply([string]$Name, [string]$ProfileId, [string[]]$Recovery = @()) {
        $applyProfile.profileId = $ProfileId
        Write-Json $applyProfilePath $applyProfile
        $fixture.PriorityClass = 'Normal'
        $output = Join-Path $tempRoot "$Name.json"
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Apply-ProcessProfile.ps1') -ProfilePath $applyProfilePath -StateRoot (Join-Path $tempRoot 'apply-state') -OutputPath $output -ConfirmApply @Recovery | Out-Null
        $fixture.Refresh()
        $json = Get-Content -LiteralPath $output -Raw | ConvertFrom-Json
        return [pscustomobject]@{ Refused = Test-Refused $json; Message = [string]$json.errors[0].message; Priority = [string]$fixture.PriorityClass }
    }
    $byId = Invoke-Apply 'apply-profile-id' 'x\..\..\..\escape'
    $escaped = @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter 'escape-*').Count -gt 0
    Add-RouteCheck 'profile apply refuses a profile id that is not one folder name before changing the process' ($byId.Refused -and $byId.Priority -eq 'Normal') $escaped "wrote its backup outside the state folder, priority $($byId.Priority)"
    $longId = Invoke-Apply 'apply-profile-long' ('p' * 190)
    $longBackups = Join-Path $tempRoot 'apply-state\process-profile-backups'
    $longMade = [IO.Directory]::Exists($longBackups) -and @([IO.Directory]::GetFileSystemEntries($longBackups)).Count -gt 0
    Add-RouteCheck 'profile apply refuses a profile id that makes its backup path too long before changing the process' ($longId.Refused -and $longId.Priority -eq 'Normal') ($longId.Message -like '*too long*' -or $longId.Priority -ne 'Normal' -or $longMade) "went on to the file system: $($longId.Message) priority $($longId.Priority) backup folder made=$longMade"
    $generation = '5d0c9e2a7f4b4e1a8c3f6b9d2e0a7c41'
    $journal = Join-Path $tempRoot 'apply-journal\process-apply.json'
    $spacedBackup = Join-Path $tempRoot "apply-journal\process-profile-backups\ $generation\backup.json"
    Write-Json $journal ([pscustomobject]@{ generation = " $generation"; path = $spacedBackup })
    $byJournal = Invoke-Apply 'apply-journal' 'state-id-fixture' @('-RecoveryJournal', $journal, '-RecoveryGeneration', " $generation")
    $written = Test-Path -LiteralPath $spacedBackup
    Add-RouteCheck 'profile apply refuses a generation that is not the id the app made' ($byJournal.Refused -and -not $written -and $byJournal.Priority -eq 'Normal') ($written -or $byJournal.Priority -ne 'Normal') "went ahead: backup written=$written priority $($byJournal.Priority)"
    $lockFolder = Join-Path $tempRoot 'apply-journal-unlocked'
    $beforeLock = Invoke-Apply 'apply-before-lock' 'state-id-fixture' @('-RecoveryJournal', (Join-Path $lockFolder 'process-apply.json'), '-RecoveryGeneration', $generation.ToUpperInvariant())
    $locked = Test-Path -LiteralPath $lockFolder
    Add-RouteCheck 'profile apply checks the generation before taking the apply lock' $beforeLock.Refused $locked 'made the lock folder first'
    $softJournal = Join-Path $tempRoot 'apply-soft\process-apply.json'
    $softBackup = Join-Path $tempRoot "apply-soft\process-profile-backups\$generation\backup.json"
    Write-Json $softJournal ([pscustomobject]@{ generation = $generation + [char]0xAD; path = $softBackup })
    $bySoft = Invoke-Apply 'apply-soft' 'state-id-fixture' @('-RecoveryJournal', $softJournal, '-RecoveryGeneration', $generation)
    $softWritten = Test-Path -LiteralPath $softBackup
    Add-RouteCheck 'profile apply refuses a journal generation that differs only by a character a linguistic comparison ignores' ($bySoft.Message -clike '*no longer current*' -and -not $softWritten -and $bySoft.Priority -eq 'Normal') ($softWritten -or $bySoft.Priority -ne 'Normal') "went ahead: backup written=$softWritten priority $($bySoft.Priority)"

    foreach ($case in @(@('cleanup-empty', 'fixture-good', '---'), @('cleanup-shared', 'fixture a', 'fixture-a'), @('cleanup-name-long', 'fixture-good', ('n' * 256)), @('cleanup-path-long', 'fixture-good', ('q' * 200)), @('cleanup-manifest-long', 'a', 'b'), @('cleanup-existing', 'fixture-a', 'fixture-b'), @('cleanup-name-before-read', '---', 'fixture-good'))) {
        $cleanupRoot = Join-Path $tempRoot $case[0]
        $backupRoot = Join-Path $cleanupRoot '_roo-cleanup-backup'
        if ($case[0] -eq 'cleanup-manifest-long') { $backupRoot = Join-Path $cleanupRoot ('m' * (244 - $cleanupRoot.Length)) }
        if ($case[0] -eq 'cleanup-name-before-read') {
            New-Item -ItemType Directory -Path $unreadable -Force | Out-Null
            & icacls.exe $unreadable /deny '*S-1-1-0:(RD)' | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Could not deny listing on $unreadable" }
        }
        if ($case[0] -eq 'cleanup-existing') { New-Item -ItemType Directory -Path (Join-Path $backupRoot 'fixture-a') -Force | Out-Null }
        $items = @(foreach ($index in 1, 2) {
            $target = Join-Path $cleanupRoot "leftover-$index.txt"
            Write-Json $target 'fixture leftover'
            [pscustomobject]@{ itemId = $case[$index]; type = 'file'; target = $target; protected = $false }
        })
        Write-Json (Join-Path $cleanupRoot 'official.json') ([pscustomobject]@{ commands = @() })
        Write-Json (Join-Path $cleanupRoot 'manifest.json') ([pscustomobject]@{ manifestId = $case[0]; appId = 'fixture:state-id'; items = $items })
        $output = Join-Path $cleanupRoot 'result.json'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Invoke-UninstallCleanupExecution.ps1') -OfficialPreviewPath (Join-Path $cleanupRoot 'official.json') -CleanupManifestPath (Join-Path $cleanupRoot 'manifest.json') -FixtureRoot $cleanupRoot -BackupRoot $backupRoot -OutputPath $output -ConfirmApply -AllowDisposableFixtureApply -OfficialUninstallCommandApproved -CleanupDeletionManifestApproved | Out-Null
        $cleanup = Get-Content -LiteralPath $output -Raw | ConvertFrom-Json
        $kept = @($items | Where-Object { Test-Path -LiteralPath $_.target }).Count
        $backedUp = @(Get-ChildItem -LiteralPath $backupRoot -Recurse -File -ErrorAction SilentlyContinue).Count -gt 0
        $read = [string]$cleanup.errors[0].message -like '*unreadable*'
        Add-RouteCheck "$($case[0]) checks every backup name and path before the first copy or delete" (Test-Refused $cleanup) ($kept -lt 2 -or $backedUp -or $read) "kept $kept of 2, backup or rollback record written=$backedUp, fixture folder read first=$read"
    }

    $protectedHost = Join-Path $tempRoot 'protected-host'
    Write-Json (Join-Path $protectedHost 'Optimizer.Host.dll') ''
    $nativeBoundary = Join-Path $protectedHost 'native-boundary.cmd'
    Set-Content -LiteralPath $nativeBoundary -Encoding ASCII -Value @('@echo off', 'more > "%~dp0%2.request"', 'echo {"status":"failed","error":{"message":"NATIVE_BOUNDARY_REACHED"}}', 'exit /b 1')
    $nativeRequest = Join-Path $protectedHost 'protected-session-check.request'
    function Invoke-ProtectedStart([string]$PreviewPath, [string]$Boundary = $nativeBoundary) {
        Remove-Item -LiteralPath $nativeRequest -Force -ErrorAction SilentlyContinue
        $message = try { & (Join-Path $PSScriptRoot 'Invoke-ProtectedGameSession.ps1') -Action Start -PreviewPath $PreviewPath -ReviewHash 'unreviewed' -HostDirectory $protectedHost -DotNetPath $Boundary -ConfirmApply | Out-Null; '' } catch { $_.Exception.Message }
        $request = if (Test-Path -LiteralPath $nativeRequest) { Get-Content -LiteralPath $nativeRequest -Raw | ConvertFrom-Json } else { $null }
        return [pscustomobject]@{ Message = $message; Request = $request }
    }
    $protectedPreview = Join-Path $tempRoot 'protected-preview.json'
    $operation = [guid]'9b4e1c7a-3f2d-4a8e-b6c0-5d1f8e2a7c93'
    $canonical = $operation.ToString('N')
    foreach ($form in @(@('canonical', $canonical), @('upper case', $canonical.ToUpperInvariant()), @('leading space', " $canonical"), @('trailing newline', "$canonical`n"), @('braced', $operation.ToString('B')), @('dashed', $operation.ToString('D')), @('parent folder', "..\$canonical"))) {
        Write-Json $protectedPreview ([pscustomobject]@{ operationId = $form[1] })
        $start = Invoke-ProtectedStart $protectedPreview
        $reached = $start.Message -ceq 'NATIVE_BOUNDARY_REACHED' -and $null -ne $start.Request
        if ($form[0] -eq 'canonical') { Add-Check ($reached -and (Test-SamePath ([string]$start.Request.previewPath) $protectedPreview)) 'protected Start passes the id the app makes on to the native check' "protected Start did not reach the native check with the id the app makes: $($start.Message)" }
        else { Add-RouteCheck "protected Start refuses a $($form[0]) id before the native check" ($start.Message -clike 'STATE_ID_NOT_SEGMENT: The protected session id*' -and $null -eq $start.Request) ($null -ne $start.Request) "sent it to the native check: $($start.Message)" }
    }
    $ignorableBoundary = Join-Path $protectedHost 'ignorable-boundary.cmd'
    Set-Content -LiteralPath $ignorableBoundary -Encoding ASCII -Value @('@echo off', 'more > "%~dp0%2.request"', 'if "%2"=="protected-session-check" goto check', 'echo {"status":"failed","error":{"message":"NATIVE_BOUNDARY_REACHED"}}', 'exit /b 1', ':check', "echo {""status"":""completed"",""data"":{""operationId"":""$canonical\u00ad""}}")
    Write-Json $protectedPreview ([pscustomobject]@{ operationId = $canonical })
    $ignorable = Invoke-ProtectedStart $protectedPreview $ignorableBoundary
    Add-RouteCheck 'protected Start refuses a checked preview id that differs only by an ignorable character' ($ignorable.Message -clike 'STATE_ID_MISMATCH:*') (Test-Path -LiteralPath (Join-Path $protectedHost 'operations-secure.request')) "went on to operations-secure: $($ignorable.Message)"
    $processFolder = Join-Path $tempRoot 'protected-process'
    $shellFolder = Join-Path $tempRoot 'protected-shell'
    Write-Json (Join-Path $processFolder 'preview.json') ([pscustomobject]@{ operationId = $canonical })
    Write-Json (Join-Path $shellFolder 'preview.json') ([pscustomobject]@{ operationId = $canonical.ToUpperInvariant() })
    $processDirectory = [Environment]::CurrentDirectory
    Push-Location -LiteralPath $shellFolder
    try {
        [Environment]::CurrentDirectory = $processFolder
        $relative = Invoke-ProtectedStart 'preview.json'
    } finally {
        [Environment]::CurrentDirectory = $processDirectory
        Pop-Location
    }
    Add-Check ($relative.Message -ceq 'NATIVE_BOUNDARY_REACHED' -and (Test-SamePath ([string]$relative.Request.previewPath) (Join-Path $processFolder 'preview.json'))) 'protected Start reads and sends one preview path for a relative path' "protected Start read one preview and sent another: $($relative.Message) $($relative.Request.previewPath)"
} finally {
    if (Test-Path -LiteralPath Function:\Test-Path) { Remove-Item -LiteralPath Function:\Test-Path -Force }
    if (Test-Path -LiteralPath Function:\Convert-Path) { Remove-Item -LiteralPath Function:\Convert-Path -Force }
    if (Test-Path -LiteralPath $unreadable) { & icacls.exe $unreadable /remove:d '*S-1-1-0' | Out-Null }
    if ($fixture -and -not $fixture.HasExited) { $fixture.Kill(); [void]$fixture.WaitForExit(5000) }
    foreach ($junction in $junctions) { [IO.Directory]::Delete($junction) }
    if (Test-Path -LiteralPath $tempRoot) { [IO.Directory]::Delete($tempRoot, $true) }
}
$stateAfter = if (Test-Path -LiteralPath $stateRoot) { @(Get-ChildItem -LiteralPath $stateRoot -Force -Recurse).Count } else { 0 }
Add-Check ($stateBefore -eq $stateAfter -and $stateAfter -eq 0) 'Session binding fixtures leave backend/state empty' "Session binding fixtures changed backend/state: before=$stateBefore after=$stateAfter"
Add-Check (-not (Test-Path -LiteralPath $tempRoot)) 'Session binding fixtures remove their temporary files' 'Session binding fixture files remain'

if ($failures.Count -gt 0) {
    Write-Host "FAIL Session restore binding validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
    exit 1
}
Write-Host "PASS Session restore binding validation completed. $($passes.Count) checks passed."
