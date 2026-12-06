param([Parameter(Mandatory)][string]$Fault)
$ErrorActionPreference='Stop'
$faults=@{
    'explicit-entry-read'=@('backend\native\Optimizer.Core\PolicyRootSecurity.cs','descriptor = new RawSecurityDescriptor(own, 0).ControlFlags.HasFlag(ControlFlags.DiscretionaryAclAutoInherited) ? own : NativeFiles.AutoInherited(descriptor, own, info.IsDirectory);','descriptor = own;')
}
$file,$find,$replace=$faults[$Fault]
$text=[IO.File]::ReadAllText((Resolve-Path $file))
if(-not $text.Contains($find)){throw ('Fault '+$Fault+' did not apply')}
[IO.File]::WriteAllText((Resolve-Path $file),$text.Replace($find,$replace),[Text.UTF8Encoding]::new($text.StartsWith([char]0xFEFF)))
Write-Host ('Applied fault '+$Fault)
