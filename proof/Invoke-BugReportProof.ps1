param([string[]]$Fault=@())
$ErrorActionPreference='Stop'
$repo=(Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$out=Join-Path $repo 'artifacts\validation'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$project=Join-Path $repo 'tools\validation\AppSweepUi\AppSweepUi.csproj'
$program=Join-Path $repo 'tools\validation\AppSweepUi\Program.cs'
$c=@{
    il="The live scrubber takes PVU's data location from the resolver PVU stores its data under"
    shorts='Windows reports the short 8.3 forms of the relocated fixture profile and data folder'
    kinds='The sent bug report carries every kind of governor log line'
    email='An email address in a rule name is scrubbed from the sent governor log'
    data="PVU's own data folder outside the profile is scrubbed in its long, short and forward-slash spellings"
    registered='A registered profile with identifying parent folders is scrubbed whole in its long and short spellings'
    privacy='The governor lines in the sent report name no user, profile path, PC or account'
    mixed='A known profile and the data folder are scrubbed whole in a mix of long and short folder names'
    current='The signed-in profile with identifying parent folders is scrubbed whole in long, short and mixed spellings'
    mapped='The fixture maps an unreachable network share to a free drive letter: Network'
    drive='Profiles on an unavailable mapped drive are scrubbed by their long form without a throw or a stall'
    unmapped='The fixture drive mapping is removed'
    grow='A governor log that grows while the report reads it attaches only whole lines within the log budget'
    longonly='A profile with no short name keeps its long form and is still redacted'
    unreadable='A governor log the app cannot read is noted in the report and logs still attach'
    missing='A missing governor log is noted in the report and logs still attach'
    removed='The governor log fixture is removed'
}
$order='il','shorts','kinds','email','data','registered','privacy','mixed','current','mapped','drive','unmapped','grow','longonly','unreadable','missing','removed'
$expect=@{'drop-data'='data';'current-no-data'='il';'leaf-only'='registered';'whole-only'='mixed';'drop-email'='email';'any-drive'='drive';'unbounded-tail'='grow'}
$baseRed='il','email','data','registered','mixed','current','drive','grow'
$failed=@()
foreach($name in @(if($Fault.Count){$Fault}else{'head'})){
    $diff=Join-Path $PSScriptRoot ('faults\'+$name+'.diff')
    if($name -ne 'head'){& git -C $repo apply $diff; if($LASTEXITCODE -ne 0){throw ('Fault did not apply: '+$name)}}
    if($name -eq 'base'){
        $text=[IO.File]::ReadAllText($program)
        [IO.File]::WriteAllText($program,$text.Replace('if (!condition) throw new InvalidOperationException(message);','if (!condition) { Console.WriteLine("FAIL " + message); return; }'))
    }
    $log=Join-Path $out ($name+'.log')
    $ErrorActionPreference='Continue'
    $clock=[Diagnostics.Stopwatch]::StartNew()
    & dotnet run --project $project --configuration Release -- bug-report *> $log
    $exit=$LASTEXITCODE
    $ErrorActionPreference='Stop'
    if($name -eq 'base'){& git -C $repo checkout -- $program}
    if($name -ne 'head'){& git -C $repo apply -R $diff; if($LASTEXITCODE -ne 0){throw ('Fault did not revert: '+$name)}}
    $lines=@(Get-Content -LiteralPath $log)
    $passed=@($order | Where-Object {$k=$_; @($lines | Where-Object {$_.StartsWith('PASS '+$c[$k])}).Count})
    $reds=@($order | Where-Object {$k=$_; @($lines | Where-Object {$_.StartsWith('FAIL '+$c[$k])}).Count})
    $flat=((Get-Content -LiteralPath $log -Raw) -replace '\s+','')
    $error1=if($flat -match 'InvalidOperationException:(.{0,220})'){$Matches[0]}else{''}
    Write-Output ('RESULT '+$name+' exit '+$exit+' in '+[int]$clock.Elapsed.TotalSeconds+' s; governor checks passed '+$passed.Count+'/'+$order.Count+' ('+($passed -join ',')+'); soft fails ('+($reds -join ',')+'); '+$error1.Substring(0,[Math]::Min(160,$error1.Length)))
    @($lines | Where-Object {$_ -match '^(FAIL|PASS) (Profiles on an unavailable|A governor log that grows)'}) | ForEach-Object { Write-Output ('  '+$_) }
    if($name -eq 'head'){
        if($exit -ne 0 -or $passed.Count -ne $order.Count -or -not ($lines | Where-Object {$_ -match '^Completed \d+ bug report checks\.'})){$failed+=$name}
    } elseif($name -eq 'base'){
        if(@($baseRed | Where-Object {$reds -notcontains $_}).Count){$failed+=$name}
    } elseif($exit -eq 0 -or -not $error1.Contains('InvalidOperationException:'+($c[$expect[$name]] -replace '\s+',''))){$failed+=$name}
}
if($failed.Count){throw ('Not as expected: '+($failed -join ', '))}
