param([Parameter(Mandatory = $true)][ValidatePattern('^(?:[0-9A-F]{2})+$')][string]$Root)
$ErrorActionPreference = 'Stop'
$bytes = [byte[]]::new($Root.Length / 2)
for ($index = 0; $index -lt $bytes.Length; $index++) { $bytes[$index] = [Convert]::ToByte($Root.Substring(2 * $index, 2), 16) }
$folder = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
$receipt = [IO.File]::ReadAllText([IO.Path]::Combine($folder, 'startup.json')) | ConvertFrom-Json
if ($receipt.script -ine $PSCommandPath) { throw 'The timer startup registration names another script; turn the setting on again.' }
if (@($receipt.verify).Count -eq 0) { throw 'The timer startup registration lists no helper files to check; turn the setting on again.' }
foreach ($file in @($receipt.verify)) {
    if ((Get-FileHash -LiteralPath $file.location -Algorithm SHA256).Hash -cne $file.hash) { throw 'The timer helper changed; review its startup registration again.' }
}
$command = @($receipt.command)
$rest = @($command | Select-Object -Skip 1)
& $command[0] @rest '--timer-autostart' $folder
exit $LASTEXITCODE
