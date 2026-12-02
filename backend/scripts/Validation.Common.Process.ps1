if ($null -eq ('RooIndustriesJobChild' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot '..\..\tools\validation\Shared\JobChild.cs') -IgnoreWarnings
}
$null = [RooIndustriesJobChild]::DeadlineRecords
