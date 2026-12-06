param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$faults=@{
    'move-skipped'=@('tools\release\RooIndustries.OptimizationSuite.iss','  Target := ExpandConstant(''{autopf}','  exit; Target := ExpandConstant(''{autopf}')
    'protectable-ignored'=@('backend\native\Optimizer.Core\PolicyRootSecurity.cs','if (asProtected) continue;','if (asProtected && root.Length < 0) continue;')
}
$file,$find,$replace=$faults[$Fault]
$text=[IO.File]::ReadAllText((Resolve-Path $file))
if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply')}
[IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
Write-Host ('Applied fault '+$Fault)
