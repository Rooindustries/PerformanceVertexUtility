$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$loadTimes=Join-Path $root 'tools\validation\LoadTimes'
. (Join-Path $loadTimes 'CleanupOwnership.Common.ps1')
. (Join-Path $loadTimes 'LauncherChecks.Common.ps1')
$OutDir=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-app-stop-recovery-'+[guid]::NewGuid().ToString('N'))
$Exe=Join-Path ([Environment]::GetFolderPath('System')) 'HOSTNAME.EXE'
$window=[pscustomobject]@{Current=[pscustomobject]@{NativeWindowHandle=0}}
$stopRecoveryMisses=[Collections.Generic.List[string]]::new()
function Check([bool]$Condition,[string]$Name){
    if($Condition){
        Write-Output ('PASS '+$Name)
        return
    }
    Write-Output ('FAIL '+$Name)
    $stopRecoveryMisses.Add($Name)
}
function Log([string]$m){Write-Host $m}
function WaitFor{$window}
function Nav{}
function Select-Tab{}
function Pick{}
function Invoke-Element{}
function Unplant-Name{}
function Set-Simple([bool]$simple){$script:App.WaitForExit();$script:Simple=$simple}
function Process-Status{$script:App.WaitForExit();'Rule deleted'}
function Test-Recovery([string]$File,[string]$Cleanup,[scriptblock]$Restored,[string]$Name){
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $loadTimes $File),[ref]$tokens,[ref]$errors)
    if($errors.Count){throw ('Could not parse '+$File)}
    $parts=@($ast.FindAll({param($n)($n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Start-RooIndustriesApp','Stop-RooIndustriesApp','Stop-SecondaryApps') -or ($n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Add-Type' -and $n.Extent.Text -match 'class \w+U32')},$true))
    $blocks=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text.Contains($Cleanup)},$true))
    if($blocks.Count -ne 1){throw ('No single cleanup block in '+$File)}
    . ([scriptblock]::Create($parts.Extent.Text -join "`n"))
    $script:App=Start-Process cmd.exe '/c exit 3' -WindowStyle Hidden -PassThru
    $script:App.WaitForExit()
    $script:AppReceipt=$null
    $stopped=try{Stop-RooIndustriesApp;'the exit was accepted'}catch{$_.Exception.Message}
    Check ($stopped -ceq 'The app ended with exit code 0x00000003 instead of 0') ($File+': stopping an app that ended with exit code 3 fails ('+$stopped+')')
    try{. ([scriptblock]::Create($blocks[0].Finally.Statements.Extent.Text -join "`n"))}catch{Write-Host ('cleanup threw: '+$_.Exception.Message)}
    Check (& $Restored) ($File+': after that failed stop the cleanup starts the app again and '+$Name)
}
New-Item -ItemType Directory -Path $OutDir | Out-Null
try{
    $wasSimple=$true
    $script:Renamed=@()
    Test-Recovery 'Test-ModesAndErrors.ps1' 'Set-Simple $wasSimple' {$script:Simple -eq $true} 'restores simple mode'
    $script:RuleSaved=$true
    Test-Recovery 'Test-ElevatedLaunchers.ps1' 'if ($script:RuleSaved)' {-not $script:RuleSaved} 'deletes the saved test rule'
    $script:RuleSaved=$false
    $script:GovernorRule=$true
    Test-Recovery 'Test-CacheInvalidation.ps1' 'if ($script:GovernorRule)' {-not $script:GovernorRule} 'deletes the governor test rule'
}finally{
    Remove-Item -LiteralPath $OutDir -Recurse -Force
}
if($stopRecoveryMisses.Count){throw ('App stop recovery checks failed: '+($stopRecoveryMisses -join '; '))}
