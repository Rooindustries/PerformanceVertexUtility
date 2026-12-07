$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
$script:fixtureTasks=@()
function Get-ScheduledTask {
    [CmdletBinding()]param([string[]]$TaskName)
    return @($script:fixtureTasks|Where-Object{$_.TaskName -in $TaskName})
}
$current='Roo Industries Protected Session fixture'
$legacy='Roo Protected Session fixture'
$description='Roo Industries protected game session | owner | root'
$oldDescription='Roo protected game session | owner | root'
function Check([bool]$Passed,[string]$Message){if(-not $Passed){throw $Message};Write-Output ('PASS '+$Message)}
Check ($null -eq (Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription)) 'Missing worker registrations do not invent a session'
$script:fixtureTasks=@([pscustomobject]@{TaskName=$current;Description=$description})
Check ((Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription).TaskName -ceq $current) 'The current worker name is recognized'
$script:fixtureTasks=@([pscustomobject]@{TaskName=$legacy;Description=$oldDescription})
Check ((Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription).TaskName -ceq $legacy) 'Legacy worker registrations remain addressable'
$script:fixtureTasks[0].Description='another owner or folder'
$rejected=$false;try{Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription|Out-Null}catch{$rejected=$true}
Check $rejected 'A matching legacy name does not authorize a different owner or state folder'
$script:fixtureTasks=@([pscustomobject]@{TaskName=$legacy;Description=$oldDescription},[pscustomobject]@{TaskName=$current;Description=$description})
$rejected=$false;try{Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription|Out-Null}catch{$rejected=$true}
Check $rejected 'Ambiguous old and new registrations cannot silently select a worker'
$common=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1'),[ref]$null,[ref]$null)
$segment=$common.Find({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -ceq 'Assert-RooIndustriesPathSegment'},$true)
$rules=[ordered]@{
    'a generated id'=@('game-tune-overwatch-stream-session-20261208-101500','process-governor-probalance-governor-20261208-101500','process-policy-persistent-policy-20261208-101500','process-profile-overwatch-stream-session-20261208-101500','0123456789abcdef0123456789abcdef','console','com10')
    'is empty'=@('','   ')
    'holds a folder separator'=@('..\outside','a/b','\\?\x','\\.\x')
    'holds a drive or stream colon'=@('C:','session:stream')
    'ends in a dot or space'=@('.','..','session.','.. ')
    'is a Windows device name'=@('NUL','con.json','CONOUT$','LPT1',('COM'+[char]0xB9))
}
$lines=@("`$ExecutionContext.SessionState.LanguageMode='ConstrainedLanguage'",$(if($segment){$segment.Extent.Text}))
$expected=@()
foreach($rule in $rules.Keys){
    foreach($value in $rules[$rule]){
        $lines+="try{`$null=Assert-RooIndustriesPathSegment '"+$value.Replace("'","''")+"' 'The id';'"+$rule+"|ok'}catch{'"+$rule+"|'+`$_.Exception.Message}"
        $expected+=$(if($rule -ceq 'a generated id'){$rule+'|ok'}else{$rule+'|STATE_ID_NOT_SEGMENT: The id '+$rule+', so it was not used as a folder name.'})
    }
}
$lines+='[string]$ExecutionContext.SessionState.LanguageMode'
$probe=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-segment-'+[Guid]::NewGuid().ToString('N')+'.ps1')
try{
    Set-Content -LiteralPath $probe -Value $lines -Encoding UTF8
    $out=@(& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $probe)
}finally{Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue}
$failed=@()
foreach($rule in $rules.Keys){
    $bad=@(for($i=0;$i -lt $expected.Count;$i++){if($expected[$i].StartsWith($rule+'|') -and [string]$out[$i] -cne $expected[$i]){[string]$out[$i]}})
    if($bad.Count -gt 0){$failed+=$rule;Write-Output ('FAIL The shared id check '+$rule+': '+($bad -join '; '))}else{Write-Output ('PASS The shared id check: '+$rule)}
}
Check ([string]$out[-1] -ceq 'ConstrainedLanguage') 'The shared id check runs in Constrained Language mode'
Check ($failed.Count -eq 0) ('Every shared id check rule holds '+($failed -join ', '))
