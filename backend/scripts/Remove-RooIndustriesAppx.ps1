$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'FullLanguage.Common.ps1')
$ProgressPreference='SilentlyContinue'
try { Remove-AppxPackage -User $env:ROO_INDUSTRIES_APPX_USER_SID -Package $env:ROO_INDUSTRIES_APPX_PACKAGE -ErrorAction Stop; exit 0 } catch { [Console]::Error.WriteLine((@{message=$_.Exception.Message;hresult=$_.Exception.HResult;errorId=$_.FullyQualifiedErrorId;details=$_.ErrorDetails.Message}|ConvertTo-Json -Compress)); exit 1 }
