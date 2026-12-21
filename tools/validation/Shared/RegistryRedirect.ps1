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

function Test-RooIndustriesProtectedAtValue($Value) {
    return $Value -is [long] -and $Value -gt 0 -and $Value -le [DateTime]::UtcNow.ToFileTimeUtc()
}

function Remove-RooIndustriesRecordedAbsentNames([string]$Before,[string]$ProductFolder,[System.Collections.IDictionary]$Expected) {
    $folder=$ProductFolder.TrimEnd('\')+'\'
    $processes=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($folder,[StringComparison]::OrdinalIgnoreCase)})
    $tasks=@(Get-ScheduledTask|Where-Object {$_.TaskName -match '^(RooIndustriesOptimizationSuite|RooOptimizationSuite)\.|^Roo Protected Session |^Roo Industries Protected Session |^RooIndustries\.Timer\.' -and $_.State -in 'Running','Queued'})
    if($processes.Count -or $tasks.Count){throw ('A product process or task from '+$folder+' is still running, so the machine keys it could write to were kept.')}
    $old=ConvertFrom-RooIndustriesMachineKeySnapshot $Before
    $listed=@($Expected.Keys)
    foreach($path in @($old.Keys|Where-Object {$_.EndsWith(' key')}|ForEach-Object {$_.Substring(0,$_.Length-4)})){
        $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path,$true)
        if(-not $key){continue}
        try {
            foreach($name in @($key.GetValueNames())){
                $id=$path+" value '"+$name+"'"
                if($old.Contains($id)){continue}
                $value=$key.GetValue($name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                if($id -cin $listed -and $null -ne $Expected[$id] -and (& $Expected[$id] $value)){$key.DeleteValue($name);[pscustomobject]@{Passed=$true;Row='Removed '+$id+', which the snapshot recorded as absent and the run is expected to create'}}
                else{[pscustomobject]@{Passed=$false;Row=$id+' was absent before the run and is now '+[string]$key.GetValueKind($name)+' '+(ConvertTo-Json -Compress -Depth 2 -InputObject $value)+', which is not a name the run is expected to create, so it was kept'}}
            }
            $empty=$key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0
        } finally {$key.Dispose()}
        if($old[$path+' key'] -cne 'absent'){continue}
        if(($path+' key') -cnotin $listed){[pscustomobject]@{Passed=$false;Row=$path+' key was absent before the run and now exists, which is not a key the run is expected to create, so it was kept'}}
        elseif($empty){[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKey($path);[pscustomobject]@{Passed=$true;Row='Removed '+$path+' key, which the snapshot recorded as absent and the run is expected to create'}}
    }
}

