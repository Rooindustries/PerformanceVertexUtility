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
$functions=@($common.FindAll({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -in 'Assert-RooIndustriesPathSegment','Join-RooIndustriesPathSegment','Assert-RooIndustriesGuidSegment','Test-RooIndustriesCleanupReparsePath'},$true)|ForEach-Object {$_.Extent.Text})
$guid='0123456789abcdef0123456789abcdef'
$rules=[ordered]@{
    'a generated id'=@('game-tune-overwatch-stream-session-20261208-101500','process-governor-probalance-governor-20261208-101500','process-policy-persistent-policy-20261208-101500','process-profile-overwatch-stream-session-20261208-101500',$guid,'console','com10','nul-session',('n'*255))
    'is empty'=@('','   ',[string][char]9,([string][char]0xAD),(([string][char]0xAD)*3))
    'holds a folder separator'=@('..\outside','a/b','\\?\x','\\.\x')
    'holds a drive or stream colon'=@('C:','session:stream')
    'holds a character Windows does not allow in a name'=@(('a'+[char]0+'b'),('a'+[char]9+'b'),'a<b','a>b','a"b','a|b','a?b','a*b')
    'starts with a space'=@(' session',' x.json')
    'ends in a dot or space'=@('.','..','session.','.. ','session ')
    'is a Windows device name'=@('NUL','con.json','nul .json','CON..txt','CONOUT$','LPT1','conin$','con','lpt1',('COM'+[char]0xB9))
    'is longer than a Windows name can be'=@(('n'*256),('n'*300))
}
$pathRules=[ordered]@{
    'a path that fits'=@(('s'*25))
    'makes a path longer than Windows allows'=@(('s'*26),('s'*200))
}
$guidRules=[ordered]@{
    'a generated guid'=@($guid)
    'is not an id the app generated'=@($guid.ToUpperInvariant(),('{'+$guid+'}'),(' '+$guid),($guid+[char]10),$guid.Substring(1),'game-session')
}
$aliasParent=Join-Path ([IO.Path]::GetTempPath()) ("roo-industries-o'alias-"+[Guid]::NewGuid().ToString('N'))
$aliasJunction=Join-Path $aliasParent 'link-session'
try{
    $aliasFolder=New-Item -ItemType Directory -Path (Join-Path $aliasParent 'alias-session') -Force
    $shortName=(New-Object -ComObject Scripting.FileSystemObject).GetFolder($aliasFolder.FullName).ShortName
    $elsewhere=New-Item -ItemType Directory -Path (Join-Path $aliasParent 'elsewhere') -Force
    New-Item -ItemType Directory -Path (Join-Path $aliasParent 'tree-session\inner\deeper') -Force|Out-Null
    Set-Content -LiteralPath (Join-Path $aliasParent 'tree-session\inner\deeper\note.txt') -Value 'x' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $elsewhere.FullName 'record.json') -Value '{}' -Encoding UTF8
    New-Item -ItemType Junction -Path $aliasJunction -Target $elsewhere.FullName|Out-Null
    try{New-Item -ItemType SymbolicLink -Path (Join-Path $aliasParent 'link-record.json') -Target (Join-Path $elsewhere.FullName 'record.json')|Out-Null}catch{Write-Output ('FAIL The link rule for link-record.json needs an administrator shell: '+$_.Exception.Message)}
}catch{if(Test-Path -LiteralPath $aliasJunction){[IO.Directory]::Delete($aliasJunction)};Remove-Item -LiteralPath $aliasParent -Recurse -Force -ErrorAction SilentlyContinue;throw}
$aliasRules=[ordered]@{
    'its own name'=@('alias-session')
    'is another spelling of a folder with a different name'=@('ALIAS-SESSION','Alias-Session')+@($shortName|Where-Object{$_ -cne 'alias-session'})
    'names a link to another place'=@('link-session','link-record.json')
}
if($shortName -ceq 'alias-session'){Write-Output 'NOT RUN The id rule: an 8.3 short name, because this volume gives folders no short names'}
$lines=@("[Threading.Thread]::CurrentThread.CurrentCulture='tr-TR'","`$ExecutionContext.SessionState.LanguageMode='ConstrainedLanguage'")+$functions
$expected=@()
foreach($set in @(@{rules=$rules;check='Assert-RooIndustriesPathSegment';ok='a generated id'},@{rules=$pathRules;check="Join-RooIndustriesPathSegment 'C:\$('p'*200)'";ok='a path that fits'},@{rules=$guidRules;check='Assert-RooIndustriesGuidSegment';ok='a generated guid'},@{rules=$aliasRules;check="Join-RooIndustriesPathSegment '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($aliasParent))'";ok='its own name'})){
    foreach($rule in $set.rules.Keys){
        foreach($value in $set.rules[$rule]){
            $literal='(-join [char[]]@('+(@([int[]][char[]]$value) -join ',')+'))'
            $lines+="try{`$null="+$set.check+' '+$literal+" 'The id';'"+$rule+"|ok'}catch{'"+$rule+"|'+`$_.Exception.Message}"
            $expected+=$(if($rule -ceq $set.ok){$rule+'|ok'}else{$rule+'|STATE_ID_NOT_SEGMENT: The id '+$rule+', so it was not used as a folder name.'})
        }
    }
}
$quotedParent=[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($aliasParent)
$lines+="try{'link|'+(Test-RooIndustriesCleanupReparsePath '$quotedParent\alias-session')+'|'+(Test-RooIndustriesCleanupReparsePath '$quotedParent\alias-session' -Recurse)+'|'+(Test-RooIndustriesCleanupReparsePath '$quotedParent\link-session')}catch{'link|'+`$_.Exception.Message}"
$lines+="try{'tree|'+(Test-RooIndustriesCleanupReparsePath '$quotedParent\tree-session' -Recurse)}catch{'tree|'+`$_.Exception.Message}"
$lines+='[string]$ExecutionContext.SessionState.LanguageMode'
$probe=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-segment-'+[Guid]::NewGuid().ToString('N')+'.ps1')
try{
    Set-Content -LiteralPath $probe -Value $lines -Encoding UTF8
    $out=@(& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $probe)
}finally{Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue;if(Test-Path -LiteralPath $aliasJunction){[IO.Directory]::Delete($aliasJunction)};Remove-Item -LiteralPath $aliasParent -Recurse -Force -ErrorAction SilentlyContinue}
$failed=@()
foreach($rule in @($rules.Keys)+@($pathRules.Keys)+@($guidRules.Keys)+@($aliasRules.Keys)){
    $bad=@(for($i=0;$i -lt $expected.Count;$i++){if($expected[$i].StartsWith($rule+'|') -and [string]$out[$i] -cne $expected[$i]){[string]$out[$i]}})
    if($bad.Count -gt 0){$failed+=$rule;Write-Output ('FAIL The id rule '+$rule+': '+($bad -join '; '))}else{Write-Output ('PASS The id rule: '+$rule)}
}
Check ([string]$out[-1] -ceq 'ConstrainedLanguage') 'The id rules ran under Constrained Language'
Check ([string]$out[-2] -ceq 'tree|False') ('Under Constrained Language a folder tree with no links is walked to the bottom and passes: '+$out[-2])
Check ([string]$out[-3] -ceq 'link|False|False|True') ('Under Constrained Language a plain folder is not a link and a junction is: '+$out[-3])
Check ($failed.Count -eq 0) ('Every id rule holds '+($failed -join ', '))
