function New-RooIndustriesRegistryRedirect([string]$Kind) {
    $run=[Guid]::NewGuid().ToString('N')
    $redirect=[pscustomobject]@{Run=$run;Key='Software\RooIndustries'+$Kind+'Fixture-'+$run;Files=New-Object System.Collections.Generic.List[string]}
    [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($redirect.Key).Dispose()
    return $redirect
}

function Add-RooIndustriesRegistryRedirectFile($Redirect,[string]$Folder) {
    $path=Join-Path $Folder 'ROO_INDUSTRIES_TEST_REGISTRY_ROOT.txt'
    $stream=[IO.File]::Open($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    $Redirect.Files.Add($path)
    try {$bytes=[Text.Encoding]::ASCII.GetBytes($Redirect.Run+' '+$Redirect.Key);$stream.Write($bytes,0,$bytes.Length)} finally {$stream.Dispose()}
}

function Remove-RooIndustriesRegistryRedirect($Redirect) {
    if(-not $Redirect){return}
    $problems=New-Object System.Collections.Generic.List[string]
    foreach($path in $Redirect.Files){
        try {if((Test-Path -LiteralPath $path) -and [IO.File]::ReadAllText($path).StartsWith($Redirect.Run+' ',[StringComparison]::Ordinal)){Remove-Item -LiteralPath $path -Force}}
        catch {$problems.Add('Registry redirect file '+$path+': '+$_.Exception.Message)}
    }
    try {[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($Redirect.Key,$false)} catch {$problems.Add('Fixture key '+$Redirect.Key+': '+$_.Exception.Message)}
    if($problems.Count){throw ($problems -join '; ')}
}

function Get-RooIndustriesMachineKeySnapshot([string[]]$Paths=@('SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots','SOFTWARE\RooIndustries\OptimizationSuite\SuspendedForMove')) {
    return (ConvertTo-Json -Compress -Depth 4 -InputObject @(foreach($path in $Paths){
        $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path)
        if(-not $key){[ordered]@{path=$path;key='absent'};continue}
        try {
            [ordered]@{path=$path;key='subkeys '+$key.SubKeyCount}
            foreach($name in @($key.GetValueNames()|Sort-Object)){[ordered]@{path=$path;name=$name;kind=[string]$key.GetValueKind($name);data=$key.GetValue($name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)}}
        }
        finally {$key.Dispose()}
    }))
}

function ConvertFrom-RooIndustriesMachineKeySnapshot([string]$Snapshot) {
    $names=[ordered]@{}
    foreach($row in (ConvertFrom-Json $Snapshot)){
        if($row.PSObject.Properties['key']){$names[$row.path+' key']=$row.key}else{$names[$row.path+" value '"+$row.name+"'"]=$row.kind+' '+(ConvertTo-Json -Compress -Depth 2 -InputObject $row.data)}
    }
    return $names
}

function Compare-RooIndustriesMachineKeySnapshot([string]$Before,[string]$After) {
    $old=ConvertFrom-RooIndustriesMachineKeySnapshot $Before;$new=ConvertFrom-RooIndustriesMachineKeySnapshot $After
    foreach($name in @($old.Keys)+@($new.Keys|Where-Object {-not $old.Contains($_)})){
        if($new[$name] -cne $old[$name]){$name+' before '+$(if($old.Contains($name)){$old[$name]}else{'absent'})+', after '+$(if($new.Contains($name)){$new[$name]}else{'absent'})}
    }
}

function Remove-RooIndustriesRecordedAbsentNames([string]$Before,[string]$ProductFolder,[scriptblock]$Created) {
    $folder=$ProductFolder.TrimEnd('\')+'\'
    $processes=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($folder,[StringComparison]::OrdinalIgnoreCase)})
    $tasks=@(Get-ScheduledTask|Where-Object {$_.TaskName -match '^(RooIndustriesOptimizationSuite|RooOptimizationSuite)\.|^Roo Protected Session |^Roo Industries Protected Session |^RooIndustries\.Timer\.' -and $_.State -in 'Running','Queued'})
    if($processes.Count -or $tasks.Count){throw ('A product process or task from '+$folder+' is still running, so the machine keys it could write to were kept.')}
    $old=ConvertFrom-RooIndustriesMachineKeySnapshot $Before
    foreach($path in @($old.Keys|Where-Object {$_.EndsWith(' key')}|ForEach-Object {$_.Substring(0,$_.Length-4)})){
        $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path,$true)
        if(-not $key){continue}
        try {
            foreach($name in @($key.GetValueNames())){
                if(-not $old.Contains($path+" value '"+$name+"'") -and (& $Created $path $name ([string]$key.GetValue($name)))){$key.DeleteValue($name);'Removed '+$path+' value '+$name+', which the snapshot recorded as absent'}
            }
            $empty=$key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0
        } finally {$key.Dispose()}
        if($empty -and $old[$path+' key'] -ceq 'absent'){[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKey($path);'Removed '+$path+', which the snapshot recorded as absent'}
    }
}

function Assert-RooIndustriesDisposableMachine {
    if($env:GITHUB_ACTIONS -eq 'true' -and $env:RUNNER_ENVIRONMENT -eq 'github-hosted'){return}
    $marker=Join-Path $env:ProgramData 'RooIndustries-disposable-test-vm.txt'
    $file=Get-Item -LiteralPath $marker -ErrorAction SilentlyContinue
    if($file -and [IO.File]::ReadAllText($marker).Trim() -ceq 'disposable test VM session' -and $file.LastWriteTimeUtc -gt (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime() -and (Get-Acl -LiteralPath $marker).GetOwner([Security.Principal.SecurityIdentifier]).Value -in 'S-1-5-32-544','S-1-5-18'){return}
    throw ('This suite writes the real Roo Industries machine keys, so it runs only on a GitHub-hosted runner or a test VM session whose booking wrote '+$marker+' after boot.')
}

function Assert-RooIndustriesHostReadsRedirect([string]$HostDirectory,[string]$DotNetPath) {
    foreach($command in @(,@($DotNetPath,(Join-Path $HostDirectory 'Optimizer.Host.dll')))+@(Get-Item -LiteralPath (Join-Path $HostDirectory 'session\RooIndustries.SessionHost.exe') -ErrorAction SilentlyContinue|ForEach-Object {,@($_.FullName)})){
        $folder=Split-Path $command[-1] -Parent
        $probe=[pscustomobject]@{Run=[Guid]::NewGuid().ToString('N');Key='';Files=New-Object System.Collections.Generic.List[string]}
        $probe.Key='Software\RooIndustriesProbeFixture-'+$probe.Run
        $text=''
        try {
            Add-RooIndustriesRegistryRedirectFile $probe $folder
            $start=[Diagnostics.ProcessStartInfo]::new($command[0],$(if($command.Count -gt 1){'"'+$command[1]+'"'}else{''}))
            $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
            $start.EnvironmentVariables.Remove('ROO_INDUSTRIES_TEST_REGISTRY_ROOT')
            $child=[Diagnostics.Process]::Start($start)
            try {$errors=$child.StandardError.ReadToEndAsync();$text=$child.StandardOutput.ReadToEnd()+$errors.Result;if(-not $child.WaitForExit(30000)){$child.Kill();$text=''}} finally {$child.Dispose()}
        } finally {foreach($path in $probe.Files){Remove-Item -LiteralPath $path -Force}}
        if(-not $text.Contains('does not name an existing run-owned fixture key')){throw ('The host in '+$folder+' does not read the test registry file, so it would write the real Roo Industries machine keys. Pass a host published with GovernorTestHooks=true.')}
    }
}
