param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$Stage,[Parameter(Mandatory)][string]$OutRoot)
$ErrorActionPreference='Stop'
$dotnet=Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'
$env:DOTNET_CLI_TELEMETRY_OPTOUT='1'
[IO.Directory]::CreateDirectory($OutRoot)|Out-Null
$probe=Join-Path $Source 'tools\validation\ClientBoundary\bin\review2-probe'
& $dotnet publish (Join-Path $Source 'tools\validation\ClientBoundary\ClientBoundary.csproj') -c Release -p:UseSharedCompilation=false -r win-x64 --self-contained false -o $probe *> (Join-Path $OutRoot 'client-probe-build.log')
if($LASTEXITCODE){throw 'Review2 client service probe build failed'}
. (Join-Path $Source 'backend\scripts\Validation.Common.ps1')
. (Join-Path $Source 'tools\scripts\Release.Checks.ps1')
$copy=New-RooIndustriesProtectedFixtureRoot
try{
Get-ChildItem -LiteralPath $Stage -Force|Copy-Item -Destination $copy -Recurse
$fixtureSource=Join-Path $OutRoot 'timer-source'
foreach($file in Get-ChildItem (Join-Path $Source 'backend\native') -File -Recurse){
 $relative=$file.FullName.Substring($Source.Length).TrimStart('\')
 if($relative -match '(^|\\)(obj|bin)(\\|$)'){continue}
 $destination=Join-Path $fixtureSource $relative;[IO.Directory]::CreateDirectory((Split-Path $destination -Parent))|Out-Null;Copy-Item $file.FullName $destination
}
foreach($relative in 'backend\catalogs\adobe-hosts.txt','tools\release\update-keys.json'){$destination=Join-Path $fixtureSource $relative;[IO.Directory]::CreateDirectory((Split-Path $destination -Parent))|Out-Null;Copy-Item (Join-Path $Source $relative) $destination}
$timerPath=Join-Path $fixtureSource 'backend\native\Optimizer.Core\TimerControl.cs'
$text=[IO.File]::ReadAllText($timerPath)
$pattern='(?s)    public static TweakControlRead Read\(ControlAddress address\)\s*\{.*?(?=    public static void Write)'
if([regex]::Matches($text,$pattern).Count -ne 1){throw 'Timer fixture read-method boundary differs'}
$replacement='    public static TweakControlRead Read(ControlAddress address) { throw new InvalidDataException("Fixture timer interval cannot be read."); }'+[Environment]::NewLine
[IO.File]::WriteAllText($timerPath,[regex]::Replace($text,$pattern,$replacement),[Text.UTF8Encoding]::new($false))
& $dotnet build (Join-Path $fixtureSource 'backend\native\Optimizer.Core\Optimizer.Core.csproj') -c Release -p:RooIndustriesRelease=true -p:UseSharedCompilation=false -o (Join-Path $OutRoot 'timer-core') *> (Join-Path $OutRoot 'timer-core-build.log')
if($LASTEXITCODE){throw 'Timer fixture Core build failed'}
Copy-Item (Join-Path $OutRoot 'timer-core\Optimizer.Core.dll') (Join-Path $copy 'app\Optimizer.Core.dll') -Force
$coreSha256=(Get-FileHash -LiteralPath (Join-Path $copy 'app\Optimizer.Core.dll') -Algorithm SHA256).Hash
Write-ReleaseFileManifest (Join-Path $copy 'app') 'RooIndustries.OptimizationSuite.App'
if(@([IO.File]::ReadAllLines((Join-Path $copy 'app\release-files.sha256'))|Where-Object {$_ -ceq ($coreSha256+' Optimizer.Core.dll')}).Count -ne 1){throw 'The timer fixture app list does not name the replaced Core'}
@{clientProbe=(Join-Path $probe 'ClientBoundary.exe');timerAppRoot=$copy;timerCoreSha256=$coreSha256;timerApp=(Join-Path $copy 'app\RooIndustries.OptimizationSuite.App.exe');coreHookOnly=$true;timerFaultSource=$timerPath;timerFaultSha256=(Get-FileHash $timerPath).Hash;stage=$Stage}|ConvertTo-Json|Set-Content (Join-Path $OutRoot 'fixtures.json')
}catch{Remove-RooIndustriesProtectedFixtureRoot $copy;throw}
