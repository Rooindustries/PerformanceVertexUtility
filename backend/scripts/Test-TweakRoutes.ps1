param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
$source=(Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
& (Join-Path $PSScriptRoot 'Build-OptimizerHost.ps1') -DotNetPath $DotNetPath
if($LASTEXITCODE -ne 0){throw 'The optimizer helper did not build.'}
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
if(-not $DotNetPath){$DotNetPath=Get-RooIndustriesDevelopmentDotNet (Join-Path $source 'backend\bin\optimizer')}
$DotNetPath=(Get-Command -Name $DotNetPath -CommandType Application -ErrorAction Stop|Select-Object -First 1).Source
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-tweak-routes-'+[guid]::NewGuid().ToString('N'))
$unmarked=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-tweak-routes-'+[guid]::NewGuid().ToString('N'))
$linkedFixture=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-tweak-routes-'+[guid]::NewGuid().ToString('N'))
$outside=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-tweak-routes-'+[guid]::NewGuid().ToString('N'))
$links=@()
$root=Join-Path $work 'repo'
$scripts=Join-Path $root 'backend\scripts'
$wrapper=Join-Path $scripts 'Invoke-WindowsTweaks.ps1'
$router=Join-Path $scripts 'Invoke-RooIndustriesCapability.ps1'
$capability='system-optimizations.windows-settings'
function Assert([bool]$condition,[string]$name){if(-not $condition){throw $name};Write-Host ('PASS '+$name)}
function Read-Json($lines){($lines -join [Environment]::NewLine)|ConvertFrom-Json}
function Save($path,$value){[IO.File]::WriteAllText($path,($value|ConvertTo-Json -Depth 20),[Text.UTF8Encoding]::new($false))}
function Get-SourceBuildState {
    $files=@(Get-ChildItem -LiteralPath (Join-Path $source 'backend\native') -Recurse -File -Force)
    $lines=@($files|Sort-Object FullName|ForEach-Object {$_.FullName+'|'+$_.Length+'|'+$_.LastWriteTimeUtc.Ticks})
    return ($lines -join "`n")
}
try {
    $sourceBefore=Get-SourceBuildState
    New-RooIndustriesFixtureFolder $work
    $backend=[IO.Directory]::CreateDirectory((Join-Path $root 'backend')).FullName
    foreach($name in @('scripts','capabilities','catalogs','profiles')){
        Copy-Item -LiteralPath (Join-Path $source ('backend\'+$name)) -Destination $backend -Recurse
    }
    $hostDirectory=Join-Path $root 'backend\bin\optimizer'
    $redirected=Join-Path $work 'inherited'
    $inherited=@{BaseOutputPath=(Join-Path $redirected 'bin\');BaseIntermediateOutputPath=(Join-Path $redirected 'obj\')}
    $previous=@{}
    foreach($name in @($inherited.Keys)){$previous[$name]=[Environment]::GetEnvironmentVariable($name)}
    foreach($name in @($inherited.Keys)){[Environment]::SetEnvironmentVariable($name,$inherited[$name])}
    $hooks=@('-p:GovernorTestHooks=true')
    try {Publish-RooIndustriesValidationHost $DotNetPath $source (Join-Path $work 'build') $hostDirectory $hooks}
    finally {foreach($name in @($inherited.Keys)){[Environment]::SetEnvironmentVariable($name,$previous[$name])}}
    Assert (-not(Test-Path -LiteralPath $redirected)) 'Inherited build output settings do not move the test build'
    $scratch=Join-Path $work 'untracked-repo'
    $scratchProject=[IO.Directory]::CreateDirectory((Join-Path $scratch 'backend\native\Optimizer.Host')).FullName
    $console='<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType>'
    $console+='<TargetFramework>net8.0</TargetFramework></PropertyGroup></Project>'
    [IO.File]::WriteAllText((Join-Path $scratchProject 'Optimizer.Host.csproj'),$console)
    [IO.File]::WriteAllText((Join-Path $scratchProject 'Before.cs'),'static class Moved { public const string Name = "moved"; }')
    $git=(Get-Command -Name git.exe -CommandType Application|Select-Object -First 1).Source
    & $git -C $scratch init -q
    & $git -C $scratch add -- 'backend/native/Optimizer.Host/Optimizer.Host.csproj' 'backend/native/Optimizer.Host/Before.cs'
    [IO.File]::Move((Join-Path $scratchProject 'Before.cs'),(Join-Path $scratchProject 'After.cs'))
    [IO.File]::WriteAllText((Join-Path $scratchProject 'Program.cs'),'System.Console.WriteLine(Untracked.Name+Moved.Name);')
    $accented='Caf'+[char]0xE9+'.cs'
    $untracked='static class Untracked { public const string Name = "untracked"; }'
    [IO.File]::WriteAllText((Join-Path $scratchProject $accented),$untracked)
    [IO.Directory]::CreateDirectory((Join-Path $scratchProject 'obj'))|Out-Null
    [IO.File]::WriteAllText((Join-Path $scratchProject 'obj\stray.txt'),'build output')
    $scratchBuild=Join-Path $work 'untracked-build'
    Publish-RooIndustriesValidationHost $DotNetPath $scratch $scratchBuild (Join-Path $work 'untracked-host')
    $staged=Join-Path $scratchBuild 'source\backend\native\Optimizer.Host'
    $reached=Test-Path -LiteralPath (Join-Path $staged 'Program.cs')
    $reached=$reached -and (Test-Path -LiteralPath (Join-Path $staged $accented))
    $strayed=Test-Path -LiteralPath (Join-Path $staged 'obj\stray.txt')
    Assert ($reached -and -not $strayed) 'Untracked sources, a non-ASCII name too, reach the staged build without build output'
    $renamed=(Test-Path -LiteralPath (Join-Path $staged 'After.cs')) -and -not(Test-Path -LiteralPath (Join-Path $staged 'Before.cs'))
    Assert $renamed 'A source renamed without staging builds from its new name only'
    $hostDll=Join-Path $hostDirectory 'Optimizer.Host.dll'
    $core=[IO.File]::ReadAllBytes((Join-Path $hostDirectory 'Optimizer.Core.dll'))
    $coreText=[Text.Encoding]::Unicode.GetString($core)+[Text.Encoding]::Unicode.GetString($core,1,$core.Length-1)
    Assert ($coreText.Contains('roo-industries-fixture.marker')) 'The test helper carries the tweak fixture folder'
    $fixture=Join-Path $work 'fixture.json'
    $null=& $wrapper -Action CreateFixture -FixturePath $fixture -ConfirmApply -DotNetPath $DotNetPath
    $OutputEncoding=[Text.UTF8Encoding]::new($false)
    $constructor=Join-Path $work 'constructor.json'
    $edge=@{Section='User';Path='SOFTWARE\Policies\Microsoft\Edge';Name='AIGenThemesEnabled';ValueOn='1';ValueOff='0'}
    $own=@{Section='User';Path='SOFTWARE\RooIndustriesTweakRoutes';Name='Probe';ValueOn='1';ValueOff='0'}
    $switches=@{edge=@{Type='Gp';Header='Edge';Params=$edge};own=@{Type='Gp';Header='Own';Params=$own}}
    Save $constructor @{switches=$switches}
    $import=@{schemaVersion=1;repoRoot=$root;confirm=$true;fixturePath=$fixture;customSettingsPath=$constructor}
    $null=($import|ConvertTo-Json)|& $DotNetPath $hostDll 'tweak-custom-import' '-'
    $imported=Join-Path $work 'settings\custom-windows-settings.json'
    Assert ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $imported)) 'Custom settings import into the fixture folder'
    $catalog=Read-Json (& $router -CapabilityId $capability -Action preview -FixtureRoot $fixture)
    $expectedCatalog=Get-Content -LiteralPath (Join-Path $root 'backend/catalogs/windows-tweaks.json') -Raw|ConvertFrom-Json
    $edgeKey='CurrentUser|'+$edge.Path+'|'+$edge.Name
    $edgeSetting=@($expectedCatalog.settings|Where-Object {
        $keys=@($_.options.changes|ForEach-Object {$_.address.hive+'|'+$_.address.keyPath+'|'+$_.address.valueName})
        $keys -contains $edgeKey
    })[0]
    $merged=$catalog.evidence.data.catalog
    $mergedEdge=@($merged.settings|Where-Object {$_.id -eq $edgeSetting.id})[0]
    $customPresets=@($merged.presets|Where-Object {$_.id -like 'custom.*'}).Count
    $exposed=$catalog.status -eq 'completed' -and $merged.settings.Count -eq ($expectedCatalog.settings.Count+1)
    $edgeGrew=$mergedEdge.options.Count -eq ($edgeSetting.options.Count+1)
    Assert ($exposed -and $edgeGrew -and $customPresets -eq 4) 'Capability preview merges the fixture custom settings into the catalog'
    $requestScript=Join-Path $scripts 'Invoke-WindowsTweakRequest.ps1'
    $accepted=try {
        $null=& $requestScript -Action Preview -FixturePath $fixture -DotNetPath $DotNetPath
        $true
    } catch {$false}
    Assert (-not $accepted) 'A fixture path needs the explicit fixture switch'
    [IO.Directory]::CreateDirectory($unmarked)|Out-Null
    $stray=@{schemaVersion=1;repoRoot=$root;fixturePath=(Join-Path $unmarked 'fixture.json')}|ConvertTo-Json
    $refused=Read-Json ($stray|& $DotNetPath $hostDll 'tweak-catalog' '-')
    $markerRefusal=$refused.error.message -like '*marked test fixture folder*'
    Assert ($refused.status -eq 'failed' -and $markerRefusal) 'A temp folder without the fixture marker is refused'
    New-RooIndustriesFixtureFolder $linkedFixture
    $realStore=Join-Path $outside 'custom-windows-settings.json'
    [IO.Directory]::CreateDirectory($outside)|Out-Null
    [IO.File]::WriteAllText($realStore,'outside the fixture')
    $outsideHash=(Get-FileHash -LiteralPath $realStore).Hash
    $linkedSettings=Join-Path $linkedFixture 'settings'
    $linkedStore=Join-Path $linkedSettings 'custom-windows-settings.json'
    $linkedImport=@{schemaVersion=1;repoRoot=$root;confirm=$true;fixturePath=(Join-Path $linkedFixture 'fixture.json')}
    $linkedImport.customSettingsPath=$constructor
    foreach($kind in 'Junction','SymbolicLink'){
        if($kind -eq 'Junction'){
            $links+=,@('folder',$linkedSettings)
            New-Item -ItemType Junction -Path $linkedSettings -Target $outside|Out-Null
        } else {
            [IO.Directory]::CreateDirectory($linkedSettings)|Out-Null
            $links+=,@('file',$linkedStore)
            New-Item -ItemType SymbolicLink -Path $linkedStore -Target $realStore|Out-Null
        }
        foreach($action in 'tweak-catalog','tweak-custom-import'){
            $linkedReply=Read-Json (($linkedImport|ConvertTo-Json)|& $DotNetPath $hostDll $action '-')
            $refusedLink=$linkedReply.error.message -like '*marked test fixture folder*'
            $untouched=(Get-FileHash -LiteralPath $realStore).Hash -eq $outsideHash
            $name='A '+$kind+' inside the fixture is refused before '+$action+' opens the settings'
            Assert ($linkedReply.status -eq 'failed' -and $refusedLink -and $untouched) $name
        }
        if($kind -eq 'Junction'){[IO.Directory]::Delete($linkedSettings)}
    }
    $preview=Join-Path $work 'preview.json';$request=Join-Path $work 'request.json'
    Save $request @{schemaVersion=1;repoRoot=$root;fixturePath=$fixture;profileId='route-test';presetId='explorer-details';outputPath=$preview}
    $carried=try {
        $null=& $requestScript -Action Preview -RequestPath $request -DotNetPath $DotNetPath
        $true
    } catch {$false}
    Assert (-not $carried -and -not (Test-Path $preview)) 'A fixture path inside the request is refused'
    Save $request @{schemaVersion=1;repoRoot=$root;profileId='route-test';presetId='explorer-details';outputPath=$preview}
    $route=@{CapabilityId=$capability;FixtureRoot=$fixture;RequestPath=$request}
    $planned=Read-Json (& $router @route -Action preview)
    Assert ($planned.status -eq 'completed' -and (Test-Path $preview)) 'Capability request creates a reviewed profile plan'
    $hash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash
    Save $request @{schemaVersion=1;repoRoot=$root;previewPath=$preview;reviewHash=$hash;confirm=$true}
    $without=Read-Json (& $router @route -Action apply)
    Assert ($without.status -eq 'approval-required') 'A true confirmation in the payload cannot bypass the router approval gate'
    $applied=Read-Json (& $router @route -Action apply -ConfirmApply)
    Assert ($applied.status -eq 'completed' -and $applied.changed -and $applied.evidence.data.state.profiles.Count -eq 1) 'Capability apply dispatches the real shared planner against its isolated file fixture'
    $replayed=Read-Json (& $router @route -Action apply -ConfirmApply)
    Assert ($replayed.status -eq 'completed' -and -not $replayed.changed -and $replayed.evidence.data.replayed) 'Capability retry reports that it did not write settings again'
    $empty=Join-Path $work 'empty.json';[IO.File]::WriteAllText($empty,'[]')
    $restore=Join-Path $work 'restore.json'
    $null=& $wrapper -Action Preview -FixturePath $fixture -ProfileId 'route-test' -SelectionsPath $empty -OutputPath $restore -DotNetPath $DotNetPath
    $restored=Read-Json (& $wrapper -Action Restore -FixturePath $fixture -PreviewPath $restore -ReviewHash (Get-FileHash $restore).Hash -ConfirmApply -DotNetPath $DotNetPath)
    Assert ($restored.status -eq 'completed' -and $restored.data.state.profiles.Count -eq 0) 'Explicit empty selection restores the profile through the public wrapper'
    $raw=[IO.File]::ReadAllText($fixture)|ConvertFrom-Json
    Assert (@($raw.keys.PSObject.Properties).Count -eq 0) 'Public restore removes the fixture-created setting keys'
    $lost=Join-Path $work 'lost-pipe.json';$lostRequest=Join-Path $work 'lost-pipe-request.json';$heldAt=Join-Path $work 'lost-pipe-held.txt'
    $null=& $wrapper -Action Preview -FixturePath $fixture -ProfileId 'lost-pipe' -PresetId 'explorer-details' -OutputPath $lost -DotNetPath $DotNetPath
    $lostHash=(Get-FileHash -LiteralPath $lost).Hash
    Save $lostRequest @{schemaVersion=1;repoRoot=$root;fixturePath=$fixture;previewPath=$lost;reviewHash=$lostHash;confirm=$true}
    $parentExe=Join-Path $work 'pipe-parent.exe'
    Add-Type -OutputType ConsoleApplication -OutputAssembly $parentExe -TypeDefinition @'
using System; using System.Diagnostics; using System.IO; using System.Threading;
public static class PipeParent {
    public static void Main(string[] args) {
        var child = Process.Start(new ProcessStartInfo(args[0], "\"" + args[1] + "\" tweak-apply -") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true });
        child.StandardInput.Write(File.ReadAllText(args[2])); child.StandardInput.Close();
        child.ErrorDataReceived += (s, e) => { }; child.BeginErrorReadLine();
        string line;
        while ((line = child.StandardOutput.ReadLine()) != null) if (line == "ROO_INDUSTRIES_HOLD") { File.WriteAllText(args[3], child.Id.ToString()); break; }
        Thread.Sleep(600000);
    }
}
'@
    [IO.File]::WriteAllText($fixture+'.hold','')
    $pipeParent=Start-Process -FilePath $parentExe -ArgumentList @('"'+$DotNetPath+'"','"'+$hostDll+'"','"'+$lostRequest+'"','"'+$heldAt+'"') -WindowStyle Hidden -PassThru
    $null=$pipeParent.Handle
    $deadline=[DateTime]::UtcNow.AddSeconds(120)
    while(-not (Test-Path -LiteralPath $heldAt) -and -not $pipeParent.HasExited -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 100}
    Assert (Test-Path -LiteralPath $heldAt) 'The real helper is held in a Windows Tweaks apply its parent started with piped output'
    $changing=[Diagnostics.Process]::GetProcessById([int][IO.File]::ReadAllText($heldAt));$null=$changing.Handle
    $pipeParent.Kill();[void]$pipeParent.WaitForExit(15000)
    [IO.File]::Delete($fixture+'.hold')
    Assert ($changing.WaitForExit(60000) -and $changing.ExitCode -eq 0) 'The real helper whose parent closed mid-change finishes the apply past its lost output'
    $retry=Read-Json (& $wrapper -Action Apply -FixturePath $fixture -PreviewPath $lost -ReviewHash $lostHash -ConfirmApply -DotNetPath $DotNetPath)
    $written=@(([IO.File]::ReadAllText($fixture)|ConvertFrom-Json).keys.PSObject.Properties).Count -gt 0
    Assert ($written -and $retry.status -eq 'completed' -and $retry.data.replayed) 'Its settings are in the fixture and its journal recorded the apply, so a retry writes nothing again'
    $sourceAfter=Get-SourceBuildState
    Assert ($sourceAfter -ceq $sourceBefore) 'The run leaves the source build files untouched'
} finally {
    foreach($open in @($pipeParent,$changing)){if($open){try{if(-not $open.HasExited){$open.Kill();[void]$open.WaitForExit(15000)}}catch{};$open.Dispose()}}
    foreach($link in $links){
        try {$attributes=[IO.File]::GetAttributes($link[1])}
        catch [IO.FileNotFoundException],[IO.DirectoryNotFoundException] {continue}
        $isLink=$attributes -band [IO.FileAttributes]::ReparsePoint
        if($isLink -and $link[0] -eq 'folder'){[IO.Directory]::Delete($link[1])}
        elseif($isLink){[IO.File]::Delete($link[1])}
    }
    if(Test-Path -LiteralPath $work){Remove-Item -LiteralPath $work -Recurse -Force}
    if(Test-Path -LiteralPath $unmarked){Remove-Item -LiteralPath $unmarked -Recurse -Force}
    if(Test-Path -LiteralPath $linkedFixture){Remove-Item -LiteralPath $linkedFixture -Recurse -Force}
    if(Test-Path -LiteralPath $outside){Remove-Item -LiteralPath $outside -Recurse -Force}
}
