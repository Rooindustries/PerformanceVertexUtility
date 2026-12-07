param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$common='backend\scripts\BrandCompatibility.Common.ps1'
$native='backend\native\Optimizer.Core\PolicyRootSecurity.cs'
$claims='backend\native\Optimizer.Core\GovernorClaims.cs'
$faults=@{
    'readers-skip-rules'=@(@($native,'if (InstallEntryProblem(entry.FullName, ref own, allowWriters || string.Equals(entry.FullName, exempt, StringComparison.OrdinalIgnoreCase)) is { } problem) return problem;','if (!allowWriters && InstallEntryProblem(entry.FullName, ref own, string.Equals(entry.FullName, exempt, StringComparison.OrdinalIgnoreCase)) is { } problem) return problem;'),@($common,'if($problem=Get-RooIndustriesInstallEntryProblem $child.FullName ($AllowWriters -or $child.FullName -ieq $own)){return $problem}','if(-not $AllowWriters -and ($problem=Get-RooIndustriesInstallEntryProblem $child.FullName ($child.FullName -ieq $own))){return $problem}'))
    'protect-skips-writers'=@(@($native,'allowWriters || string.Equals(entry.FullName, exempt, StringComparison.OrdinalIgnoreCase)','allowWriters || protect || string.Equals(entry.FullName, exempt, StringComparison.OrdinalIgnoreCase)'),@($common,'($AllowWriters -or $child.FullName -ieq $own)','($AllowWriters -or $Protect -or $child.FullName -ieq $own)'))
    'readers-strict'=@(@($native,"bool allowWriters = false)`n    {`n        opened = null;","bool allowWriters = false)`n    {`n        allowWriters = false;`n        opened = null;"),@($common,'$Root=[IO.Path]::GetFullPath($Root).TrimEnd(''\'')','$AllowWriters=$false;$Root=[IO.Path]::GetFullPath($Root).TrimEnd(''\'')'))
    'no-read-retry'=@(,@($claims,'if (attempt < 20) { Thread.Sleep(50); continue; }','if (attempt < 0) { Thread.Sleep(50); continue; }'))
}
if(-not $faults.ContainsKey($Fault)){throw ('Unknown fault '+$Fault)}
foreach($change in $faults[$Fault]){
    $file,$find,$replace=$change
    $text=[IO.File]::ReadAllText((Resolve-Path $file))
    if(([regex]::Matches($text,[regex]::Escape($find))).Count -ne 1){throw ('Fault '+$Fault+' did not apply once to '+$file)}
    [IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
}
Write-Host ('Applied fault '+$Fault)