function Assert-RooIndustriesDisposableMachine {
    $isDepotRunner = $env:RUNNER_ENVIRONMENT -eq 'self-hosted' -and $env:RUNNER_NAME -like 'depot-*' -and -not [string]::IsNullOrWhiteSpace($env:DEPOT_ORG_ID)
    if($env:GITHUB_ACTIONS -eq 'true' -and ($env:RUNNER_ENVIRONMENT -eq 'github-hosted' -or $isDepotRunner)){return}
    $marker=Join-Path $env:ProgramData 'RooIndustries-disposable-test-vm.txt'
    $file=Get-Item -LiteralPath $marker -ErrorAction SilentlyContinue
    if($file -and [IO.File]::ReadAllText($marker).Trim() -ceq 'disposable test VM session' -and $file.LastWriteTimeUtc -gt (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime() -and (Get-Acl -LiteralPath $marker).GetOwner([Security.Principal.SecurityIdentifier]).Value -in 'S-1-5-32-544','S-1-5-18'){return}
    throw ('This suite writes the real Roo Industries machine keys, so it runs only on a GitHub-hosted runner, a Depot runner in GitHub Actions, or a test VM session whose booking wrote '+$marker+' after boot.')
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

function Use-RooIndustriesOwnedItem {
    if('RooIndustriesOwnedItem' -as [type]){return}
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
public static class RooIndustriesOwnedItem
{
    [StructLayout(LayoutKind.Sequential)]
    private struct FileIdInfo { public ulong Volume; public ulong Low; public ulong High; }
    [StructLayout(LayoutKind.Sequential)]
    private struct SecurityAttributes { public int Length; public IntPtr Descriptor; public bool Inherit; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandleEx(IntPtr file, int kind, out FileIdInfo info, uint size);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateDirectoryW(string path, ref SecurityAttributes security);
    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr handle);
    [DllImport("advapi32.dll")]
    private static extern uint GetSecurityInfo(IntPtr handle, int type, int information, out IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl, out IntPtr descriptor);
    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);
    public static string Of(string path)
    {
        IntPtr file = CreateFileW(path, 0x80, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
        if (file == new IntPtr(-1))
        {
            int error = Marshal.GetLastWin32Error();
            if (error == 2 || error == 3) return "";
            throw new Win32Exception(error, path);
        }
        try
        {
            FileIdInfo info;
            if (!GetFileInformationByHandleEx(file, 18, out info, (uint)Marshal.SizeOf(typeof(FileIdInfo))))
                throw new Win32Exception(Marshal.GetLastWin32Error(), path);
            return info.Volume.ToString("x16") + "-" + info.High.ToString("x16") + info.Low.ToString("x16");
        }
        finally { CloseHandle(file); }
    }
    public static string Owner(string path)
    {
        IntPtr file = CreateFileW(path, 0x20000, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
        if (file == new IntPtr(-1)) return "";
        try
        {
            IntPtr owner, descriptor;
            if (GetSecurityInfo(file, 1, 1, out owner, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, out descriptor) != 0) return "";
            try { return owner == IntPtr.Zero ? "" : new SecurityIdentifier(owner).Value; }
            finally { LocalFree(descriptor); }
        }
        finally { CloseHandle(file); }
    }
    public static string Create(string path, byte[] descriptor)
    {
        GCHandle pinned = GCHandle.Alloc(descriptor, GCHandleType.Pinned);
        try
        {
            SecurityAttributes security = new SecurityAttributes();
            security.Length = Marshal.SizeOf(typeof(SecurityAttributes));
            security.Descriptor = pinned.AddrOfPinnedObject();
            if (!CreateDirectoryW(path, ref security)) throw new Win32Exception(Marshal.GetLastWin32Error(), path);
        }
        finally { pinned.Free(); }
        return Of(path);
    }
}
'@
}

function Get-RooIndustriesItemIdentity([string]$Path) {
    Use-RooIndustriesOwnedItem
    [RooIndustriesOwnedItem]::Of($Path)
}

function Test-RooIndustriesTrustedOwner([string]$Path) {
    Use-RooIndustriesOwnedItem
    [RooIndustriesOwnedItem]::Owner($Path) -in 'S-1-5-32-544','S-1-5-18','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464',[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

function Save-RooIndustriesFile([string]$Path,[string]$Text) {
    $next=$Path+'.next'
    $stream=[IO.FileStream]::new($next,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try {
        $bytes=[Text.UTF8Encoding]::new($false).GetBytes($Text)
        $stream.Write($bytes,0,$bytes.Length)
        $stream.Flush($true)
    } finally {$stream.Dispose()}
    try{if([IO.File]::Exists($Path)){[IO.File]::Replace($next,$Path,[NullString]::Value)}else{[IO.File]::Move($next,$Path)}}catch{$failed=$_;try{[IO.File]::Delete($next)}catch{$null=$_};throw $failed}
}

function Test-RooIndustriesStandInAccount {
    $policy=Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    $me=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if(-not($policy.EnableLUA -eq 0 -or ($me.EndsWith('-500') -and $policy.FilterAdministratorToken -ne 1))){return $false}
    try{Assert-RooIndustriesDisposableMachine}catch{throw ('Windows gives '+$me+' no non-elevated token here (UAC is off, or it is the built-in Administrator without Admin Approval Mode), and the check creates a temporary standard account to stand in for it only on a disposable machine, so it changed nothing. '+$_.Exception.Message)}
    $true
}

function New-RooIndustriesOwnedFolder([string]$Path,[string]$Sddl) {
    Use-RooIndustriesOwnedItem
    $descriptor=[Security.AccessControl.RawSecurityDescriptor]::new($Sddl)
    $bytes=[byte[]]::new($descriptor.BinaryLength)
    $descriptor.GetBinaryForm($bytes,0)
    [RooIndustriesOwnedItem]::Create($Path,$bytes)
}
