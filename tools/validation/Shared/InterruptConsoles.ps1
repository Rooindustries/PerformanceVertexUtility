$ErrorActionPreference = 'Stop'
$inputReader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Console]::InputEncoding, $true)
try { $job = [IntPtr]::new([long]$inputReader.ReadLine()) }
finally { $inputReader.Dispose() }
Add-Type -Path (Join-Path $PSScriptRoot 'JobChild.cs') -IgnoreWarnings
[SuiteConsoles]::Interrupt($job)
