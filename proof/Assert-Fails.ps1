param([Parameter(Mandatory)][string]$Out,[Parameter(Mandatory)][string]$Expect,[Parameter(Mandatory)][string]$Name)
$lines=@(Get-Content -LiteralPath $Out|Where-Object {$_ -like 'PASS *' -or $_ -like 'FAIL *'})
$lines|ForEach-Object {Write-Output $_}
$expected=@($Expect -split '\|')
$also=@($lines|Where-Object {$line=$_;$line -like 'FAIL *' -and -not @($expected|Where-Object {$line.StartsWith('FAIL '+$_)}).Count})
foreach($line in $also){Write-Output ('ALSO '+$line)}
$missing=@($expected|Where-Object {$e=$_;-not @($lines|Where-Object {$_.StartsWith('FAIL '+$e)}).Count})
foreach($e in $missing){Write-Output ('NOT RED '+$e)}
if($missing.Count -or $also.Count){throw ($Name+' was not red at '+$missing.Count+' expected checks and red at '+$also.Count+' others')}
