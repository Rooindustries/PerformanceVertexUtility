param(
    [string]$NvpiExecutablePath,
    [string]$ExportPath,
    [int]$TimeoutSeconds = 10,
    [string]$OutputPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
Open-RooIndustriesReport $OutputPath
Resolve-RooIndustriesCallerPaths @('NvpiExecutablePath') -Read
Resolve-RooIndustriesCallerPaths @('ExportPath')

# This helper is intentionally a normal script: the caller decides whether to
# launch it from an elevated host. It keeps the read-only NVPI probe path exact.
& (Join-Path $PSScriptRoot 'Invoke-NvidiaNipCapabilityProbe.ps1') `
    -NvpiExecutablePath $NvpiExecutablePath `
    -ExportPath $ExportPath `
    -TimeoutSeconds $TimeoutSeconds `
    -OutputPath $RooIndustriesReport.full `
    -AllowReadOnlyNvpiProbe
if (-not $?) { exit $LASTEXITCODE }
