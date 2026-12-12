param([Parameter(Mandatory=$true)][string]$Script,[Parameter(Mandatory=$true)][string]$OutDir)
$ErrorActionPreference='Stop'
New-Item -ItemType Directory -Path $OutDir -Force|Out-Null
function Check([bool]$Condition,[string]$Message,[string]$Detail=''){if(-not $Condition){throw ($Message+' '+$Detail)}}
$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile($Script,[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'Fixture source does not parse'}
$appRoot=Join-Path $OutDir ('staged-'+[Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory((Join-Path $appRoot 'backend\scripts'))
$staging=@($ast.EndBlock.Statements|Where-Object {$text=$_.Extent.Text;($text -like 'Copy-Item *' -and $text.EndsWith("-Destination (Join-Path `$appRoot 'backend\scripts')")) -or $text -eq ". (Join-Path `$appRoot 'backend\scripts\BrandCompatibility.Common.ps1')"})
if(@($staging|Where-Object {$_.Extent.Text.StartsWith('. ')}).Count -ne 1){throw 'Fixture staging entry points were not uniquely found'}
$fixtureScript=$Script
$Script=Join-Path $PSScriptRoot '..\..\..\backend\scripts\Invoke-GovernorSetup.ps1'
foreach($node in $staging){. ([scriptblock]::Create($node.Extent.Text))}
$Script=$fixtureScript
foreach($name in 'Stop-FixtureRow','New-FixtureJob'){
    $nodes=@($ast.FindAll({param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    },$true))
    if($nodes.Count -ne 1){throw "Expected one $name in $Script"}
    . ([scriptblock]::Create($nodes[0].Extent.Text))
}
$rows=@();$ping=Join-Path $env:SystemRoot 'System32\ping.exe'
function Stop-FixturePings($Processes){
 $errors=@()
 foreach($process in $Processes){
  if(-not $process){continue}
  try{
   if(-not $process.HasExited){$process.Kill()}
   if(-not $process.WaitForExit(5000)){throw 'exit not confirmed'}
  }catch{$errors+="ping pid=$($process.Id): $($_.Exception.Message)"}
  finally{$process.Dispose()}
 }
 if($errors){throw ($errors -join '; ')}
}
foreach($stale in @($true,$false)){
 $process=Start-Process -FilePath $ping -ArgumentList @('-n','900','127.0.0.1') -WindowStyle Hidden -PassThru
 try{
  $null=$process.Handle
  $leftover=Get-CimInstance Win32_Process -Filter ('ProcessId='+$process.Id)
  if($stale){$leftover=[pscustomobject]@{ProcessId=$leftover.ProcessId;CreationDate=$leftover.CreationDate.AddSeconds(-1);ExecutablePath=$leftover.ExecutablePath;CommandLine=$leftover.CommandLine}}
  $stopError=$null
  try {Stop-FixtureRow $leftover} catch {$stopError=$_.Exception.Message}
  if($stale){Start-Sleep -Milliseconds 300}else{[void]$process.WaitForExit(5000)}
  $process.Refresh();$rows+=@{case=$(if($stale){'stale-identity'}else{'matching-identity'});passed=($process.HasExited -ne $stale -and $null -eq $stopError);error=$stopError}
 }finally{Stop-FixturePings $process}
}
$launcher=Join-Path $appRoot 'backend\scripts\Start-RooIndustriesHelper.cmd'
$job=New-FixtureJob $launcher (Join-Path $PSScriptRoot 'FixtureJob.cs')
$parent=$null
try {
    $parent=Start-Process -FilePath $env:ComSpec -ArgumentList ('/d /c call "'+$launcher+'"') -PassThru
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($job.Active -lt 2 -and -not $parent.HasExited -and $clock.ElapsedMilliseconds -lt 15000){
        Start-Sleep -Milliseconds 50
    }
    $started=$job.Active -ge 2
    $job.Dispose()
    $job=$null
    $rows+=@{case='launcher-and-child-exit';passed=($started -and $parent.WaitForExit(10000))}
} finally {
    try {if($job){$job.Dispose()}} finally {Stop-FixturePings $parent}
}
$rows|ConvertTo-Json -Depth 4|Set-Content -LiteralPath (Join-Path $OutDir 'cleanup-identity.json') -Encoding UTF8
foreach($row in $rows){$(if($row.passed){'PASS '}else{'FAIL '})+$row.case+$(if($row.error){': '+$row.error})}
exit [int](@($rows|Where-Object {-not $_.passed}).Count -gt 0)
