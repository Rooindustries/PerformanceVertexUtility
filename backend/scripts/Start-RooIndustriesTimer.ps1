param([Parameter(Mandatory = $true)][ValidatePattern('^(?:[0-9A-F]{4})+$')][string]$Root)
$ErrorActionPreference = 'Stop'
$folder = -join @(for ($index = 0; $index -lt $Root.Length; $index += 4) { [char][int]('0x' + $Root.Substring($index, 4)) })
$receipt = Get-Content -LiteralPath (Join-Path $folder 'startup.json') -Raw -Encoding UTF8 | ConvertFrom-Json
if ($receipt.script -ine $PSCommandPath) { throw 'The timer startup registration names another script; turn the setting on again.' }
if (@($receipt.verify).Count -eq 0) { throw 'The timer startup registration lists no helper files to check; turn the setting on again.' }
foreach ($file in @($receipt.verify)) {
    if ((Get-FileHash -LiteralPath $file.location -Algorithm SHA256).Hash -cne $file.hash) { throw 'The timer helper changed; review its startup registration again.' }
}
$command = @($receipt.command)
$rest = @($command | Select-Object -Skip 1)
& $command[0] @rest '--timer-autostart' $folder
exit $LASTEXITCODE
