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
$missed=[Collections.Generic.List[string]]::new()
function Check([bool]$Passed,[string]$Message){if(-not $Passed){$missed.Add($Message);Write-Output ('FAIL '+$Message)}else{Write-Output ('PASS '+$Message)}}
function Switch-LetterCase([string]$Text){-join @($Text.ToCharArray()|ForEach-Object {if([char]::IsUpper($_)){[char]::ToLowerInvariant($_)}else{[char]::ToUpperInvariant($_)}})}
Check ($null -eq (Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription)) 'Missing worker registrations do not invent a session'
$script:fixtureTasks=@([pscustomobject]@{TaskName=$current;Description=$description})
Check ((Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription).TaskName -ceq $current) 'The current worker name is recognized'
$script:fixtureTasks=@([pscustomobject]@{TaskName=$legacy;Description=$oldDescription})
Check ((Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription).TaskName -ceq $legacy) 'Legacy worker registrations remain addressable'
$script:fixtureTasks=@([pscustomobject]@{TaskName=$current;Description='Roo Industries protected game session | owner | ROOT'})
Check ((Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription).TaskName -ceq $current) 'A worker registered from the folder in other letter case is still found'
foreach($other in @('Roo Industries protected game session | OWNER | root','Roo Industries Protected Game Session | owner | root','Roo Industries protected game session | owner | root2','Roo Industries protected game session | owner | root | x',('Roo Industries protected game session | owner | ro'+[char]0xAD+'ot'))){
    $script:fixtureTasks=@([pscustomobject]@{TaskName=$current;Description=$other})
    $rejected=$false;try{Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription|Out-Null}catch{$rejected=$true}
    Check $rejected ('Only the folder''s letter case may differ from the registered description: '+$other)
}
$script:fixtureTasks[0].Description='another owner or folder'
$rejected=$false;try{Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription|Out-Null}catch{$rejected=$true}
Check $rejected 'A matching legacy name does not authorize a different owner or state folder'
$script:fixtureTasks=@([pscustomobject]@{TaskName=$legacy;Description=$oldDescription},[pscustomobject]@{TaskName=$current;Description=$description})
$rejected=$false;try{Find-RooIndustriesCompatibleTask $current $legacy $description $oldDescription|Out-Null}catch{$rejected=$true}
Check $rejected 'Ambiguous old and new registrations cannot silently select a worker'
$scheduled=[Collections.ArrayList]::new()
function Register-ScheduledTask{
    [CmdletBinding()]param([string]$TaskName,[string]$Description,$Action,$Principal,$Settings,$Trigger,[switch]$Force)
    $null=$scheduled.Add([pscustomobject]@{TaskName=$TaskName;Description=$Description;Actions=@($Action);Principal=$Principal;Triggers=@($Trigger);Settings=$Settings})
}
$operations=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-saved-settings-'+[Guid]::NewGuid().ToString('N'))
try{
    $sessionHost=[IO.Directory]::CreateDirectory((Join-Path $operations 'host')).FullName
    [IO.File]::WriteAllText((Join-Path $sessionHost 'Optimizer.Host.dll'),'')
    $app=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $watch=@{Action='WatchAtSignIn';OperationsRoot=$operations;AppPath=$app;HostDirectory=$sessionHost;DotNetPath=$app;ConfirmApply=$true}
    $script:fixtureTasks=@()
    $null=& (Join-Path $PSScriptRoot 'Invoke-ProtectedGameSession.ps1') @watch
    Check ($scheduled.Count -eq 1) 'Saved launch settings register one sign-in task'
    $saved=$scheduled[0];$at=$saved.Description.LastIndexOf(' | ')+3;$registered=$saved.Description
    foreach($case in @(
        @{name='the folder in other letter case';description=$saved.Description.Substring(0,$at)+(Switch-LetterCase $saved.Description.Substring($at));same=$true},
        @{name='the product and owner in other letter case';description=$saved.Description.Substring(0,$at).ToLowerInvariant()+$saved.Description.Substring($at);same=$false})){
        Check ($case.description -cne $registered -and $case.description -ieq $registered) ('The fixture for '+$case.name+' changes the letter case of at least one letter and nothing else')
        $saved.Description=$case.description;$script:fixtureTasks=@($saved);$scheduled.Clear()
        $null=& (Join-Path $PSScriptRoot 'Invoke-ProtectedGameSession.ps1') @watch
        Check (($scheduled.Count -eq 0) -eq $case.same) ('Saved launch settings registered with '+$case.name+' are '+$(if($case.same){'kept as they are'}else{'registered again'}))
    }
}finally{Remove-Item -LiteralPath $operations -Recurse -Force -ErrorAction SilentlyContinue}
if($missed.Count){throw ('Brand compatibility checks failed: '+($missed -join ' | '))}
