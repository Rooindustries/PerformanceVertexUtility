$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$release = Join-Path $root 'tools\validation\Release'
$runner = Join-Path $release 'Invoke-IntegrationVerification.ps1'
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($runner, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'The integration runner does not parse' }
foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Assert-PlainRecoveryPath','New-SealedDirectory','Assert-SealedRecovery' }, $false)) { . ([scriptblock]::Create($node.Extent.Text)) }
$frame = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) ('roo-industries-recovery-' + [Guid]::NewGuid().ToString('N'))
$frameRoot = 'C:\RooBuild'
$discovery = Join-Path $frameRoot ('task-discovery-' + [Guid]::NewGuid().ToString('N'))
$longPaths = Join-Path $frameRoot ('roo-industries-final-run-' + [Guid]::NewGuid().ToString('N'))
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$createdFrameRoot = $false
$owned = New-Object System.Collections.Generic.List[string]
$failures = New-Object System.Collections.Generic.List[string]
function Invoke-Harness([string]$Name, [string]$Proof, [int]$Cases, [scriptblock]$Passed, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    'RUN ' + $Name
    $lines = @(& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $release ($Name + '.ps1')) @Arguments | ForEach-Object { [string]$_ })
    $exit = $LASTEXITCODE
    $lines
    $result = if (Test-Path -LiteralPath $Proof) { Get-Content -LiteralPath $Proof -Raw -Encoding UTF8 | ConvertFrom-Json }
    $passes = @($lines -cmatch '^PASS ').Count; $fails = @($lines -cmatch '^FAIL ').Count; $skips = @($lines -cmatch '^SKIP').Count
    if ($exit -ne 0 -or $null -eq $result -or $fails -or $skips -or $passes -ne $Cases -or -not (& $Passed $result $lines)) { $failures.Add($Name + ': exit ' + $exit + ', PASS ' + $passes + ' of ' + $Cases + ', FAIL ' + $fails + ', SKIP ' + $skips) }
}
$checked = { param($result, $lines) $checks = @($result.checks); $result.passed -eq $true -and $checks.Count -gt 0 -and -not @($checks | Where-Object { $_.passed -ne $true }).Count -and @($lines -cmatch '^PASS ').Count -eq $checks.Count }
try {
    if (-not [IO.Directory]::Exists($frameRoot)) { New-SealedDirectory $frameRoot; $createdFrameRoot = $true }
    New-SealedDirectory $frame; $owned.Add($frame)
    foreach ($name in 'clone','creation','kept') { New-SealedDirectory (Join-Path $frame $name) }
    $source = Join-Path $frame 'clone\source'
    New-SealedDirectory $source
    New-Item -ItemType Directory -Path (Join-Path $source 'settings') | Out-Null
    [IO.File]::WriteAllText((Join-Path $source 'settings\kept.txt'), 'baseline')
    $readOnly = Join-Path $source 'readonly.bin'; [IO.File]::WriteAllText($readOnly, 'readonly value retained')
    $foreign = Join-Path $source 'foreign.txt'; [IO.File]::WriteAllText($foreign, 'foreign value retained')
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;0x1301bf;;;' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value + ')')
    [IO.File]::SetAccessControl($foreign, $acl)
    $sourceItems = @(Get-Item -LiteralPath $source) + @(Get-ChildItem -LiteralPath $source -Recurse -Force)
    foreach ($item in $sourceItems) { $item.CreationTimeUtc = [DateTime]::Parse('2020-01-02T03:04:05Z').ToUniversalTime(); $item.LastWriteTimeUtc = [DateTime]::Parse('2020-01-02T04:05:06Z').ToUniversalTime() }
    [IO.File]::SetAttributes($readOnly, [IO.FileAttributes]'ReadOnly, Hidden, Archive')
    Invoke-Harness 'Test-RecoveryClone' (Join-Path $frame 'clone\evidence\proof.json') 0 { param($result) $result.verifiedMatches -eq $true -and $result.sourceUnchanged -eq $true -and $result.copiesSealed -eq $true -and $result.sourceItems -eq 5 } @('-Runner', $runner, '-SourceTree', $source, '-OutDir', (Join-Path $frame 'clone\evidence'), '-ExpectedMachine', $env:COMPUTERNAME)
    Invoke-Harness 'Test-RecoveryDirectoryCreation' (Join-Path $frame 'creation\evidence\result.json') 17 $checked @('-Runner', $runner, '-Evidence', (Join-Path $frame 'creation\evidence'), '-ExpectedMachine', $env:COMPUTERNAME)
    Invoke-Harness 'Test-RecoveryKeptCompanion' (Join-Path $frame 'kept\evidence\result.json') 14 $checked @('-Runner', $runner, '-Evidence', (Join-Path $frame 'kept\evidence'), '-ExpectedMachine', $env:COMPUTERNAME)
    Invoke-Harness 'Test-RecoveryTaskActionCase' (Join-Path $frame 'action\result.json') 8 $checked @('-Runner', $runner, '-Source', $root, '-OutDir', (Join-Path $frame 'action'))
    Invoke-Harness 'Test-RecoveryTaskHashes' (Join-Path $frame 'hashes\result.json') 9 $checked @('-Runner', $runner, '-OutDir', (Join-Path $frame 'hashes'))
    New-SealedDirectory $discovery; $owned.Add($discovery)
    Invoke-Harness 'Test-RecoveryTaskDiscovery' (Join-Path $discovery 'proof.json') 1 { param($result) $result.passed -eq $true -and $result.before -eq $false -and $result.foreignTaskUnchanged -eq $true -and $result.ownedTasks -eq 0 } @('-Runner', $runner, '-Frame', $discovery, '-ExpectedMachine', $env:COMPUTERNAME)
    New-SealedDirectory $longPaths; $owned.Add($longPaths)
    Invoke-Harness 'Test-RecoveryLongPaths' (Join-Path $longPaths 'proof-fixture\proof.json') 23 { param($result, $lines) $names = @($result.checks | ForEach-Object { $_.name }); $result.machine -ceq $env:COMPUTERNAME -and $result.sid -ceq $sid -and $result.longPathsEnabled -in 0,1 -and (@($lines -cmatch '^PASS ') -join "`n") -ceq (@($names | ForEach-Object { 'PASS ' + $_ }) -join "`n") } @('-Runner', $runner, '-Frame', $longPaths, '-ExpectedMachine', $env:COMPUTERNAME, '-ExpectedUserSid', $sid)
} finally {
    foreach ($path in $owned) {
        $native = '\\?\' + $path
        try {
            Remove-RooIndustriesFixtureLinks $native
            if ([IO.Directory]::Exists($native)) { Remove-Item -LiteralPath $native -Recurse -Force }
        } catch { $message = 'cleanup ' + $path + ': ' + $_.Exception.Message; $failures.Add($message); $message }
    }
    if ($createdFrameRoot -and -not @([IO.Directory]::EnumerateFileSystemEntries($frameRoot)).Count) { [IO.Directory]::Delete($frameRoot) }
}
if ($failures.Count) { throw ('Recovery harnesses failed: ' + ($failures -join '; ')) }
'Completed 7 recovery harnesses.'
