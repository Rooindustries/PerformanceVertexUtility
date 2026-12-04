param([Parameter(Mandatory=$true)][string]$UserSid,[Parameter(Mandatory=$true)][string]$Package)
$ProgressPreference='SilentlyContinue'
try { Remove-AppxPackage -User $UserSid -Package $Package -ErrorAction Stop; exit 0 } catch { [Console]::Error.WriteLine((@{message=$_.Exception.Message;hresult=$_.Exception.HResult;errorId=$_.FullyQualifiedErrorId;details=$_.ErrorDetails.Message}|ConvertTo-Json -Compress)); exit 1 }
