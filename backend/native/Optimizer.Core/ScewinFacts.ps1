param([Parameter(Mandatory=$true)][ValidateSet('identity','signatures')][string]$Read,[string[]]$Files=@())
$ErrorActionPreference='Stop'
if($Read -eq 'identity'){
    $c=Get-CimInstance Win32_ComputerSystemProduct; $b=Get-CimInstance Win32_BaseBoard; $f=Get-CimInstance Win32_BIOS; $o=Get-CimInstance Win32_OperatingSystem
    [ordered]@{machineId=([string]$c.UUID);board=($b.Manufacturer+' '+$b.Product+' '+$b.Version);bios=($f.Manufacturer+' '+$f.SMBIOSBIOSVersion+$(if($f.ReleaseDate){' '+$f.ReleaseDate.ToUniversalTime().ToString('o')}));boot=$o.LastBootUpTime.ToUniversalTime().ToString('o')}|ConvertTo-Json -Compress
    return
}
ConvertTo-Json -InputObject @($Files|ForEach-Object{$s=Get-AuthenticodeSignature -LiteralPath $_; [ordered]@{name=[IO.Path]::GetFileName($_); status=[string]$s.Status; publisher=[string]$s.SignerCertificate.Subject}}) -Compress
