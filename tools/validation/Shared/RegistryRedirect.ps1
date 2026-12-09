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

function Get-RooIndustriesMachineKeySnapshot {
    return (@(foreach($path in @('SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots','SOFTWARE\RooIndustries\OptimizationSuite\SuspendedForMove')){
        $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path)
        if(-not $key){$path+' absent';continue}
        try {$path+' keys '+$key.SubKeyCount+' '+(@($key.GetValueNames()|Sort-Object|ForEach-Object {$_+'='+$key.GetValueKind($_)+':'+[string]$key.GetValue($_,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)}) -join '|')}
        finally {$key.Dispose()}
    }) -join "`n")
}

function Compare-RooIndustriesMachineKeySnapshot([string]$Before,[string]$After) {
    $old=$Before -split "`n";$new=$After -split "`n"
    for($i=0;$i -lt $old.Count;$i++){
        if($new[$i] -cne $old[$i]){$path=$old[$i].Split(' ')[0];$path+' before "'+$old[$i].Substring($path.Length+1)+'", after "'+$new[$i].Substring($path.Length+1)+'"'}
    }
}

function Assert-RooIndustriesDisposableMachine {
    if(($env:GITHUB_ACTIONS -eq 'true' -and $env:RUNNER_ENVIRONMENT -eq 'github-hosted') -or (Get-CimInstance Win32_ComputerSystem).Manufacturer -eq 'QEMU'){return}
    throw 'This suite writes the real Roo Industries machine keys, so it runs only on a GitHub-hosted runner or the disposable test VM.'
}
