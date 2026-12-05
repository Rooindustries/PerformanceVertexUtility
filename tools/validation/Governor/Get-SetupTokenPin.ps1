param([string]$Setup=(Join-Path $PSScriptRoot '../../../backend/scripts/Invoke-GovernorSetup.ps1'),[switch]$Save)
$ErrorActionPreference='Stop'
$tokens=$null
[void][Management.Automation.Language.Parser]::ParseInput([IO.File]::ReadAllText($Setup),[ref]$tokens,[ref]$null)
$lines=[Collections.Generic.List[string]]::new()
$line=@()
foreach($token in $tokens){
    if($token.Kind -eq 'NewLine' -or $token.Kind -eq 'EndOfInput'){$lines.Add($line -join "`t");$line=@();continue}
    if($token.Kind -eq 'Comment' -and $token.Text -notmatch '^#requires'){continue}
    $text=$token.Text.Replace("`r`n","`n").Replace('\','\\').Replace("`n",'\n').Replace("`r",'\r').Replace("`t",'\t')
    $line+=[string]$token.Kind+' '+$text
}
$listing=($lines -join "`n")+"`n"
$hash=[BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($listing))).Replace('-','').ToLowerInvariant()
$pin='sha256 '+$hash+"`n"+$listing
if($Save){[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'setup-token-pin.txt'),$pin)}else{$pin}
