$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};Write-Output ('PASS '+$Message)}
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-exclusion-policy-'+[Guid]::NewGuid().ToString('N'))
$scripts=Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-exclusion-scripts-'+[Guid]::NewGuid().ToString('N'))
try {
    New-RooIndustriesFixtureFolder $root
    [IO.Directory]::CreateDirectory($scripts)|Out-Null
    $publication=Join-Path $PSScriptRoot '..\native\Storage\RooIndustriesPublication.cs'
    Copy-Item -LiteralPath $publication -Destination $scripts
    foreach($name in 'UninstallCleanup.Common.ps1','BrandCompatibility.Common.ps1','OperationState.Common.ps1'){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $scripts}
    $calls=Join-Path $root 'calls.log'
    [IO.File]::WriteAllText((Join-Path $scripts 'Invoke-CleanupExclusions.ps1'),"param([string]`$Action,[string[]]`$FileTarget)`n[IO.File]::AppendAllText('$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($calls))',(`$FileTarget -join ';')+[Environment]::NewLine)`n")
    Assert-RooIndustriesValidationScript (Join-Path $scripts 'UninstallCleanup.Common.ps1')
    . (Join-Path $scripts 'UninstallCleanup.Common.ps1')

    $localData=Join-Path $root 'local'
    $markerKey='Software\RooIndustriesPolicyFixture-'+[Guid]::NewGuid().ToString('N')
    [IO.Directory]::CreateDirectory($localData)|Out-Null
    Assert ((Get-RooIndustriesLocalDataRoot -LocalData $localData -FixtureMarkerKey $markerKey) -eq (Join-Path $localData 'RooIndustriesOptimizationSuite')) 'Without a legacy folder the current data folder holds cleanup exclusions'
    $legacyData=Join-Path $localData $script:RooIndustriesLegacyIdentity.dataFolder
    [IO.Directory]::CreateDirectory($legacyData)|Out-Null
    Assert ((Get-RooIndustriesLocalDataRoot -LocalData $localData -FixtureMarkerKey $markerKey) -eq $legacyData) 'An existing legacy folder holds cleanup exclusions like the native host'

    $dataRoot=Get-RooIndustriesLocalDataRoot -LocalData $localData -FixtureMarkerKey $markerKey
    $policy=Join-Path $dataRoot 'cleanup-exclusions.json'
    $owner=@{machine=$env:COMPUTERNAME;userSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}
    function Save-Policy($Document){if($null -eq $Document){if(Test-Path -LiteralPath $policy){Remove-Item -LiteralPath $policy}}elseif($Document -is [string]){[IO.File]::WriteAllText($policy,$Document)}else{[IO.File]::WriteAllText($policy,($Document|ConvertTo-Json -Depth 8))}}
    function Get-CheckCount{if(Test-Path -LiteralPath $calls){@(Get-Content -LiteralPath $calls).Count}else{0}}
    $cases=@(
        @{name='no saved list';document=$null;checked=$false},
        @{name='an empty list saved by this user';document=@{schemaVersion=1;owner=$owner;exclusions=@{paths=@();registry=@()}};checked=$false},
        @{name='an empty list saved by another user';document=@{schemaVersion=1;owner=@{machine=$env:COMPUTERNAME;userSid='S-1-5-21-1-2-3-1001'};exclusions=@{paths=@();registry=@()}};checked=$true},
        @{name='a list with an excluded path';document=@{schemaVersion=1;owner=$owner;exclusions=@{paths=@('C:\Keep\data.txt');registry=@()}};checked=$true},
        @{name='an unreadable list';document='{"schemaVersion":1';checked=$true},
        @{name='a list without its registry section';document=@{schemaVersion=1;owner=$owner;exclusions=@{paths=@()}};checked=$true}
    )
    foreach($case in $cases){
        Save-Policy $case.document
        $before=Get-CheckCount
        Assert-RooIndustriesCleanupExclusions -Targets @((Join-Path $root 'target.txt')) -DataRoot $dataRoot
        $checked=(Get-CheckCount) -gt $before
        Assert ($checked -eq $case.checked) ("Cleanup "+$(if($case.checked){'asks the exclusion host'}else{'skips the exclusion host'})+" for "+$case.name)
    }
    Save-Policy @{schemaVersion=1;owner=$owner;exclusions=@{paths=@('C:\Keep\data.txt');registry=@()}}
    $before=Get-CheckCount
    Assert-RooIndustriesCleanupExclusions -Targets @() -DataRoot $dataRoot
    Assert ((Get-CheckCount) -eq $before) 'Cleanup with no targets needs no exclusion check'
    $outside=Join-Path $root 'outside'
    $linked=Join-Path $root 'linked-data'
    [IO.Directory]::CreateDirectory($outside)|Out-Null
    New-Item -ItemType Junction -Path $linked -Target $outside|Out-Null
    Assert ((Assert-RooIndustriesBulkFixtureRoot $outside) -eq $outside) 'The same fixture data folder reached without a link is accepted'
    $refused=$false
    try {$null=Assert-RooIndustriesBulkFixtureRoot $linked} catch {$refused=$_.Exception.Message -like '*without reparse paths*'}
    [IO.Directory]::Delete($linked)
    Assert $refused 'A fixture data folder reached through a link is refused'
    $oldSetting=Join-Path $root 'old-setting'
    [IO.Directory]::CreateDirectory($oldSetting)|Out-Null
    $savedEnvironment=Save-RooIndustriesEnvironment 'ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT'
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$oldSetting
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$markerKey
    try {
        $before=Get-CheckCount
        $standIn=$dataRoot
        & {
            function Get-RooIndustriesLocalDataRoot {param([switch]$Protected) $standIn}
            Assert-RooIndustriesCleanupExclusions -Targets @('C:\Cleanup\target.txt')
        }
        $markers=Get-RooIndustriesMarkerKey
    } finally {Restore-RooIndustriesEnvironment $savedEnvironment}
    $message='A script started with the old test data setting still checks the app data folder''s exclusion list'
    Assert ((Get-CheckCount) -gt $before) $message
    $product='HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
    Assert ($markers -ceq $product) 'A script started with the old test registry setting still reads the app''s protection markers'
} finally {
    try{if(Test-Path -LiteralPath $scripts){Remove-Item -LiteralPath $scripts -Recurse -Force}}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
}
Assert (-not(Test-Path -LiteralPath $root) -and -not(Test-Path -LiteralPath $scripts)) 'Exclusion policy validation removes its fixture'
