param([string]$Source=(Split-Path (Split-Path $PSScriptRoot -Parent) -Parent),[string[]]$Section=@(),[switch]$List,[ValidateRange(1,64)][int]$ShardCount=1,[ValidateRange(0,63)][int]$ShardIndex=0)
$ErrorActionPreference='Stop'
$sections=@([Management.Automation.Language.Parser]::ParseFile($PSCommandPath,[ref]$null,[ref]$null).FindAll({param($node)$node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Section'},$true)|ForEach-Object {$_.CommandElements[1].Value})
if($ShardIndex -ge $ShardCount){throw 'ShardIndex must be lower than ShardCount.'}
if($ShardCount -gt 1){
    if($Section.Count){throw 'Pick sections or a shard, not both.'}
    $group=0
    foreach($name in $sections){if($name -in 'move','rollback'){$group++};if($group % $ShardCount -eq $ShardIndex){$Section+=$name}}
    if(-not $Section.Count){throw 'There are fewer section groups than shards.'}
}
if($List){if($Section.Count){$Section}else{$sections};return}
$script:Failed=0
function Check([bool]$Passed,[string]$Message,[string]$Detail=''){if($Passed){Write-Output ('PASS '+$Message)}else{$script:Failed++;Write-Output ('FAIL '+$Message+$(if($Detail){': '+$Detail}))}}
function Section([string]$Name,[scriptblock]$Body){if($Section.Count -and $Name -notin $Section){return};try {& $Body} catch {Check $false ('The '+$Name+' cases finish') ([string]$_)};Write-Output ('RESULT '+$Name)}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){Write-Output 'SKIP Installing setup needs administrator rights';return}
if($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted'){Write-Output 'SKIP Setup installs the app and adds a Windows user only on disposable GitHub-hosted runners';return}
Section 'tasks' {
    $listed=@(if([IO.File]::ReadAllText((Join-Path $Source 'tools\release\RooIndustries.OptimizationSuite.iss')) -match '(?m)^#define TaskFamilies "([^"]*)"'){$Matches[1] -split '\|'})
    $families=[ordered]@{'RooIndustriesOptimizationSuite.ProcessRules.'='Invoke-ProcessPolicyWorker.ps1';'RooOptimizationSuite.ProcessRules.'='BrandCompatibility.Common.ps1';'RooIndustriesOptimizationSuite.GovernorSetupWatchdog'='Invoke-GovernorSetup.ps1';'Performance Vertex Utility Saved Launch Settings '='Invoke-ProtectedGameSession.ps1';'Roo Industries Protected Session '='Invoke-ProtectedGameSession.ps1';'Roo Protected Session '='BrandCompatibility.Common.ps1';'RooIndustries.Timer.'='TimerStartupControl.cs'}
    $builders=@{'Invoke-ProcessPolicyWorker.ps1'=1;'Invoke-GovernorSetup.ps1'=3;'Invoke-ProtectedGameSession.ps1'=2;'TimerStartupControl.cs'=1}
    $files=@(Get-Content -LiteralPath (Join-Path $Source 'tools\release\shipped-scripts.txt')|Where-Object {$_ -like '*.ps1'}|ForEach-Object {Get-Item -LiteralPath (Join-Path $Source ('backend\scripts\'+$_))})+@(Get-ChildItem -LiteralPath (Join-Path $Source 'backend\native'),(Join-Path $Source 'docs\internal\frontend') -Recurse -Filter *.cs)
    $found=@{};$text=@{}
    foreach($file in $files){$text[$file.Name]=[IO.File]::ReadAllText($file.FullName);$count=[regex]::Matches($text[$file.Name],'Register-ScheduledTask\b|RegisterTaskDefinition\(|/Create\b').Count;if($count){$found[$file.Name]=$count}}
    $unnamed=@($families.Keys|Where-Object {-not ($text[$families[$_]].Contains("'"+$_+"'") -or $text[$families[$_]].Contains('"'+$_+'"'))})
    $sites=(@($found.Keys|Sort-Object|ForEach-Object {$_+'='+$found[$_]}) -join ', ')
    Check (-not @(Compare-Object $listed @($families.Keys) -CaseSensitive).Count -and -not $unnamed.Count -and $sites -ceq (@($builders.Keys|Sort-Object|ForEach-Object {$_+'='+$builders[$_]}) -join ', ')) 'Uninstall lists every scheduled task name the app can register, current and earlier' ('listed: '+($listed -join '|')+'; not in the product: '+($unnamed -join '|')+'; task builders: '+$sites)
    $moved=@(if([IO.File]::ReadAllText((Join-Path $Source 'backend\scripts\Invoke-GovernorSetup.ps1')) -match '(?m)^\$taskFamilies=@\(([^)]*)\)'){$Matches[1] -split ',' -replace "^\s*'|'\s*$"})
    $kept=@($listed|Where-Object {$name=$_+'A';-not @($moved|Where-Object {$name -like $_}).Count})
    $idle=@($moved|Where-Object {$pattern=$_;-not @($listed|Where-Object {($_+'A') -like $pattern}).Count})
    Check (($kept -join '|') -ceq 'RooIndustries.Timer.' -and -not $idle.Count) 'An upgrade move replaces every task family uninstall removes, apart from timer startup, which it refreshes in place' ('not moved: '+($kept -join '|')+'; moved but never removed by uninstall: '+($idle -join '|'))
}
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
$main='fdb26845cc52183f1d27ee424f5446f6c564326e'
$drive=[IO.Path]::GetPathRoot($env:RUNNER_TEMP)
if($drive -ieq [IO.Path]::GetPathRoot([Environment]::SystemDirectory)){throw 'The runner has no second drive for a custom install folder.'}
$id=[Guid]::NewGuid().ToString('N').Substring(0,10)
$me=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$parent=Join-Path $drive ('roo-industries-install-'+$id)
$work=Join-Path $env:RUNNER_TEMP ('roo-industries-install-work-'+$id)
$user='rooinst'+$id
$bytes=New-Object byte[] 18;[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$password=[Convert]::ToBase64String($bytes)+'aA1!'
$iscc=@((Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),(Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'))|Where-Object {Test-Path -LiteralPath $_}|Select-Object -First 1
if(-not $iscc){throw 'Inno Setup 6 was not found'}
$parity=Join-Path $drive ('roo-industries-parity-'+$id)
$default=Join-Path $env:ProgramFiles 'Roo Industries\Optimization Suite'
if(Test-Path -LiteralPath $default){throw ('The runner already has an install at '+$default+', so the move cases cannot tell their own install apart.')}
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
public static class StandardUserPlant {
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool LogonUser(string user, string domain, string password, int type, int provider, out SafeAccessTokenHandle token);
    public static string Plant(string user, string password, string path, byte[] content) {
        SafeAccessTokenHandle token;
        if (!LogonUser(user, ".", password, 3, 0, out token)) throw new Win32Exception();
        using (token) {
            return WindowsIdentity.RunImpersonated(token, () => {
                try { Directory.CreateDirectory(Path.GetDirectoryName(path)); if (content == null) File.WriteAllText(path, "planted by a standard user"); else File.WriteAllBytes(path, content); return "created"; }
                catch (UnauthorizedAccessException error) { return "refused: " + error.Message; }
            });
        }
    }
    public static object Open(string user, string password, string path) {
        SafeAccessTokenHandle token;
        if (!LogonUser(user, ".", password, 3, 0, out token)) throw new Win32Exception();
        using (token) {
            return WindowsIdentity.RunImpersonated(token, () => {
                try { return (object)new FileStream(path, FileMode.Open, FileAccess.Write, FileShare.ReadWrite); }
                catch (UnauthorizedAccessException error) { return "refused: " + error.Message; }
            });
        }
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct ProfileInfo { public int Size; public int Flags; public string UserName; public string ProfilePath; public string DefaultPath; public string ServerName; public string PolicyPath; public IntPtr Profile; }
    [DllImport("userenv.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool LoadUserProfile(SafeAccessTokenHandle token, ref ProfileInfo info);
    [DllImport("userenv.dll", SetLastError = true)]
    static extern bool UnloadUserProfile(SafeAccessTokenHandle token, IntPtr profile);
    public sealed class LoadedProfile : IDisposable {
        internal SafeAccessTokenHandle Token; internal IntPtr Handle;
        public void Dispose() { if (Token == null) return; UnloadUserProfile(Token, Handle); Token.Dispose(); Token = null; }
    }
    public static LoadedProfile LoadProfile(string user, string password) {
        SafeAccessTokenHandle token;
        if (!LogonUser(user, ".", password, 2, 0, out token)) throw new Win32Exception();
        ProfileInfo info = new ProfileInfo { Size = Marshal.SizeOf(typeof(ProfileInfo)), Flags = 1, UserName = user };
        if (!LoadUserProfile(token, ref info)) { Win32Exception error = new Win32Exception(); token.Dispose(); throw error; }
        return new LoadedProfile { Token = token, Handle = info.Profile };
    }
}
'@
function Plant([string]$Path,[byte[]]$Content=$null){[StandardUserPlant]::Plant($user,$password,$Path,$Content)}
function Open-AsUser([string]$Path){[StandardUserPlant]::Open($user,$password,$Path)}
function Test-UserWrite([string]$Path){$outcome=Open-AsUser $Path;if($outcome -is [IO.Stream]){$outcome.Dispose();return 'opened'};$outcome}
function New-Marker([string]$Name){
    $path=Join-Path $work ($Name+'.exe')
    Add-Type -OutputAssembly $path -OutputType ConsoleApplication -TypeDefinition ('public static class '+$Name+' { public static void Main(string[] args) { System.IO.File.AppendAllText(@"'+$path+'.txt", "ran " + string.Join(" ", args) + " from " + System.AppDomain.CurrentDomain.BaseDirectory + "\r\n"); if (args.Length > 0 && args[0] == "--hold") System.Threading.Thread.Sleep(600000); } }')
    return $path
}
function Ran([string]$Marker){if(Test-Path -LiteralPath ($Marker+'.txt')){[IO.File]::ReadAllText($Marker+'.txt')}else{''}}
function Stage([string]$From,[string]$Version,[switch]$Governor,[switch]$SuspendFails,[switch]$ResumeFails,[string]$HostFrom=$hostDir,[string]$MarkerKey='',[string]$Scheduler='',[string]$Inject=''){
    $stage=Join-Path $work ('stage-'+$Version)
    if($MarkerKey -and -not (Test-Path -LiteralPath $hookHost)){
        & dotnet.exe publish (Join-Path $Source 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release -r win-x64 --self-contained true -o $hookHost -p:UseSharedCompilation=false -p:GovernorTestHooks=true|Out-Host
        if($LASTEXITCODE -ne 0){throw 'The native helper with test hooks did not build'}
    }
    if($MarkerKey){$HostFrom=$hookHost}
    foreach($file in 'backend\scripts\BrandCompatibility.Common.ps1','backend\scripts\Start-RooIndustriesHelper.cmd','backend\native\ProcessOutput\RooIndustriesProcessStop.cs','assets\brand\roo-industries\favicon.ico'){
        New-Item -ItemType Directory -Force -Path (Split-Path (Join-Path $stage $file) -Parent)|Out-Null
        Copy-Item -LiteralPath (Join-Path $From $file) -Destination (Join-Path $stage $file)
    }
    Copy-Item -LiteralPath (Join-Path $From 'LICENSE') -Destination (Join-Path $stage 'LICENSE.txt')
    Copy-Item -LiteralPath $HostFrom -Destination (Join-Path $stage 'backend\bin\optimizer') -Recurse
    New-Item -ItemType Directory -Path (Join-Path $stage 'backend\profiles')|Out-Null
    Copy-Item -LiteralPath (Join-Path $Source 'backend\profiles\protected-processes.json') -Destination (Join-Path $stage 'backend\profiles')
    New-Item -ItemType Directory -Path (Join-Path $stage 'app')|Out-Null
    Copy-Item -LiteralPath $appMarker -Destination (Join-Path $stage 'app\RooIndustries.OptimizationSuite.App.exe')
    if($Governor){Copy-Item -Path (Join-Path $From 'backend\scripts\*') -Destination (Join-Path $stage 'backend\scripts') -Recurse -Force}
    else {[IO.File]::WriteAllText((Join-Path $stage 'backend\scripts\Invoke-GovernorSetup.ps1'),"param([string]`$Action,[string]`$AppRoot)`r`n"+$(if($SuspendFails){"if(`$Action -eq 'Suspend'){exit 1}`r`n"})+$(if($ResumeFails){"if(`$Action -eq 'Resume'){exit 1}`r`n"})+"if(`$Action -eq 'Resume'){[IO.File]::WriteAllText('"+(Join-Path $work 'rename.txt')+"',(`$(foreach(`$folder in `$AppRoot,(Split-Path `$AppRoot -Parent)){try {[IO.Directory]::Move(`$folder,`$folder+'-moved');[IO.Directory]::Move(`$folder+'-moved',`$folder);'moved '+`$folder} catch {'held '+`$folder}}) -join ';'))}`r`nexit 0`r`n")}
    if($Inject){
        $setup=Join-Path $stage 'backend\scripts\Invoke-GovernorSetup.ps1'
        $text=[IO.File]::ReadAllText($setup)
        $anchor="`$schtasks=Join-Path `$system 'schtasks.exe'"
        if(-not $text.Contains($anchor)){throw ('Setup '+$Version+' has no line to add its forced failures after')}
        [IO.File]::WriteAllText($setup,$text.Replace($anchor,$anchor+"`r`n"+$Inject),[Text.UTF8Encoding]::new($true))
    }
    [IO.File]::WriteAllText((Join-Path $stage 'payload.txt'),$Version)
    $hash={param($file)(Get-FileHash -LiteralPath (Join-Path $stage $file)).Hash}
    $arguments=@('/Q',('/DAppVersion='+$Version),('/DAppNumericVersion='+$Version+'.0'),('/DGovernorSetupHash='+(& $hash 'backend\scripts\Invoke-GovernorSetup.ps1')),('/DGovernorSetupCommonHash='+(& $hash 'backend\scripts\BrandCompatibility.Common.ps1')),('/DProcessStopHash='+(& $hash 'backend\native\ProcessOutput\RooIndustriesProcessStop.cs')),('/DSourceDir='+$stage),('/DOutputDir='+$work),('/DOutputName=setup-'+$Version))+@(if($MarkerKey){'/DFixtureMarkerKey='+$MarkerKey})+@(if($Scheduler){'/DTaskScheduler='+$Scheduler})+@(Join-Path $From 'tools\release\RooIndustries.OptimizationSuite.iss')
    $text=(& $iscc @arguments 2>&1|Out-String)
    if($LASTEXITCODE -ne 0){throw ('Setup '+$Version+' did not compile: '+$text)}
    return Join-Path $work ('setup-'+$Version+'.exe')
}
function New-MarkerKey {
    $key='Software\RooIndustriesInstallFixture-'+[Guid]::NewGuid().ToString('N')
    $script:keys+=$key
    New-Item -Path ('HKLM:\'+$key)|Out-Null
    return $key
}
function New-Scheduler {
    $path=Join-Path $work 'scheduler\schtasks.exe'
    New-Item -ItemType Directory -Force -Path (Split-Path $path -Parent)|Out-Null
    Add-Type -OutputAssembly $path -OutputType ConsoleApplication -TypeDefinition ('public static class RooIndustriesScheduler { public static int Main(string[] args) { string line = string.Join(" ", System.Array.ConvertAll(args, a => a.Contains(" ") ? "\"" + a + "\"" : a)); string rule = @"'+$path+'.fail"; if (System.IO.File.Exists(rule) && line.StartsWith(System.IO.File.ReadAllText(rule), System.StringComparison.Ordinal)) return 1; var start = new System.Diagnostics.ProcessStartInfo(System.IO.Path.Combine(System.Environment.SystemDirectory, "schtasks.exe"), line) { UseShellExecute = false }; using (var child = System.Diagnostics.Process.Start(start)) { child.WaitForExit(); return child.ExitCode; } } }')
    return $path
}
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class WizardWindow {
    delegate bool EnumProc(IntPtr window, IntPtr data);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string className, string title);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc callback, IntPtr data);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr window, StringBuilder text, int size);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder text, int size);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr window);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
    public static string Step() {
        IntPtr form = FindWindow("TWizardForm", null);
        if (form == IntPtr.Zero || !IsWindowVisible(form)) return "no visible wizard";
        List<string> seen = new List<string>();
        IntPtr target = IntPtr.Zero, list = IntPtr.Zero;
        bool finish = false;
        EnumChildWindows(form, (window, data) => {
            if (!IsWindowVisible(window)) return true;
            StringBuilder text = new StringBuilder(256), kind = new StringBuilder(256);
            GetWindowText(window, text, 256);
            GetClassName(window, kind, 256);
            string name = text.ToString().Replace("&", "");
            bool enabled = IsWindowEnabled(window);
            seen.Add(kind + ":" + name + (enabled ? "" : " (disabled)"));
            if (kind.ToString() == "TNewCheckListBox") list = window;
            if (target == IntPtr.Zero && enabled && (name.StartsWith("Next") || name.StartsWith("Install") || name.StartsWith("Finish"))) { target = window; finish = name.StartsWith("Finish"); }
            return true;
        }, IntPtr.Zero);
        string items = "";
        if (finish && list != IntPtr.Zero) {
            int count = (int)SendMessage(list, 0x018B, IntPtr.Zero, IntPtr.Zero);
            SendMessage(list, 0x0186, (IntPtr)(count - 1), IntPtr.Zero);
            PostMessage(list, 0x0100, (IntPtr)0x20, IntPtr.Zero);
            PostMessage(list, 0x0101, (IntPtr)0x20, IntPtr.Zero);
            items = " items=" + count;
        }
        if (target != IntPtr.Zero) PostMessage(target, 0x00F5, IntPtr.Zero, IntPtr.Zero);
        return string.Join(", ", seen) + items + (target == IntPtr.Zero ? "" : " -> clicked");
    }
}
'@
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;
public sealed class SwapDuringDelete {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int id);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool QueryFullProcessImageName(IntPtr process, int flags, StringBuilder name, ref int size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenThread(uint access, bool inherit, int id);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenThreadToken(IntPtr thread, uint access, bool self, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetTokenInformation(IntPtr token, int kind, IntPtr info, int size, out int needed);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);
    public volatile string Token = "not read";
    static IntPtr Query(IntPtr token, int kind) {
        int size;
        GetTokenInformation(token, kind, IntPtr.Zero, 0, out size);
        IntPtr info = Marshal.AllocHGlobal(size);
        if (GetTokenInformation(token, kind, info, size, out size)) return info;
        Marshal.FreeHGlobal(info);
        throw new Win32Exception();
    }
    static string Describe(IntPtr token) {
        IntPtr groups = Query(token, 2), privileges = Query(token, 3), label = Query(token, 25);
        try {
            string admins = "absent";
            for (int index = 0; index < Marshal.ReadInt32(groups); index++) {
                IntPtr entry = groups + IntPtr.Size + index * 2 * IntPtr.Size;
                int attributes = Marshal.ReadInt32(entry, IntPtr.Size);
                if (new SecurityIdentifier(Marshal.ReadIntPtr(entry)).Value == "S-1-5-32-544") admins = (attributes & 4) != 0 ? "enabled" : (attributes & 0x10) != 0 ? "deny-only" : "disabled";
            }
            return "Administrators " + admins + ", " + Marshal.ReadInt32(privileges) + " privileges, integrity " + new SecurityIdentifier(Marshal.ReadIntPtr(label)).Value;
        } finally { Marshal.FreeHGlobal(groups); Marshal.FreeHGlobal(privileges); Marshal.FreeHGlobal(label); }
    }
    static string DeleteToken() {
        foreach (Process process in Process.GetProcesses()) {
            IntPtr opened = OpenProcess(0x1000, false, process.Id);
            if (opened == IntPtr.Zero) continue;
            StringBuilder name = new StringBuilder(1024);
            int size = name.Capacity;
            bool named = QueryFullProcessImageName(opened, 0, name, ref size);
            CloseHandle(opened);
            if (!named || !name.ToString().EndsWith(".tmp", StringComparison.OrdinalIgnoreCase)) continue;
            foreach (ProcessThread thread in process.Threads) {
                IntPtr handle = OpenThread(0x40, false, thread.Id);
                if (handle == IntPtr.Zero) continue;
                IntPtr token;
                bool impersonating = OpenThreadToken(handle, 8, true, out token);
                CloseHandle(handle);
                if (!impersonating) continue;
                try { return Describe(token); } finally { CloseHandle(token); }
            }
        }
        return "no setup thread was impersonating";
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle file, uint code, IntPtr input, int inputSize, IntPtr output, int outputSize, IntPtr returned, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetOverlappedResult(SafeFileHandle file, IntPtr overlapped, out int transferred, bool wait);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CancelIoEx(SafeFileHandle file, IntPtr overlapped);
    SafeFileHandle file;
    IntPtr memory;
    ManualResetEvent signal;
    Thread worker;
    volatile string outcome = "the oplock did not break";
    public static SwapDuringDelete Arm(string held, string first, string folder, string aside, string target) {
        SwapDuringDelete swap = new SwapDuringDelete();
        swap.file = CreateFile(held, 0x80000000, 7, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero);
        if (swap.file.IsInvalid) throw new Win32Exception();
        swap.memory = Marshal.AllocHGlobal(80);
        for (int index = 0; index < 80; index++) Marshal.WriteByte(swap.memory, index, 0);
        swap.signal = new ManualResetEvent(false);
        Marshal.WriteInt16(swap.memory, 0, 1); Marshal.WriteInt16(swap.memory, 2, 12); Marshal.WriteInt32(swap.memory, 4, 3); Marshal.WriteInt32(swap.memory, 8, 1);
        Marshal.WriteInt16(swap.memory, 16, 1); Marshal.WriteInt16(swap.memory, 18, 24);
        IntPtr overlapped = swap.memory + 48;
        Marshal.WriteIntPtr(overlapped, 24, swap.signal.SafeWaitHandle.DangerousGetHandle());
        if (DeviceIoControl(swap.file, 0x90240, swap.memory, 12, swap.memory + 16, 24, IntPtr.Zero, overlapped) || Marshal.GetLastWin32Error() != 997) {
            swap.outcome = "the oplock was not granted: " + Marshal.GetLastWin32Error();
            return swap;
        }
        swap.worker = new Thread(() => {
            try {
                int done;
                if (!GetOverlappedResult(swap.file, overlapped, out done, true)) return;
                swap.Token = DeleteToken();
                if (folder == null) { swap.outcome = "read"; return; }
                string when = File.Exists(first) ? "before the delete" : "during the delete";
                Directory.Move(folder, aside);
                Process link = Process.Start(new ProcessStartInfo("cmd.exe", "/c mklink /J \"" + folder + "\" \"" + target + "\"") { UseShellExecute = false, CreateNoWindow = true });
                link.WaitForExit();
                swap.outcome = (link.ExitCode == 0 ? "swapped " : "not swapped ") + when;
            } catch (Exception error) { swap.outcome = "the swap failed: " + error.Message; }
            finally { swap.file.Dispose(); }
        });
        swap.worker.IsBackground = true;
        swap.worker.Start();
        return swap;
    }
    public string Finish() {
        if (memory == IntPtr.Zero) return outcome;
        if (worker != null && !worker.Join(0)) { CancelIoEx(file, memory + 48); worker.Join(); }
        file.Dispose();
        signal.Dispose();
        Marshal.FreeHGlobal(memory);
        memory = IntPtr.Zero;
        return outcome;
    }
}
'@
function Step-Wizard($Process,[string]$Log){
    $deadline=[DateTime]::UtcNow.AddMinutes(3)
    $seen=''
    while(-not $Process.HasExited -and [DateTime]::UtcNow -lt $deadline){
        Start-Sleep -Seconds 1
        $seen=[WizardWindow]::Step()
        if($seen -match ' items=(\d+)'){$script:wizardItems=[int]$Matches[1]}
        if($seen -like '*-> clicked'){Start-Sleep -Seconds 2}
    }
    foreach($guide in @(Get-CimInstance Win32_Process -Filter "Name='notepad.exe'"|Where-Object {[string]$_.CommandLine -like '*README-BETA.txt*'})){Stop-Process -Id $guide.ProcessId -Force -ErrorAction SilentlyContinue}
    if(-not $Process.HasExited){
        & taskkill.exe /PID $Process.Id /T /F|Out-Null
        throw ('The wizard did not finish; last seen '+$seen+'; setup log ends '+((@((Read-Log $Log) -split "`n")|Select-Object -Last 12) -join ' '))
    }
}
function Install([string]$Setup,[string]$App,[string]$Label,[switch]$Updater,[switch]$Wizard){
    $log=Join-Path $work ($Label+'.log')
    $arguments=if($Wizard){'/LOG="'+$log+'"'}elseif($Updater){'/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /LOG="'+$log+'" /ROORELAUNCH=1'}else{'/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR="'+$App+'" /LOG="'+$log+'"'}
    $script:wizardItems=-1
    $process=Start-Process -FilePath $Setup -ArgumentList $arguments -PassThru
    if($Wizard){Step-Wizard $process $log}
    if(-not $process.WaitForExit(300000)){$process.Kill();throw ($Label+' setup timed out')}
    return [pscustomobject]@{exit=$process.ExitCode;log=$(if(Test-Path -LiteralPath $log){[IO.File]::ReadAllText($log)}else{''})}
}
function Read-Log([string]$Path){
    if(-not (Test-Path -LiteralPath $Path)){return ''}
    try {$stream=[IO.File]::Open($Path,'Open','Read','ReadWrite, Delete');try {[IO.StreamReader]::new($stream).ReadToEnd()} finally {$stream.Dispose()}} catch {''}
}
function Uninstall([string]$App,[string]$Log=''){
    $uninstaller=Join-Path $App 'unins000.exe'
    if(-not (Test-Path -LiteralPath $uninstaller)){return}
    if(-not $Log){$Log=Join-Path $work ('uninstall-'+[Guid]::NewGuid().ToString('N')+'.log')}
    Start-Process -FilePath $uninstaller -ArgumentList ('/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG="'+$Log+'"') -Wait
    $deadline=[DateTime]::UtcNow.AddMinutes(5)
    $done={$text=Read-Log $Log;$text -like '*Log closed.*' -or $text -like '*Need to restart Windows?*'}
    while(-not (& $done) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 500}
    if(-not (& $done)){throw ('The uninstaller did not finish for '+$App)}
}
function Snapshot([string]$App){@(Get-ChildItem -LiteralPath $App -Recurse -Force -ErrorAction SilentlyContinue|Sort-Object FullName|ForEach-Object {$_.FullName.Substring($App.Length)+'|'+$(if($_.PSIsContainer){'folder'}else{(Get-FileHash -LiteralPath $_.FullName).Hash})}) -join "`n"}
function Assert-Admin([string]$App,[string]$Label){
    Check (-not (Get-RooIndustriesInstallFolderProblem $App)) ($Label+': only administrators can change the install folder') (Get-RooIndustriesInstallFolderProblem $App)
    foreach($target in @('planted.txt','setup\planted.txt','backend\state\planted.txt')){
        $outcome=Plant (Join-Path $App $target)
        Check ($outcome -like 'refused*') ($Label+': a standard user cannot add '+$target) $outcome
    }
}
function Register-Governor([string]$App,[string]$Sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value,[string]$Root=(Join-Path $env:LOCALAPPDATA ('roo-industries-rules-'+$id)),[string]$Account=$Sid){
    New-Item -ItemType Directory -Force -Path $Root|Out-Null
    $name='RooIndustriesOptimizationSuite.ProcessRules.'+(Get-FileHash -InputStream ([IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($sid+'|'+[IO.Path]::GetFullPath($root).ToUpperInvariant())))).Hash.Substring(0,20)
    $scripts=$script:RooIndustriesScriptsRoot;$script:RooIndustriesScriptsRoot=Join-Path $App 'backend\scripts'
    try {$action=New-RooIndustriesElevatedTaskAction (Join-Path $App 'backend\bin\optimizer\Optimizer.Host.exe') @('policy-run',(Join-Path $root 'worker-request.json')) (Join-Path $App 'backend\bin\optimizer')}
    finally {$script:RooIndustriesScriptsRoot=$scripts}
    $script:tasks+=$name
    Register-ScheduledTask -TaskName $name -TaskPath '\' -Description ('Roo Industries process rules | '+$sid+' | '+$root) -Action $action -Principal (New-ScheduledTaskPrincipal -UserId $Account -LogonType Interactive -RunLevel Highest) -Settings (New-ScheduledTaskSettingsSet)|Out-Null
    return $name
}
function Register-Families([string]$App){
    $suffix=-join (1..16|ForEach-Object {'{0:X}' -f (Get-Random -Maximum 16)})
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $names=@(@('RooIndustriesOptimizationSuite.ProcessRules.','RooOptimizationSuite.ProcessRules.','Performance Vertex Utility Saved Launch Settings ','Roo Industries Protected Session ','Roo Protected Session ','RooIndustries.Timer.','Other Vendor Updater '|ForEach-Object {$_+$suffix})+'RooIndustriesOptimizationSuite.GovernorSetupWatchdog')
    foreach($name in $names){
        $script:tasks+=$name
        Register-ScheduledTask -TaskName $name -TaskPath '\' -Action (New-ScheduledTaskAction -Execute (Join-Path $App 'app\RooIndustries.OptimizationSuite.App.exe')) -Principal (New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Highest) -Settings (New-ScheduledTaskSettingsSet)|Out-Null
    }
    return $names
}
function Left([string[]]$Names){@($Names|Where-Object {Get-ScheduledTask -TaskName $_ -TaskPath '\' -ErrorAction SilentlyContinue})}
function Workers([string]$Under){@(Get-CimInstance Win32_Process -Filter "Name='Optimizer.Host.exe' or Name='dotnet.exe'"|Where-Object {[string]$_.CommandLine -match 'policy-run' -and ([string]$_.CommandLine).IndexOf($Under,[StringComparison]::OrdinalIgnoreCase) -ge 0})}
function Worker-Of([string]$App){Workers (Join-Path $App 'backend\bin\optimizer\Optimizer.Host.')}
function Governor-Lines($Run){($Run.log -split "`n"|Where-Object {$_ -match 'overnor|uspend|esum|Ignoring|recovery|not protected' -and $_ -notmatch 'Extracting'}) -join ' '}
function Save-Rule([string]$Exe,[string]$Repo,[string]$Root){
    $rule=@{schemaVersion=1;ruleId=[Guid]::NewGuid().ToString('N');owner=@{machine=$env:COMPUTERNAME;userSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value};name='Install folder rule';enabled=$true;matchMode='path';executablePath=$hostMarker;executableHash=$null;controls=@{cpuPriority='AboveNormal'};cpuSelection=$null}
    $save=(@((@{schemaVersion=1;repoRoot=$Repo;policyRoot=$Root;confirm=$true;rule=$rule}|ConvertTo-Json -Depth 10 -Compress)|& $Exe rule-save '-') -join "`n")|ConvertFrom-Json
    if($save.status -ne 'completed'){throw ('The rule in '+$Root+' was not saved: '+$save.error.message)}
}
function Start-Worker([string]$App){
    $root=Join-Path $env:LOCALAPPDATA ('roo-industries-rules-'+$id+'\'+(Split-Path $App -Leaf))
    $optimizer=Join-Path $App 'backend\bin\optimizer'
    Save-Rule (Join-Path $optimizer 'Optimizer.Host.exe') $App $root
    $sync=(@(& (Join-Path $App 'backend\scripts\Invoke-ProcessPolicyWorker.ps1') -Action Sync -PolicyRoot $root -ConfirmApply) -join "`n")|ConvertFrom-Json
    if($sync.data.taskName){$script:tasks+=$sync.data.taskName}
    if($sync.status -ne 'completed'){throw ('The governor of '+$App+' did not start: '+(@($sync.errors|ForEach-Object {$_.message}) -join '; '))}
    return [pscustomobject]@{task=$sync.data.taskName;process=@(Worker-Of $App)}
}
function Wait-Worker([string]$App,[int]$Old){$deadline=[DateTime]::UtcNow.AddSeconds(30);do {$now=@(Worker-Of $App|Where-Object {$_.ProcessId -ne $Old});if($now.Count){return $now};Start-Sleep -Milliseconds 500}while([DateTime]::UtcNow -lt $deadline);return @()}
function Secure-For([string]$Root,[string]$Sid,[string]$Label){
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$fixtureKey
    try {$secured=(@((@{schemaVersion=1;repoRoot=$Source;policyRoot=$Root;userSid=$Sid;confirm=$true}|ConvertTo-Json -Compress)|& $hookExe policy-secure '-') -join "`n")|ConvertFrom-Json}
    finally {$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=''}
    if($secured.status -ne 'completed'){throw ('The '+$Label+' was not secured: '+$secured.error.message)}
}
function Rules-Of([string]$App){Join-Path $env:LOCALAPPDATA ('roo-industries-rules-'+$id+'\'+($App -replace '[:\\]','-'))}
function Register-OldGovernor([string]$App){
    $root=Rules-Of $App
    New-Item -ItemType Directory -Force -Path (Split-Path $root -Parent)|Out-Null
    Secure-For $root $me 'rules folder'
    [IO.File]::WriteAllText((Join-Path $root 'worker-request.json'),(@{schemaVersion=1;repoRoot=$App;policyRoot=$root;confirm=$true}|ConvertTo-Json))
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$fixtureKey
    try {Save-Rule $hookExe $Source $root} finally {$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=''}
    return Register-Governor $App $me $root
}
function Register-Timer([string]$Old,[string]$Sid,[string]$Data){
    Secure-For $Data $Sid 'data folder'
    $operations=Join-Path $Data 'operations'
    New-Item -ItemType Directory -Force -Path $operations|Out-Null
    $acl=Get-Acl -LiteralPath $operations;$acl.SetSecurityDescriptorSddlForm((Get-Acl -LiteralPath $Data).Sddl);Set-Acl -LiteralPath $operations -AclObject $acl
    $folder=Join-Path $operations 'windows-timer'
    New-Item -ItemType Directory -Force -Path $folder|Out-Null
    $startup=Join-Path $folder 'startup.ps1'
    [IO.File]::WriteAllText($startup,("& '"+$Old+"\backend\bin\optimizer\Optimizer.Host.exe' '--timer-autostart' '"+$folder+"'`nexit `$LASTEXITCODE`n"))
    $name='RooIndustries.Timer.'+(Get-FileHash -InputStream ([IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($Sid)))).Hash.Substring(0,16)
    $system=[Environment]::SystemDirectory
    $action=New-ScheduledTaskAction -Execute (Join-Path $system 'conhost.exe') -Argument ('--headless "'+(Join-Path $system 'WindowsPowerShell\v1.0\powershell.exe')+'" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$startup+'"')
    $script:tasks+=$name
    Register-ScheduledTask -TaskName $name -TaskPath '\' -Description 'Roo Industries timer request at Windows sign-in' -Action $action -Principal (New-ScheduledTaskPrincipal -UserId $Sid -LogonType Interactive -RunLevel Limited) -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $user) -Settings (New-ScheduledTaskSettingsSet) -Force|Out-Null
    $scheduler=New-Object -ComObject Schedule.Service;$scheduler.Connect()
    $registered=$scheduler.GetFolder('\').GetTask($name)
    Add-Type -AssemblyName System.Xml.Linq
    $xml=[Xml.Linq.XDocument]::Parse($registered.Xml);$ns=$xml.Root.Name.NamespaceName
    $settings=$xml.Root.Element([Xml.Linq.XName]::Get('Settings',$ns));if($settings -and $settings.Element([Xml.Linq.XName]::Get('Enabled',$ns))){$settings.Element([Xml.Linq.XName]::Get('Enabled',$ns)).Remove()}
    $definition=(Get-FileHash -InputStream ([IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($xml.ToString([Xml.Linq.SaveOptions]::DisableFormatting)+"`n"+$registered.GetSecurityDescriptor(7))))).Hash
    [IO.File]::WriteAllText((Join-Path $folder 'startup.json'),(@{owner=@{machine=$env:COMPUTERNAME;userSid=$Sid};taskName=$name;phase='created';definitionHash=$definition;scriptHash=(Get-FileHash -LiteralPath $startup).Hash}|ConvertTo-Json -Compress))
    return [pscustomobject]@{name=$name;startup=$startup;receipt=(Join-Path $folder 'startup.json')}
}
function Register-OldAppTasks([string]$Old,[string]$Tag){
    $saved='Performance Vertex Utility Saved Launch Settings '+$id+$Tag
    $scripts=$script:RooIndustriesScriptsRoot;$script:RooIndustriesScriptsRoot=Join-Path $Old 'backend\scripts'
    try {$action=New-RooIndustriesElevatedTaskAction (Join-Path $Old 'app\RooIndustries.OptimizationSuite.App.exe') @('--saved-settings') (Join-Path $Old 'app')}
    finally {$script:RooIndustriesScriptsRoot=$scripts}
    $script:tasks+=$saved
    Register-ScheduledTask -TaskName $saved -Action $action -Principal (New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest) -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $me) -Force|Out-Null
    $session=Join-Path $work ('session-'+$Tag)
    New-Item -ItemType Directory -Force -Path $session|Out-Null
    $request=Join-Path $session 'worker-request.json'
    [IO.File]::WriteAllText($request,(@{schemaVersion=1;repoRoot=$Old;sessionRoot=$session;confirm=$true}|ConvertTo-Json))
    $protected='Roo Industries Protected Session '+$id+$Tag
    $scripts=$script:RooIndustriesScriptsRoot;$script:RooIndustriesScriptsRoot=Join-Path $Old 'backend\scripts'
    try {$action=New-RooIndustriesElevatedTaskAction (Join-Path $Old 'backend\bin\optimizer\session\RooIndustries.SessionHost.exe') @('run',$request) (Join-Path $Old 'backend\bin\optimizer\session')}
    finally {$script:RooIndustriesScriptsRoot=$scripts}
    $script:tasks+=$protected
    Register-ScheduledTask -TaskName $protected -Description ('Roo Industries protected game session | '+$me+' | '+$session) -Action $action -Principal (New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest) -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $me) -Force|Out-Null
    return [pscustomobject]@{saved=$saved;protected=$protected;request=$request}
}
function Test-Move([string]$Old,[string]$Dir,[string]$Label,[string]$Mode,[string]$Reason,[switch]$Deletable,[string]$Kept=''){
    $run=Install $oldSetup $Old ($Label+'-'+$Mode+'-older')
    if($run.exit -ne 0){throw ('The earlier version did not install in '+$Old+': '+$run.exit+' '+(($run.log -split "`n"|Where-Object {$_ -match 'error|fail|abort|denied|cannot|could not'}|Select-Object -First 8) -join ' '))}
    $task=Register-OldGovernor $Old
    $apps=Register-OldAppTasks $Old $Mode
    $saved=$apps.saved;$protected=$apps.protected;$request=$apps.request
    if(-not $script:loadedProfile){$script:loadedProfile=[StandardUserPlant]::LoadProfile($user,$password)}
    $other=$script:other=(Get-LocalUser -Name $user).SID.Value
    $local=Join-Path (Get-ItemProperty -LiteralPath ('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\'+$other)).ProfileImagePath 'AppData\Local'
    $otherRoot=Join-Path $local ('roo-industries-rules-'+$Mode)
    Secure-For $otherRoot $other 'rules folder'
    $account=$env:COMPUTERNAME+'\'+$user
    $otherTask=Register-Governor $Old $other $otherRoot $(if($Mode -eq 'clm'){$account}else{$other})
    $named=([xml](@(& schtasks.exe /Query /TN ('\'+$otherTask) /XML) -join "`n")).Task.Principals.Principal.UserId
    $timer=Register-Timer $Old $other (Join-Path $local 'RooIndustriesOptimizationSuite')
    $oldHash=(Get-FileHash -LiteralPath $timer.startup).Hash
    $earlier=Join-Path $local ('RooIndustriesOptimizationSuite' -replace 'Industries','')
    Secure-For $earlier $other 'earlier data folder'
    Copy-Item -LiteralPath $hostMarker -Destination (Join-Path $Old 'backend\bin\optimizer\Optimizer.Host.exe') -Force
    $record=Join-Path $Old 'backend\state\game-tune-sessions\old-session.json'
    New-Item -ItemType Directory -Force -Path (Split-Path $record -Parent)|Out-Null;[IO.File]::WriteAllText($record,'{}')
    $data=Get-RooIndustriesLocalDataRoot
    $dataBefore=@('')+$(if(Test-Path -LiteralPath $data){(Snapshot $data) -split "`n"})
    if($Mode -ne 'wizard'){
        $oldApp=Join-Path $Old 'app\RooIndustries.OptimizationSuite.App.exe'
        Copy-Item -LiteralPath $windowMarker -Destination $oldApp -Force
        $open=Start-Process -FilePath $oldApp -PassThru;$script:held+=$open
        $deadline=[DateTime]::UtcNow.AddSeconds(10);do {Start-Sleep -Milliseconds 200;$open.Refresh()}while($open.MainWindowHandle -eq 0 -and [DateTime]::UtcNow -lt $deadline)
    }
    $ran=Ran $appMarker
    $acl=(Get-Acl -LiteralPath $Old).Sddl
    $rest={((Snapshot $Old) -split "`n"|Where-Object {$_ -notlike '\unins000.*'}) -join "`n"}
    $before=& $rest
    $lockdown=[Environment]::GetEnvironmentVariable('__PSLockdownPolicy','Machine')
    if($Mode -eq 'clm'){[Environment]::SetEnvironmentVariable('__PSLockdownPolicy','4','Machine')}
    try {$run=Install $moveSetup $Dir ($Label+'-'+$Mode) -Updater:($Mode -eq 'updater') -Wizard:($Mode -eq 'wizard')}
    finally {if($Mode -eq 'clm'){[Environment]::SetEnvironmentVariable('__PSLockdownPolicy',$lockdown,'Machine')}}
    if($Mode -eq 'clm'){Check ($run.log -like '*PowerShell runs in ConstrainedLanguage, so setup uses Task Scheduler only*') ('The clm upgrade from '+$Label+' sets up the governors through Task Scheduler only') (Governor-Lines $run)}
    $payload=Join-Path $default 'payload.txt'
    if($Mode -ne 'wizard'){
        $expected=if($Mode -eq 'updater'){1}else{0}
        $deadline=[DateTime]::UtcNow.AddSeconds(10)
        do {Start-Sleep -Milliseconds 500;$started=@((Ran $appMarker).Substring($ran.Length) -split "`r`n"|Where-Object {$_})}while($started.Count -lt $expected -and [DateTime]::UtcNow -lt $deadline)
        $new=@($started|Where-Object {$_ -like ('* from '+$default+'\app\')})
        Check ($open.WaitForExit(10000) -and $run.log -notlike '*Closed the app running without a window*' -and $new.Count -eq $started.Count -and $new.Count -eq $expected) ('The '+$Mode+' upgrade closes the old app that was open in '+$Label+' and starts only the new one') ([string]$open.HasExited+' '+($started -join '; '))
    }
    Check ($run.log -like ('*Setup dropped '+$record+' unread*') -and -not (Test-Path -LiteralPath (Join-Path $default 'backend\state\game-tune-sessions'))) ('The '+$Mode+' upgrade drops the old session records of the install '+$Label+' and names them') (($run.log -split "`n"|Where-Object {$_ -like '*dropped*'}) -join ' ')
    $changed=@(Compare-Object $dataBefore (@('')+$(if(Test-Path -LiteralPath $data){(Snapshot $data) -split "`n"}))|ForEach-Object {$_.InputObject}|Where-Object {$_ -notmatch '(?i)\\(worker-request\.json|timer[^\\|]*)\|'})
    Check ($changed.Count -eq 0) ('The '+$Mode+' upgrade of an install '+$Label+' leaves the data folder as it was apart from files the app regenerates') ($changed -join '; ')
    Check ($run.exit -eq 0 -and $run.log -like ('*Setup moves the install from '+$Old+' to '+$default+' and runs nothing from the old folder, because it cannot be protected ('+$Reason+'*') -and (Test-Path -LiteralPath $payload -PathType Leaf) -and [IO.File]::ReadAllText($payload) -eq '0.10.9') ('The '+$Mode+' upgrade of an install '+$Label+' ends installed under the protected default') ([string]$run.exit+' '+(($run.log -split "`n"|Where-Object {$_ -like '*moves the install*' -or $_ -like '*not protected*' -or $_ -like '*will not*'}) -join ' '))
    Check ($run.log -like '*Suspended 2 governor tasks*') ('The '+$Mode+' upgrade suspends the governors of both Windows users in the old folder '+$Label) (Governor-Lines $run)
    foreach($family in @(@{name=$task;sid=$me;program=$default+'\backend\bin\optimizer\Optimizer.Host.exe?policy-run?'+$env:LOCALAPPDATA;folder=$default+'\backend\bin\optimizer'},@{name=$otherTask;sid=$other;program=$default+'\backend\bin\optimizer\Optimizer.Host.exe?policy-run?'+$otherRoot+'\worker-request.json';folder=$default+'\backend\bin\optimizer'},@{name=$saved;sid=$me;program=$default+'\app\RooIndustries.OptimizationSuite.App.exe?--saved-settings';folder=$default+'\app'},@{name=$protected;sid=$me;program=$default+'\backend\bin\optimizer\session\RooIndustries.SessionHost.exe?run?'+$request;folder=$default+'\backend\bin\optimizer\session'})){
        $now=Get-ScheduledTask -TaskName $family.name -ErrorAction SilentlyContinue
        $action=@($now.Actions)[0]
        $shown=[string]$now.State+' '+$now.Principal.UserId+' '+$action.Execute+' '+$action.Arguments+' '+$action.WorkingDirectory
        Check ($now -and $now.State -ne 'Disabled' -and @($now.Actions).Count -eq 1 -and $action.Execute -ieq (Join-Path $env:SystemRoot 'System32\conhost.exe') -and $action.Arguments -like ('*"'+$default+'\backend\scripts\Start-RooIndustriesHelper.cmd" " ?'+$family.program+'*') -and $action.WorkingDirectory -ieq $family.folder -and ([Security.Principal.NTAccount]$now.Principal.UserId).Translate([Security.Principal.SecurityIdentifier]).Value -eq $family.sid -and $shown -notlike ('*'+$Old+'\*')) ('The '+$Mode+' upgrade from '+$Label+' replaces task '+$family.name+' with one that starts the new folder''s program, enabled, as the same user') $shown
    }
    if($Mode -eq 'clm'){
        $lookup=Join-Path $default 'backend\bin\optimizer\Optimizer.Host.exe'
        $ErrorActionPreference='Continue'
        $found=@(& $lookup --account-sid $account 2>$null) -join '';$foundExit=$LASTEXITCODE
        $missing=@(& $lookup --account-sid ($env:COMPUTERNAME+'\rooinst-missing-'+$id) 2>$null) -join '';$missingExit=$LASTEXITCODE
        $ErrorActionPreference='Stop'
        Check ($foundExit -eq 0 -and $found -ceq $other -and $missingExit -ne 0 -and $found -match '^S-1-' -and $missing -notmatch 'S-1-') ('The clm upgrade from '+$Label+' resolves the Windows user a task names by account through the helper') ('task user '+$named+'; lookup '+$foundExit+' '+$found+'; unknown '+$missingExit+' '+$missing)
    }
    if($Mode -eq 'wizard'){Check ($script:wizardItems -eq 2 -and @((Ran $appMarker).Substring($ran.Length) -split "`r`n"|Where-Object {$_ -like ('* from '+$default+'\app\')}).Count -eq 1) ('The wizard upgrade from '+$Label+' offers to open the app on its last page and opens it from the new folder') ('items '+$script:wizardItems+'; '+(Ran $appMarker).Substring($ran.Length))}
    Check ((Get-Content -LiteralPath $request -Raw|ConvertFrom-Json).repoRoot -ieq $default) ('The '+$Mode+' upgrade from '+$Label+' points the protected session request at the new folder') (Get-Content -LiteralPath $request -Raw)
    $startup=[IO.File]::ReadAllText($timer.startup)
    Check ($startup -like ('*'+$default+'\backend\bin\optimizer\*') -and $startup -notlike ('*'+$Old+'\*') -and (Get-Content -LiteralPath $timer.receipt -Raw|ConvertFrom-Json).scriptHash -eq (Get-FileHash -LiteralPath $timer.startup).Hash -and $run.log -like ('*Timer startup: refreshed: timer startup '+$timer.name+'*')) ('The '+$Mode+' upgrade from '+$Label+' points the timer startup of another Windows user at the new folder') ($startup+' '+(($run.log -split "`n"|Where-Object {$_ -like '*Timer startup*'}) -join ' '))
    $refreshed=@($run.log -split "`n"|Where-Object {$_ -like ('*Timer startup: refreshed: timer startup '+$timer.name+'*')})
    Check ($refreshed.Count -eq 1 -and $run.log -notlike '*Timer startup refresh failed*' -and -not (Test-Path -LiteralPath (Join-Path $earlier 'operations'))) ('The '+$Mode+' upgrade from '+$Label+' rewrites the timer startup of a Windows user with an earlier and a current data folder once and leaves the earlier folder alone') (($run.log -split "`n"|Where-Object {$_ -like '*Timer startup*'}) -join ' ')
    $refresh={$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$fixtureKey;try {(@((@{schemaVersion=1;repoRoot=$default;confirm=$true}|ConvertTo-Json -Compress)|& (Join-Path $default 'backend\bin\optimizer\Optimizer.Host.exe') timer-refresh-profiles '-') -join "`n")|ConvertFrom-Json} finally {$env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=''}}
    $newScript=[IO.File]::ReadAllBytes($timer.startup)
    $stale=Get-Content -LiteralPath $timer.receipt -Raw|ConvertFrom-Json;$stale.scriptHash=$oldHash
    [IO.File]::WriteAllText($timer.receipt,($stale|ConvertTo-Json -Compress))
    $changedScript=[byte[]]($newScript+[Text.Encoding]::UTF8.GetBytes("Write-Output changed`n"))
    [IO.File]::WriteAllBytes($timer.startup,$changedScript)
    $refusedRefresh=& $refresh
    Check ($refusedRefresh.status -ne 'completed' -and [string]$refusedRefresh.error.message -like ('*kept: timer startup '+$timer.name+': The timer startup script differs from its receipt*') -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($timer.startup)) -ceq [Convert]::ToBase64String($changedScript)) ('After the '+$Mode+' upgrade from '+$Label+' a timer startup script that matches neither its receipt nor the new script is refused and kept') ([string]$refusedRefresh.status+' '+$refusedRefresh.error.message)
    [IO.File]::WriteAllBytes($timer.startup,$newScript)
    $receiptOnly=& $refresh
    Check ($receiptOnly.status -eq 'completed' -and @($receiptOnly.data.messages) -contains ('refreshed: timer startup '+$timer.name) -and (Get-Content -LiteralPath $timer.receipt -Raw|ConvertFrom-Json).scriptHash -eq (Get-FileHash -LiteralPath $timer.startup).Hash -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($timer.startup)) -ceq [Convert]::ToBase64String($newScript)) ('After the '+$Mode+' upgrade from '+$Label+' a stale timer receipt next to the new script is rewritten and the script is left as it is') ([string]$receiptOnly.status+' '+(@($receiptOnly.data.messages) -join '; ')+' '+$receiptOnly.error.message)
    $productionMarkers=@(Get-Item -LiteralPath $shared -ErrorAction SilentlyContinue|ForEach-Object {$key=$_;@($otherRoot,(Split-Path $timer.receipt -Parent|Split-Path -Parent|Split-Path -Parent),$earlier)|Where-Object {$null -ne $key.GetValue((Get-RooIndustriesDataRootMarkerName $_))}})
    Check ($productionMarkers.Count -eq 0) ('The '+$Mode+' upgrade case from '+$Label+' keeps the markers of the other Windows user in its own fixture key') ($productionMarkers -join '; ')
    $uninstall=Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1'
    Check ($uninstall.UninstallString -like ('"'+$default+'\unins*.exe"*') -and $uninstall.QuietUninstallString -like ('"'+$default+'\unins*.exe"*') -and -not (Test-Path -LiteralPath (Join-Path $Old 'unins000.exe')) -and -not (Test-Path -LiteralPath (Join-Path $Old 'unins000.dat')) -and $run.log -like ('*Deleted the uninstaller '+$Old+'\unins000.exe*')) ('The '+$Mode+' upgrade from '+$Label+' points the uninstall entry only at the new folder and deletes the old uninstaller') ($uninstall.UninstallString+' | '+(($run.log -split "`n"|Where-Object {$_ -like '*uninstaller*'}) -join ' '))
    Check (-not (Ran $hostMarker)) ('The '+$Mode+' upgrade never runs the program in the old folder '+$Label) (Ran $hostMarker)
    Check $(if($Deletable){-not (Test-Path -LiteralPath $Old)}else{(Test-Path -LiteralPath $Old) -and (Get-Acl -LiteralPath $Old).Sddl -ceq $acl -and (& $rest) -ceq $before -and $run.log -like $(if($Kept){'*Kept '+$Old+', because '+$Kept+'*'}else{'*Left '+$Old+' in place*'})}) ('The '+$Mode+' upgrade deletes the old folder '+$Label+' only as far as it can without administrator rights') (($run.log -split "`n"|Where-Object {$_ -like '*in place*' -or $_ -like '*without administrator rights*' -or $_ -like '*Kept *'}) -join ' ')
    Check ($Dir -ieq $Old -or -not (Test-Path -LiteralPath $Dir)) ('The folder passed on the command line does not redirect the move from '+$Label) $Dir
    Assert-Admin $default ('Moved install '+$Label)
    Unregister-ScheduledTask -TaskName $protected -Confirm:$false
    Uninstall $default
    foreach($name in $task,$saved,$otherTask,$timer.name){if(Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue){Unregister-ScheduledTask -TaskName $name -Confirm:$false}}
}
function Test-Cleanup([string]$Mode){
    $old=Join-Path $parent ('open-'+$Mode)
    Open-Folder $old
    $run=Install $oldSetup $old ('open-'+$Mode+'-older')
    if($run.exit -ne 0){throw ('The earlier version did not install in '+$old+': '+$run.exit)}
    $keep=Join-Path $old 'keep'
    [IO.DirectoryInfo]::new($keep).Create((New-RooIndustriesProtectedSecurity))
    [IO.File]::WriteAllText((Join-Path $keep 'canary.txt'),'canary')
    $outside=Join-Path $parent ('outside-'+$Mode)
    Open-Folder $outside
    [IO.File]::WriteAllText((Join-Path $outside 'canary.txt'),'canary')
    New-Item -ItemType Junction -Path (Join-Path $old 'link') -Target $outside|Out-Null
    $readOnly=Join-Path $old 'aaa-read-only.txt'
    [IO.File]::WriteAllText($readOnly,'fixture')
    [IO.File]::SetAttributes($readOnly,'ReadOnly')
    $armed=[SwapDuringDelete]::Arm($readOnly,$readOnly,$null,$null,$null)
    try {$run=Install $govSetup $old ('open-'+$Mode) -Updater:($Mode -eq 'updater')} finally {[void]$armed.Finish()}
    Check ($armed.Token -eq 'Administrators deny-only, 0 privileges, integrity S-1-16-8192') ('The '+$Mode+' move deletes with a token that has no administrator group, no privileges and medium integrity') $armed.Token
    Check (-not (Test-Path -LiteralPath $readOnly)) ('The '+$Mode+' move deletes a read-only file in the old folder')
    $left=@(Get-ChildItem -LiteralPath $old -Recurse -Force -ErrorAction SilentlyContinue|ForEach-Object {$_.FullName.Substring($old.Length)}|Sort-Object)
    Check ($run.exit -eq 0 -and ($left -join ',') -eq '\keep,\keep\canary.txt' -and $run.log.Contains((Join-Path $keep 'canary.txt')+' in place')) ('The '+$Mode+' move deletes the old folder without administrator rights and keeps the admin-only file it logs') ([string]$run.exit+' '+($left -join ', ')+' | '+(($run.log -split "`n"|Where-Object {$_ -like '*in place*' -or $_ -like '*administrator rights*' -or $_ -like '*Kept *'}) -join ' '))
    Check ((Test-Path -LiteralPath (Join-Path $outside 'canary.txt')) -and -not (Test-Path -LiteralPath (Join-Path $old 'link'))) ('The '+$Mode+' move removes a link in the old folder and deletes nothing behind it')
    Uninstall $default
}
function Open-Folder([string]$Path){New-Item -ItemType Directory -Path $Path|Out-Null;Grant $Path 'S-1-5-32-545' 'Modify' 'Allow' 'ContainerInherit, ObjectInherit'}
function Grant([string]$Path,[string]$Sid,[string]$Rights,[string]$Type='Allow',[string]$Inherit='None'){
    $acl=Get-Acl -LiteralPath $Path
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]$Sid,$Rights,$Inherit,'None',$Type))
    Set-Acl -LiteralPath $Path -AclObject $acl
}
function Parity([string]$Root,[string]$Label,[bool]$Pass,[string]$Held='',[bool]$AllowWriters=$false,[bool]$Protect=$false){
    $report=Join-Path $work 'parity.txt'
    Remove-Item -LiteralPath $report -ErrorAction SilentlyContinue
    & $hostExe --install-folder $Root $report @(if($Held){'--held',$Held}) @(if($AllowWriters){'--allow-writers'}) @(if($Protect){'--protect'})|Out-Null;$code=$LASTEXITCODE
    $text=if(Test-Path -LiteralPath $report){[IO.File]::ReadAllText($report)}else{''}
    $hostProblem=if($code -eq 0 -and $text.StartsWith("pass`n")){''}else{'refused: '+$text}
    $scriptProblem=Get-RooIndustriesInstallFolderProblem $Root -Held $Held -AllowWriters:$AllowWriters -Protect:$Protect
    Check ([bool]$hostProblem -eq [bool]$scriptProblem -and [bool]$scriptProblem -ne $Pass) ('Both install folder checks '+$(if($Pass){'pass'}else{'refuse'})+' '+$Label) ('host: '+$hostProblem+'; script: '+$scriptProblem)
}
function Test-Parity {
    $base=$parity
    if($problem=Get-RooIndustriesInstallFolderProblem $base -Protect){throw ('The parity fixture under '+$drive+' could not be protected: '+$problem+'; '+$drive+' is '+(Get-Acl -LiteralPath $drive).Sddl)}
    $case={param($Name)$path=Join-Path $base $Name;New-RooIndustriesProtectedFolder $path;New-Item -ItemType Directory -Path (Join-Path $path 'sub')|Out-Null;[IO.File]::WriteAllText((Join-Path $path 'sub\file.txt'),'fixture');$path}
    Parity (& $case 'clean') 'a protected folder' $true
    $path=& $case 'owner';Grant (Join-Path $path 'sub') 'S-1-5-32-545' 'Modify' 'Allow' 'ContainerInherit, ObjectInherit';[void](Plant (Join-Path $path 'sub\planted.txt'))
    $reset=[Security.AccessControl.DirectorySecurity]::new();$reset.SetAccessRuleProtection($false,$true);[IO.DirectoryInfo]::new((Join-Path $path 'sub')).SetAccessControl($reset)
    Parity $path 'a file a standard user owns' $false
    Parity $path 'a file a standard user owns, for the app''s own readers' $false '' $true
    $path=& $case 'allow';Grant (Join-Path $path 'sub\file.txt') 'S-1-5-32-545' 'Read';Parity $path 'an explicit allow entry' $false
    $path=& $case 'deny';Grant (Join-Path $path 'sub\file.txt') (Get-LocalUser -Name $user).SID.Value 'Write' 'Deny';Parity $path 'an explicit deny entry' $false
    $path=& $case 'rootdeny';Grant $path (Get-LocalUser -Name $user).SID.Value 'Write' 'Deny';Parity $path 'a deny entry on the folder itself' $false
    $path=& $case 'rootread';Grant $path 'S-1-5-11' 'ReadAndExecute' 'Allow' 'ContainerInherit, ObjectInherit';Parity $path 'a third-party read entry on the folder itself' $false
    $path=& $case 'silent';New-Item -ItemType Directory -Force -Path (Join-Path $path 'backend\bin\optimizer')|Out-Null;Copy-Item -LiteralPath (Join-Path $silentHost 'Optimizer.Host.exe') -Destination (Join-Path $path 'backend\bin\optimizer')
    $problem=Get-RooIndustriesHostInstallFolderProblem $path $path $false
    Check ($problem -like '*without a decision*') 'The script check refuses when the helper exits 0 without a pass report' $problem
    $path=& $case 'unreadable';$file=Join-Path $path 'sub\file.txt';$only=[Security.AccessControl.FileSecurity]::new();$only.SetAccessRuleProtection($true,$false);$only.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]'S-1-5-18','FullControl','Allow'));[IO.File]::SetAccessControl($file,$only)
    try {Parity $path 'a file administrators cannot open' $false} finally {& icacls.exe $file /reset /Q|Out-Null}
    $path=& $case 'writer';Grant $path 'S-1-5-32-545' 'Modify' 'Allow' 'ContainerInherit, ObjectInherit';Parity $path 'a folder standard users can change' $false
    $path=& $case 'inherits';$acl=Get-Acl -LiteralPath $path;$acl.SetAccessRuleProtection($false,$true);Set-Acl -LiteralPath $path -AclObject $acl;Parity $path 'a folder that inherits permissions' $false
    $path=& $case 'hardlink';New-Item -ItemType HardLink -Path (Join-Path $path 'sub\second.txt') -Target (Join-Path $path 'sub\file.txt')|Out-Null;Parity $path 'a file with another hard link' $false
    $path=& $case 'junction';New-Item -ItemType Junction -Path (Join-Path $path 'link') -Target (Join-Path $path 'sub')|Out-Null;Parity $path 'a link inside the folder' $false
    $path=& $case 'open';$stream=[IO.File]::Open((Join-Path $path 'sub\file.txt'),'Open','ReadWrite','ReadWrite')
    try {Parity $path 'a file another program holds open for writing' $false;Parity $path 'a file another program holds open for writing, for the app''s own readers' $true '' $true} finally {$stream.Dispose()}
    $path=& $case 'busy';$stream=[IO.File]::Open((Join-Path $path 'sub\file.txt'),'Open','ReadWrite','None')
    try {Parity $path 'a file another program holds with no sharing, for the app''s own readers' $true '' $true} finally {$stream.Dispose()}
    $path=Join-Path $base 'early';Open-Folder $path;$file=Join-Path $path 'state.json';[IO.File]::WriteAllText($file,'{}')
    $early=Open-AsUser $file
    try {
        Check ($early -is [IO.Stream]) 'A standard user can open a file for writing before its folder is protected' $early
        Parity $path 'a folder being protected while a standard user holds a file in it open for writing' $false '' $false $true
    } finally {if($early -is [IO.Stream]){$early.Dispose()}}
    Parity $path 'that folder being protected once the standard user closes the file' $true '' $false $true
    $outcome=Test-UserWrite $file;Check ($outcome -like 'refused*') 'After protection a standard user cannot open that file for writing' $outcome
    $path=& $case 'held';$data=Join-Path $path 'unins000.dat';[IO.File]::WriteAllText($data,'log');$stream=[IO.File]::Open($data,'Open','ReadWrite','None')
    try {
        Parity $path 'a folder whose only file open for writing is the uninstaller log they were given' $true $data
        $other=[IO.File]::Open((Join-Path $path 'sub\file.txt'),'Open','ReadWrite','ReadWrite')
        try {Parity $path 'a folder with the given uninstaller log and another file open for writing' $false $data} finally {$other.Dispose()}
    } finally {$stream.Dispose()}
    $stream=[IO.File]::Open((Join-Path $path 'sub\file.txt'),'Open','ReadWrite','Read')
    try {Parity $path 'a given file open for writing below the top of the folder' $false (Join-Path $path 'sub\file.txt')} finally {$stream.Dispose()}
    $parent=& $case 'parent';Grant $parent 'S-1-5-32-545' 'Modify' 'Allow' 'ContainerInherit, ObjectInherit';$path=Join-Path $parent 'app';New-RooIndustriesProtectedFolder $path;Parity $path 'a folder whose parent standard users can rename' $false
    $real=& $case 'real';New-RooIndustriesProtectedFolder (Join-Path $real 'app');$link=Join-Path $base 'chain';New-Item -ItemType Junction -Path $link -Target $real|Out-Null;Parity (Join-Path $link 'app') 'a folder reached through a junction' $false
    Parity (Join-Path $base 'absent') 'a missing folder' $false
    $letter=@(68..90|ForEach-Object {[string][char]$_+':'}|Where-Object {-not (Test-Path -LiteralPath ($_+'\'))})[-1]
    $mapped=& $case 'mapped';New-RooIndustriesProtectedFolder (Join-Path $mapped 'app')
    & subst.exe $letter $mapped
    try {Parity ($letter+'\app') 'a folder reached through a substituted drive' $false} finally {& subst.exe $letter /D}
    $volume=$drive.TrimEnd('\');$state=(& fsutil.exe 8dot3name query $volume|Out-String)
    & fsutil.exe 8dot3name set $volume 0|Out-Null
    try {$long=& $case 'a folder with a long name';$short=(& cmd.exe /c ('for %I in ("'+$long+'") do @echo %~sI')|Out-String).Trim()}
    finally {if($state -match 'state is: (\d)'){& fsutil.exe 8dot3name set $volume $Matches[1]|Out-Null}}
    if($short -ieq $long){throw ('The runner gave '+$long+' no short name: '+$state)}
    New-RooIndustriesProtectedFolder (Join-Path $long 'app');Parity (Join-Path $short 'app') 'a folder named by its short name' $true
    $common=Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1'
    $lockdown=[Environment]::GetEnvironmentVariable('__PSLockdownPolicy','Machine')
    [Environment]::SetEnvironmentVariable('__PSLockdownPolicy','4','Machine')
    try {$text=& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command ('$ExecutionContext.SessionState.LanguageMode;try{. '''+$common+''';$p=Get-RooIndustriesInstallFolderProblem '''+(Join-Path $base 'clean')+'''}catch{$p=$_.Exception.Message};if($p){''REFUSED ''+$p}else{''ALLOWED''}') 2>&1|Out-String}
    finally {[Environment]::SetEnvironmentVariable('__PSLockdownPolicy',$lockdown,'Machine')}
    $missing='REFUSED '+(Join-Path $base 'clean')+' could not be checked because '+(Join-Path $base 'clean\backend\bin\optimizer\Optimizer.Host.exe')+' is missing'
    Check ($text -like 'ConstrainedLanguage*' -and ($text -replace '\s') -like ('*'+($missing -replace '\s')+'*') -and $text -notlike '*ALLOWED*') 'In Constrained Language the script check refuses a protected folder without the installed helper' $text
    & $hostExe --install-folder (Join-Path $base 'clean') (Join-Path $work 'parity.txt')|Out-Null
    Check ($LASTEXITCODE -eq 0 -and [IO.File]::ReadAllText((Join-Path $work 'parity.txt')).StartsWith("pass`n")) 'The native check still passes that folder, so setup decides in Constrained Language' ([IO.File]::ReadAllText((Join-Path $work 'parity.txt')))
}
$errors=[Collections.Generic.List[object]]::new()
$script:tasks=@()
$script:held=@()
$script:vhd=''
$script:keys=@()
$shared='HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
$watchdog='RooIndustriesOptimizationSuite.GovernorSetupWatchdog'
$forced=@'
Import-Module ScheduledTasks
function Test-ForcedFailure([string]$Line){(Test-Path -LiteralPath 'RULES') -and $script:Action -eq 'Resume' -and @(Get-Content -LiteralPath 'RULES'|Where-Object {$_ -and ($Line+' @ '+(@(Get-PSCallStack|ForEach-Object {$_.Command}) -join ' ')) -like $_}).Count -gt 0}
$realSchtasks=$schtasks
$schtasks={if(Test-ForcedFailure ('schtasks '+($args -join ' '))){& $env:ComSpec /d /c exit 1}else{& $realSchtasks @args}}
function Set-ScheduledTask {if(Test-ForcedFailure ('Set-ScheduledTask '+(@($args|Where-Object {$_ -is [string]}) -join ' '))){throw 'forced'};ScheduledTasks\Set-ScheduledTask @args}
function Enable-ScheduledTask {if(Test-ForcedFailure ('Enable-ScheduledTask '+(@($args|Where-Object {$_ -is [string]}) -join ' '))){throw 'forced'};ScheduledTasks\Enable-ScheduledTask @args}
'@
$recover={if(Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue){Start-ScheduledTask -TaskName $watchdog;$deadline=[DateTime]::UtcNow.AddSeconds(60);do {Start-Sleep -Seconds 1}while((Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue).State -eq 'Running' -and [DateTime]::UtcNow -lt $deadline)}}
try {
    New-Item -ItemType Directory -Path $work|Out-Null
    $hostDir=Join-Path $work 'host'
    $hookHost=Join-Path $work 'hook-host'
    & dotnet.exe publish (Join-Path $Source 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release -r win-x64 --self-contained true -o $hostDir -p:UseSharedCompilation=false|Out-Host
    if($LASTEXITCODE -ne 0){throw 'The native helper did not build'}
    $hostExe=Join-Path $hostDir 'Optimizer.Host.exe'
    $appMarker=New-Marker 'RooIndustriesAppMarker'
    $flipHost=Join-Path $work 'flip-host'
    New-Item -ItemType Directory -Path $flipHost|Out-Null
    Add-Type -OutputAssembly (Join-Path $flipHost 'Optimizer.Host.exe') -OutputType ConsoleApplication -TypeDefinition 'public static class RooIndustriesFlipHost { public static int Main(string[] args) { bool protect = args.Length > 3; System.IO.File.WriteAllText(args[2], protect ? "pass\n" : args[1] + " changed after its first check"); return protect ? 0 : 1; } }'
    $windowMarker=Join-Path $work 'RooIndustriesWindowMarker.exe'
    Add-Type -OutputAssembly $windowMarker -OutputType WindowsApplication -ReferencedAssemblies System.Windows.Forms -TypeDefinition ('public static class RooIndustriesWindowMarker { public static void Main(string[] args) { System.IO.File.AppendAllText(@"'+$windowMarker+'.txt", "ran " + string.Join(" ", args) + "\r\n"); System.Windows.Forms.Application.Run(new System.Windows.Forms.Form { Text = "Old app" }); } }')
    $silentHost=Join-Path $work 'silent-host'
    New-Item -ItemType Directory -Path $silentHost|Out-Null
    Copy-Item -LiteralPath (New-Marker 'RooIndustriesSilentHost') -Destination (Join-Path $silentHost 'Optimizer.Host.exe')
    if($problem=Get-RooIndustriesInstallFolderProblem $parent -Protect){throw ('The custom drive folder could not be protected: '+$problem+'; '+$drive+' is '+(Get-Acl -LiteralPath $drive).Sddl)}
    New-LocalUser -Name $user -Password (ConvertTo-SecureString $password -AsPlainText -Force) -PasswordNeverExpires -AccountNeverExpires|Out-Null
    if(-not @(Get-LocalGroupMember -SID 'S-1-5-32-545'|Where-Object {$_.Name -like ('*\'+$user)}).Count){Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $user}
    Section 'parity' {Test-Parity}
    $hostMarker=New-Marker 'RooIndustriesHostMarker'
    $older=Join-Path $work 'older'
    New-Item -ItemType Directory -Path $older|Out-Null
    & git -C $Source fetch --quiet --depth 1 origin $main
    if($LASTEXITCODE -ne 0){throw 'The earlier version could not be fetched'}
    & git -C $Source archive --format=tar -o (Join-Path $work 'older.tar') $main -- tools/release backend/scripts/BrandCompatibility.Common.ps1 backend/scripts/Invoke-GovernorSetup.ps1 backend/scripts/Start-RooIndustriesHelper.cmd backend/native/ProcessOutput/RooIndustriesProcessStop.cs assets/brand/roo-industries/favicon.ico LICENSE
    if($LASTEXITCODE -ne 0){throw 'The earlier version could not be unpacked'}
    & tar.exe -xf (Join-Path $work 'older.tar') -C $older
    $oldSetup=Stage $older '0.9.0'
    $newSetup=Stage $Source '0.10.0'
    $govSetup=Stage $Source '0.10.1' -Governor
    $fixtureKey=New-MarkerKey
    $moveSetup=Stage $Source '0.10.9' -Governor -MarkerKey $fixtureKey
    $hookExe=Join-Path $hookHost 'Optimizer.Host.exe'

    Section 'fresh' {
    $fresh=Join-Path $parent 'fresh'
    $run=Install $newSetup $fresh 'fresh'
    $rename=if(Test-Path -LiteralPath (Join-Path $work 'rename.txt')){[IO.File]::ReadAllText((Join-Path $work 'rename.txt'))}else{'the probe did not run'}
    Check ($rename -ceq ('held '+$fresh+';held '+$parent)) 'Setup holds the install folder and its parent so neither can be renamed while it installs' $rename
    Check ($run.exit -eq 0 -and [IO.File]::ReadAllText((Join-Path $fresh 'payload.txt')) -eq '0.10.0') 'A fresh install to a folder on another drive succeeds' $run.exit
    Write-Output (($run.log -split "`n"|Where-Object {$_ -like '*unpacked its helper*'}) -join ' ')
    Assert-Admin $fresh 'Fresh install'
    $record=Join-Path $fresh 'backend\state\game-tune-sessions\kept-session.json'
    New-Item -ItemType Directory -Force -Path (Split-Path $record -Parent)|Out-Null;[IO.File]::WriteAllText($record,'{}')
    $outcome=Test-UserWrite $record;Check ($outcome -like 'refused*') 'Fresh install: a standard user cannot open a state file for writing' $outcome
    $busy=[IO.File]::Open($record,'Open','Read','None')
    try {Parity $fresh 'a fresh install whose state file another program keeps busy, for the app''s own readers' $true '' $true} finally {$busy.Dispose()}
    $loose=Join-Path (Split-Path $record -Parent) 'loose-session.json';[IO.File]::WriteAllText($loose,'{}');Grant $loose 'S-1-5-32-545' 'Write'
    $writer=Open-AsUser $loose
    try {
        Check ($writer -is [IO.Stream]) 'Fresh install: a state file that gives standard users write lets one open it' $writer
        Parity $fresh 'a fresh install where a standard user holds a state file open for writing, for the app''s own readers' $false '' $true
    } finally {if($writer -is [IO.Stream]){$writer.Dispose()};Remove-Item -LiteralPath $loose -Force}
    foreach($round in 1,2){
        $run=Install $newSetup $fresh ('fresh-upgrade-'+$round)
        Check ($run.exit -eq 0) ('Upgrade '+$round+' over the fresh install succeeds') ([string]$run.exit+' '+(($run.log -split "`n"|Where-Object {$_ -like '*not protected*'}) -join ' '))
        Check ((Test-Path -LiteralPath $record) -and $run.log -notlike '*Setup dropped*') ('Upgrade '+$round+' over a protected install keeps its session records')
    }
    Uninstall $fresh
    }

    Section 'planted' {
    $planted=Join-Path $parent 'planted'
    Open-Folder $planted
    $run=Install $oldSetup $planted 'planted-older'
    if($run.exit -ne 0){throw ('The earlier version did not install: '+$run.exit)}
    $outcome=Plant (Join-Path $planted 'backend\planted.ps1')
    Check ($outcome -eq 'created') 'The earlier version leaves its custom install folder open to a standard user' $outcome
    $run=Install $newSetup $planted 'planted-upgrade'
    $payload=Join-Path $default 'payload.txt'
    Check ($run.exit -eq 0 -and $run.log -like ('*Setup moves the install from '+$planted+' to '+$default+' and runs nothing from the old folder, because it cannot be protected (*backend\planted.ps1 is owned by *') -and (Test-Path -LiteralPath $payload -PathType Leaf) -and [IO.File]::ReadAllText($payload) -eq '0.10.0') 'The upgrade moves a custom install folder with a file a standard user added to the protected default and names the reason' ([string]$run.exit+' '+(($run.log -split "`n"|Where-Object {$_ -like '*moves the install*' -or $_ -like '*not protected*'}) -join ' '))
    Check (-not (Test-Path -LiteralPath $planted) -and $run.log -like ('*Deleted '+$planted+' without administrator rights*')) 'After the move the old install folder is deleted without administrator rights' (Snapshot $planted)
    Assert-Admin $default 'Moved install'
    Uninstall $default
    }

    Section 'clean' {
    $clean=Join-Path $parent 'clean'
    Open-Folder $clean
    $run=Install $oldSetup $clean 'clean-older'
    if($run.exit -ne 0){throw ('The earlier version did not install: '+$run.exit)}
    $record=Join-Path $clean 'backend\state\game-tune-sessions\old-session.json'
    New-Item -ItemType Directory -Force -Path (Split-Path $record -Parent)|Out-Null;[IO.File]::WriteAllText($record,'{}')
    $outcome=Test-UserWrite $record;Check ($outcome -eq 'opened') 'The earlier version lets a standard user open a state file of its custom install for writing' $outcome
    $run=Install $newSetup $clean 'clean-upgrade'
    Check ($run.exit -eq 0 -and [IO.File]::ReadAllText((Join-Path $clean 'payload.txt')) -eq '0.10.0') 'The upgrade of a clean earlier custom install succeeds' $run.exit
    Check (-not (Test-Path -LiteralPath $record) -and $run.log -like ('*Setup dropped '+$record+' unread*')) 'The upgrade of a folder others could change drops its old session records unread and names them' (($run.log -split "`n"|Where-Object {$_ -like '*dropped*'}) -join ' ')
    Assert-Admin $clean 'Upgraded install'
    New-Item -ItemType Directory -Force -Path (Split-Path $record -Parent)|Out-Null;[IO.File]::WriteAllText($record,'{}')
    $outcome=Test-UserWrite $record;Check ($outcome -like 'refused*') 'After the upgrade a standard user cannot open a state file for writing' $outcome
    Uninstall $clean
    }

    Section 'dev' {
    $dev=Join-Path $parent 'dev'
    Open-Folder $dev
    New-Item -ItemType Directory -Path (Join-Path $dev 'backend'),(Join-Path $dev 'setup')|Out-Null
    Copy-Item -LiteralPath (Join-Path $Source 'backend\scripts') -Destination (Join-Path $dev 'backend\scripts') -Recurse
    foreach($site in @(@('GameTuneSession.Common.ps1','Resolve-RooIndustriesGameTuneStateRoot'),@('ProcessGovernor.Common.ps1','Resolve-RooIndustriesProcessGovernorStateRoot'),@('ProcessPolicy.Common.ps1','Resolve-RooIndustriesProcessPolicyStateRoot'))){
        $text=& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command ('try{. '''+(Join-Path $dev ('backend\scripts\'+$site[0]))+''';'+$site[1]+' '''';''USED''}catch{$_.Exception.Message}') 2>&1|Out-String
        Check ($text -like '*because its install folder is not protected*') ($site[1]+' refuses the state folder of an install folder a standard user can change') $text
    }
    $ErrorActionPreference='Continue'
    $text=& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $dev 'backend\scripts\Invoke-GovernorSetup.ps1') -Action Suspend -AppRoot $dev -StatePath (Join-Path $dev 'setup\governor-suspended.json') 2>&1|Out-String
    $ErrorActionPreference='Stop'
    Check ($LASTEXITCODE -ne 0 -and ($text -replace '\s') -like '*becauseitsinstallfolderisnotprotected*' -and -not (Test-Path -LiteralPath (Join-Path $dev 'setup\governor-suspended.json'))) 'Governor setup refuses a setup folder a standard user can change' $text
    }

    Section 'swap' {
    $swap=Join-Path $parent 'swap'
    Open-Folder $swap
    $run=Install $oldSetup $swap 'swap-older'
    if($run.exit -ne 0){throw ('The earlier version did not install: '+$run.exit)}
    [void](Register-Governor $swap)
    $outcome=Plant (Join-Path $swap 'backend\bin\optimizer\Optimizer.Host.exe') ([IO.File]::ReadAllBytes($hostMarker))
    Check ($outcome -eq 'created') 'A standard user can swap the helper of the earlier custom install for another program' $outcome
    $run=Install $govSetup $swap 'swap-upgrade'
    Check ($run.log -like '*Suspended 1 governor tasks*') 'The upgrade suspends the governor of the swapped install' (($run.log -split "`n"|Where-Object {$_ -like '*overnor*'}) -join ' ')
    Check (-not (Ran $hostMarker)) 'The upgrade never runs the program the standard user put in place of the helper' (Ran $hostMarker)
    Check ($run.exit -eq 0 -and (Get-FileHash -LiteralPath (Join-Path $swap 'backend\bin\optimizer\Optimizer.Host.exe')).Hash -eq (Get-FileHash -LiteralPath $hostExe).Hash) 'The upgrade replaces the swapped helper with its own' $run.exit
    Uninstall $swap
    }

    Section 'unsafe' {
    $owned=Join-Path $parent 'owned'
    New-RooIndustriesProtectedFolder $owned
    & icacls.exe $owned /setowner $user|Out-Null
    $run=Install $newSetup (Join-Path $owned 'app') 'owned-parent'
    Check ($run.exit -ne 0 -and $run.log -like ('*Setup will not use the install folder '+$owned+'\app because it is not protected ('+$owned+' is owned by *') -and -not (Test-Path -LiteralPath (Join-Path $owned 'app\payload.txt'))) 'Setup refuses an install folder whose parent a standard user owns and names the folder' $run.exit
    $real=Join-Path $parent 'real'
    New-RooIndustriesProtectedFolder $real
    $chain=Join-Path $parent 'chain'
    New-Item -ItemType Junction -Path $chain -Target $real|Out-Null
    $run=Install $newSetup (Join-Path $chain 'app') 'junction-parent'
    Check ($run.exit -ne 0 -and $run.log -like ('*Setup will not use the install folder '+$chain+'\app because it is not protected ('+$chain+' is a link*') -and -not (Test-Path -LiteralPath (Join-Path $real 'app\payload.txt'))) 'Setup refuses an install folder reached through a junction and names the folder' $run.exit
    $silentSetup=Stage $Source '0.10.3' -HostFrom $silentHost
    $silent=Join-Path $parent 'silent'
    New-RooIndustriesProtectedFolder $silent
    $run=Install $silentSetup $silent 'silent-host'
    Check ($run.exit -ne 0 -and $run.log -like ('*Setup will not use the install folder '+$silent+' because it is not protected (setup could not check it)*') -and -not (Test-Path -LiteralPath (Join-Path $silent 'payload.txt'))) 'Setup refuses when its helper exits 0 without a pass report' ([string]$run.exit+' '+(($run.log -split "`n"|Where-Object {$_ -like '*not protected*'}) -join ' '))
    }

    Section 'uninstall' {
    $failing=Join-Path $parent 'failing'
    $run=Install $govSetup $failing 'failing-install'
    if($run.exit -ne 0){throw ('The install for the uninstall case failed: '+$run.exit)}
    $task=Register-Governor $failing
    $families=Register-Families $failing
    Grant $failing 'S-1-5-32-545' 'Modify' 'Allow' 'ContainerInherit, ObjectInherit'
    $canary=Join-Path $parent 'canary'
    Open-Folder $canary
    [IO.File]::WriteAllText((Join-Path $canary 'keep.txt'),'canary')
    $link=Join-Path $failing 'setup'
    if(Test-Path -LiteralPath $link){Remove-Item -LiteralPath $link -Recurse -Force}
    New-Item -ItemType Junction -Path $link -Target $canary|Out-Null
    $keep=Join-Path $failing 'keep'
    [IO.DirectoryInfo]::new($keep).Create((New-RooIndustriesProtectedSecurity))
    [IO.File]::WriteAllText((Join-Path $keep 'canary.txt'),'canary')
    $swap=Join-Path $failing 'swap'
    New-Item -ItemType Directory -Path (Join-Path $swap '2')|Out-Null
    foreach($name in '0.txt','1.txt','2\inner.txt'){[IO.File]::WriteAllText((Join-Path $swap $name),'fixture')}
    $target=Join-Path $parent 'swap-target'
    Open-Folder $target
    [IO.File]::WriteAllText((Join-Path $target 'keep.txt'),'canary')
    $outcome=Plant (Join-Path $failing 'backend\planted.txt')
    $group=Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'Performance Vertex Utility'
    $entry='HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1'
    $had=(Test-Path -LiteralPath $group) -and (Test-Path -LiteralPath $entry)
    $log=Join-Path $work 'failing-uninstall.log'
    $armed=[SwapDuringDelete]::Arm((Join-Path $swap '1.txt'),(Join-Path $swap '0.txt'),(Join-Path $swap '2'),(Join-Path $parent 'swap-aside'),$target)
    try {
        Uninstall $failing $log
        $swapped=$armed.Finish()
        $text=Read-Log $log
        Check ($armed.Token -eq 'Administrators deny-only, 0 privileges, integrity S-1-16-8192') 'That uninstall deletes with a token that has no administrator group, no privileges and medium integrity' $armed.Token
        Check ($outcome -eq 'created' -and $text -like ('*Uninstall ran nothing from '+$failing+' because it is not protected*the scheduled tasks, shortcuts and uninstall entry were removed*') -and $text -notlike '*Game session cleanup*' -and $text -notlike '*Governor removal*') 'Uninstall from a folder a standard user changed runs nothing from it and says why' (($text -split "`n"|Where-Object {$_ -like '*nstall ran*' -or $_ -like '*cleanup*' -or $_ -like '*Governor*'}) -join ' ')
        $left=@(Get-ChildItem -LiteralPath $failing -Recurse -Force -ErrorAction SilentlyContinue|Where-Object {-not $text.Contains($_.FullName+' in place')}|ForEach-Object FullName)
        Check ((Test-Path -LiteralPath (Join-Path $keep 'canary.txt')) -and $text.Contains((Join-Path $keep 'canary.txt')+' in place') -and -not (Test-Path -LiteralPath (Join-Path $failing 'backend\planted.txt')) -and $left.Count -eq 0) 'That uninstall deletes the folder it ran nothing from without administrator rights and logs the admin-only file it keeps' (($left -join '; ')+' | '+(($text -split "`n"|Where-Object {$_ -like '*in place*' -or $_ -like '*administrator rights*' -or $_ -like '*Kept *'}) -join ' '))
        Check ((Test-Path -LiteralPath (Join-Path $canary 'keep.txt')) -and -not (Test-Path -LiteralPath $link)) 'That uninstall removes a link in the folder and deletes nothing behind it'
        Check ($swapped -eq 'swapped during the delete' -and (Test-Path -LiteralPath (Join-Path $target 'keep.txt')) -and -not (Test-Path -LiteralPath (Join-Path $swap '2'))) 'A folder swapped for a link while that uninstall deletes is removed as a link and nothing behind it is deleted' $swapped
        Check ($had -and -not (Test-Path -LiteralPath $group) -and -not (Test-Path -LiteralPath $entry) -and -not (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue)) 'That uninstall removes the scheduled tasks, shortcuts and uninstall entry' ([string]$had)
        $left=@(Left $families)
        Check ($left.Count -eq 1 -and $left[0] -like 'Other Vendor Updater *') 'That uninstall removes every task of the app under its current and earlier names and keeps the task of another program' ($left -join ', ')
    } finally {[void]$armed.Finish();if(Test-Path -LiteralPath $link){[IO.Directory]::Delete($link)}}
    $chain=Join-Path $parent 'linked'
    $linked=Join-Path $chain 'app'
    $run=Install $govSetup $linked 'linked-install'
    if($run.exit -ne 0){throw ('The install for the linked uninstall failed: '+$run.exit)}
    $real=Join-Path $parent 'linked-real'
    Rename-Item -LiteralPath $chain -NewName 'linked-real'
    Grant (Join-Path $real 'app') 'S-1-5-32-545' 'Modify' 'Allow' 'ContainerInherit, ObjectInherit'
    New-Item -ItemType Junction -Path $chain -Target $real|Out-Null
    $before=Snapshot (Join-Path $real 'app')
    $log=Join-Path $work 'linked-uninstall.log'
    try {
        Uninstall $linked $log
        $text=Read-Log $log
        Check ($text -like ('*Kept '+$linked+', because '+$chain+' is a link or resolves to another path*') -and (Snapshot (Join-Path $real 'app')) -ceq $before) 'Uninstall from a folder behind a junction to a folder standard users can change deletes nothing behind the junction and says why' (($text -split "`n"|Where-Object {$_ -like '*Kept*' -or $_ -like '*nstall ran*' -or $_ -like '*in place*'}) -join ' ')
    } finally {[IO.Directory]::Delete($chain)}
    $whole=Join-Path $parent 'whole'
    $run=Install $govSetup $whole 'whole-install'
    if($run.exit -ne 0){throw ('The install for the full uninstall failed: '+$run.exit)}
    $governor=Start-Worker $whole
    $listed=Test-Path -LiteralPath $entry
    $log=Join-Path $work 'whole-uninstall.log'
    Start-Process -FilePath (Join-Path $whole 'unins000.exe') -ArgumentList ('/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG="'+$log+'"')
    $deadline=[DateTime]::UtcNow.AddMinutes(5)
    while((Read-Log $log) -notmatch 'Game session cleanup finished|Uninstall ran nothing' -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 50}
    $second=foreach($access in 'ReadWrite','Read'){try {([IO.File]::Open((Join-Path $whole 'unins000.dat'),'Open',$access,'ReadWrite, Delete')).Dispose();$access+': opened'} catch {$access+': '+$_.Exception.InnerException.Message+' ('+('{0:X8}' -f $_.Exception.InnerException.HResult)+')'}}
    while((Test-Path -LiteralPath $whole) -and (Read-Log $log) -notlike '*Uninstall ran nothing*' -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 500}
    $text=Read-Log $log
    Check ($second[0] -like 'ReadWrite:*(80070020)') 'While the uninstaller runs, no other program can open its log for writing' ($second -join '; ')
    Check ($text -like '*Governor removal finished with exit code 0*' -and -not (Get-ScheduledTask -TaskName $governor.task -ErrorAction SilentlyContinue) -and -not @(Worker-Of $whole).Count) 'Uninstall of a clean install removes the governor and its task' (($text -split "`n"|Where-Object {$_ -like '*nstall ran*' -or $_ -like '*overnor*'}) -join ' ')
    Check ($listed -and -not (Test-Path -LiteralPath $entry) -and -not (Test-Path -LiteralPath $whole)) 'Uninstall of a clean install removes its uninstall entry and the install folder' ([string]$listed+' '+(Snapshot $whole))
    $busy=Join-Path $parent 'busy'
    $run=Install $newSetup $busy 'busy-install'
    if($run.exit -ne 0){throw ('The install for the busy uninstall failed: '+$run.exit)}
    $log=Join-Path $work 'busy-uninstall.log'
    $stream=[IO.File]::Open((Join-Path $busy 'payload.txt'),'Open','ReadWrite','ReadWrite')
    try {Uninstall $busy $log} finally {$stream.Dispose()}
    $text=Read-Log $log
    Check ($text -like ('*Uninstall ran nothing from '+$busy+' because it is not protected ('+$busy+' or a file in it is open for writing by another program)*') -and (Test-Path -LiteralPath (Join-Path $busy 'payload.txt'))) 'Uninstall refuses while another program holds a file in the folder open for writing' (($text -split "`n"|Where-Object {$_ -like '*nstall ran*' -or $_ -like '*overnor*'}) -join ' ')
    }

    Section 'scheduler' {
    $scheduler=New-Scheduler
    $failing=Stage $Source '0.10.5' -Scheduler $scheduler
    $group=Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'Performance Vertex Utility'
    $entry='HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1'
    foreach($case in @(@('list','/Query','cannot list the tasks'),@('delete','/Delete /TN "\Roo Industries Protected Session ','cannot delete one task'))){
        $app=Join-Path $parent ('scheduler-'+$case[0])
        $run=Install $failing $app ('scheduler-'+$case[0]+'-install')
        if($run.exit -ne 0){throw ('The install for the scheduler failure failed: '+$run.exit)}
        $families=Register-Families $app
        Grant (Join-Path $app 'backend') 'S-1-5-32-545' 'Modify' 'Allow' 'ContainerInherit, ObjectInherit'
        $had=(Test-Path -LiteralPath $group) -and (Test-Path -LiteralPath $entry)
        $log=Join-Path $work ('scheduler-'+$case[0]+'.log')
        [IO.File]::WriteAllText($scheduler+'.fail',$case[1])
        try {Uninstall $app $log} finally {Remove-Item -LiteralPath ($scheduler+'.fail')}
        $text=Read-Log $log
        $left=@(Left $families)
        $kept=if($case[0] -eq 'list'){$families}else{@($families|Where-Object {$_ -like 'Roo Industries Protected Session *' -or $_ -like 'Other Vendor Updater *'})}
        $named=if($case[0] -eq 'list'){'any scheduled task of the app, because Task Scheduler could not list them (exit 1)'}else{'the scheduled task '+@($kept|Where-Object {$_ -like 'Roo Industries Protected Session *'})[0]+' (exit 1)'}
        Check ($text -like ('*The folder stays as it is; these could not be removed: '+$named+'. Everything else of the app outside the folder was removed.*') -and $text -notlike '*uninstall entry were removed*' -and $had -and -not (Test-Path -LiteralPath $group) -and -not (Test-Path -LiteralPath $entry) -and (Test-Path -LiteralPath (Join-Path $app 'unins000.exe')) -and (@($left|Sort-Object) -join '|') -ceq (@($kept|Sort-Object) -join '|')) ('A refused uninstall where Task Scheduler '+$case[2]+' names what was left and removes everything else') (($left -join ', ')+' '+(($text -split "`n"|Where-Object {$_ -like '*nstall ran*' -or $_ -like '*task*'}) -join ' '))
        foreach($name in $left){Unregister-ScheduledTask -TaskName $name -Confirm:$false}
    }
    $governed=Stage $Source '0.10.7' -Governor -Scheduler $scheduler
    $refused=Join-Path $parent 'scheduler-recovery'
    Open-Folder $refused
    $run=Install $oldSetup $refused 'scheduler-recovery-older'
    if($run.exit -ne 0){throw ('The earlier version did not install: '+$run.exit)}
    $task=Register-Governor $refused
    [void](Plant (Join-Path $refused 'backend\planted.ps1'))
    New-Item -ItemType Directory -Force -Path $default|Out-Null
    $blocker=Join-Path $default 'blocker.txt'
    [IO.File]::WriteAllText($blocker,'fixture')
    & icacls.exe $blocker /setowner $user|Out-Null
    [IO.File]::WriteAllText($scheduler+'.fail','/Query')
    try {$run=Install $governed $refused 'scheduler-recovery-upgrade'} finally {Remove-Item -LiteralPath ($scheduler+'.fail');Remove-Item -LiteralPath $default -Recurse -Force}
    & $recover
    Check ($run.exit -ne 0 -and $run.log -like '*Setup removed its Governor recovery task*' -and -not (Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue) -and (Get-ScheduledTask -TaskName $task).State -eq 'Disabled') 'A refused upgrade removes the recovery task even when Task Scheduler cannot list the tasks' ([string]$run.exit+' '+(Get-ScheduledTask -TaskName $task).State+' '+(Governor-Lines $run))
    Unregister-ScheduledTask -TaskName $task -Confirm:$false
    Uninstall $refused
    }

    Section 'exfat' {
    $script:vhd=Join-Path $work 'exfat.vhdx'
    $letter=@(68..90|ForEach-Object {[string][char]$_+':'}|Where-Object {-not (Test-Path -LiteralPath ($_+'\'))})[-1]
    $commands=Join-Path $work 'exfat.txt'
    [IO.File]::WriteAllText($commands,('create vdisk file="'+$script:vhd+'" maximum=512 type=expandable'+"`r`nselect vdisk file=`""+$script:vhd+"`"`r`nattach vdisk`r`nconvert mbr`r`ncreate partition primary`r`nformat fs=exfat quick label=ROOX`r`nassign letter="+$letter[0]+"`r`n"))
    $text=& diskpart.exe /s $commands|Out-String
    if(-not (Test-Path -LiteralPath ($letter+'\'))){throw ('The exFAT drive was not made: '+$text)}
    $run=Install $newSetup ($letter+'\RooIndustries') 'exfat'
    Check ($run.exit -ne 0 -and $run.log -like ('*Setup will not use the install folder '+$letter+'\RooIndustries because it is not protected ('+$letter+'\ is a network drive or a drive that cannot hold permissions, such as FAT32 or exFAT)*')) 'Setup refuses an exFAT drive with a clear reason' $run.exit
    Test-Move ($letter+'\RooIndustries') ($letter+'\RooIndustries') 'on an exFAT drive' 'silent' ($letter+'\ is a network drive or a drive that cannot hold permissions') -Deletable
    }

    Section 'move' {
    $owned=Join-Path $parent 'owned-silent'
    New-RooIndustriesProtectedFolder $owned
    & icacls.exe $owned /setowner $user|Out-Null
    Test-Move (Join-Path $owned 'app') (Join-Path $parent 'elsewhere-silent') 'behind a parent a standard user owns' 'silent' ($owned+' is owned by ')
    $real=Join-Path $parent 'real-move'
    Open-Folder $real
    $chain=Join-Path $parent 'chain-move'
    New-Item -ItemType Junction -Path $chain -Target $real|Out-Null
    Test-Move (Join-Path $chain 'app') (Join-Path $chain 'app') 'behind a junction to a folder standard users can change' 'updater' ($chain+' is a link') -Kept ($chain+' is a link or resolves to another path')
    $owned=Join-Path $parent 'owned-wizard'
    New-RooIndustriesProtectedFolder $owned
    & icacls.exe $owned /setowner $user|Out-Null
    Test-Move (Join-Path $owned 'app') (Join-Path $parent 'elsewhere-wizard') 'behind a parent a standard user owns' 'wizard' ($owned+' is owned by ')
    Test-Cleanup 'silent'
    Test-Cleanup 'updater'
    }

    Section 'clm' {
    $oldGovernor=Stage $older '0.9.1' -Governor
    foreach($name in 'clm-main','clm-head','clm-gone','clm-refused'){New-RooIndustriesProtectedFolder (Join-Path $parent $name)}
    $lockdown=[Environment]::GetEnvironmentVariable('__PSLockdownPolicy','Machine')
    [Environment]::SetEnvironmentVariable('__PSLockdownPolicy','4','Machine')
    try {
        $mode=& powershell.exe -NoProfile -NonInteractive -Command '$ExecutionContext.SessionState.LanguageMode'|Out-String
        $before=Install $oldGovernor (Join-Path $parent 'clm-main\app') 'clm-main'
        $after=Install $govSetup (Join-Path $parent 'clm-head\app') 'clm-head'
        $gone=Join-Path $parent 'clm-gone\app'
        $removal=Install $govSetup $gone 'clm-gone'
        Uninstall $gone (Join-Path $work 'clm-gone-uninstall.log')
        $removed=Read-Log (Join-Path $work 'clm-gone-uninstall.log')
        $refused=Join-Path $parent 'clm-refused\app'
        $refusedInstall=Install $govSetup $refused 'clm-refused'
        $families=Register-Families $refused
        Grant (Join-Path $refused 'backend') 'S-1-5-32-545' 'Modify' 'Allow' 'ContainerInherit, ObjectInherit'
        Uninstall $refused (Join-Path $work 'clm-refused-uninstall.log')
        $refusedLog=Read-Log (Join-Path $work 'clm-refused-uninstall.log')
        $app=Join-Path $parent 'clm-head\app'
        $state=Join-Path $app 'setup\governor-suspended.json'
        New-Item -ItemType Directory -Force -Path (Split-Path $state -Parent)|Out-Null
        $governor={& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $app 'backend\scripts\Invoke-GovernorSetup.ps1') -Action Suspend -AppRoot $app -StatePath $state 2>&1|Out-String}
        $ErrorActionPreference='Continue'
        $protected=& $governor;$protectedExit=$LASTEXITCODE
        $written=Test-Path -LiteralPath $state
        Remove-Item -LiteralPath $state -ErrorAction SilentlyContinue
        Grant (Join-Path $app 'backend') 'S-1-5-32-545' 'Modify' 'Allow' 'ContainerInherit, ObjectInherit'
        $outcome=Plant (Join-Path $app 'backend\planted.txt')
        $changed=& $governor;$changedExit=$LASTEXITCODE
    } finally {[Environment]::SetEnvironmentVariable('__PSLockdownPolicy',$lockdown,'Machine')}
    Check ($protectedExit -eq 0 -and $written) 'In Constrained Language the installed governor setup uses the state folder of a protected install' $protected
    Check ($outcome -eq 'created' -and $changedExit -ne 0 -and ($changed -replace '\s') -like ('*becauseitsinstallfolderisnotprotected('+$app+'\backend*') -and -not (Test-Path -LiteralPath $state)) 'In Constrained Language the installed governor setup refuses an install a standard user changed and names the reason' $changed
    Check ($removal.exit -eq 0 -and $removed -like '*Governor removal finished with exit code 0*') 'In Constrained Language uninstall removes the governor' (($removed -split "`n"|Where-Object {$_ -like '*nstall ran*' -or $_ -like '*overnor*'}) -join ' ')
    $left=@(Left $families)
    Check ($refusedInstall.exit -eq 0 -and $refusedLog -like ('*Uninstall ran nothing from '+$refused+' because it is not protected*') -and $left.Count -eq 1 -and $left[0] -like 'Other Vendor Updater *') 'In Constrained Language a refused uninstall removes every task of the app and keeps the task of another program' ([string]$refusedInstall.exit+' '+($left -join ', ')+' '+(($refusedLog -split "`n"|Where-Object {$_ -like '*nstall ran*' -or $_ -like '*task*'}) -join ' '))
    $reason={param($run)(($run.log -split "`n"|Where-Object {$_ -like '*not protected*' -or $_ -like '*could not*' -or $_ -like '*Constrained*' -or $_ -like '*Task Scheduler only*'}) -join ' ')}
    Write-Output ('Constrained Language ('+$mode.Trim()+'): main setup exit '+$before.exit+' '+(& $reason $before)+'; head setup exit '+$after.exit+' '+(& $reason $after))
    Check ($mode -like 'ConstrainedLanguage*' -and $after.exit -eq 0 -and [IO.File]::ReadAllText((Join-Path $parent 'clm-head\app\payload.txt')) -eq '0.10.1') 'Setup installs while Windows forces Constrained Language' $after.exit
    Uninstall $app
    $owned=Join-Path $parent 'owned-clm'
    New-RooIndustriesProtectedFolder $owned
    & icacls.exe $owned /setowner $user|Out-Null
    Test-Move (Join-Path $owned 'app') (Join-Path $parent 'elsewhere-clm') 'behind a parent a standard user owns' 'clm' ($owned+' is owned by ')
    }

    Section 'cutover' {
    $rules=Join-Path $work 'forced-failures.txt'
    $forcedSetup=Stage $Source '0.10.10' -Governor -MarkerKey $fixtureKey -Inject $forced.Replace('RULES',$rules)
    if(-not $script:loadedProfile){$script:loadedProfile=[StandardUserPlant]::LoadProfile($user,$password)}
    $other=$script:other=(Get-LocalUser -Name $user).SID.Value
    $local=Join-Path (Get-ItemProperty -LiteralPath ('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\'+$other)).ProfileImagePath 'AppData\Local'
    $movedFrom={(Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite' -ErrorAction SilentlyContinue).MovedFrom}
    $shown={param($Name)$now=Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue;$Name+': '+$now.State+' '+@($now.Actions)[0].Arguments}
    $at={param($Name,$Root,[bool]$Enabled)$now=Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue;$line=[string]@($now.Actions)[0].Arguments;$now -and ($now.State -ne 'Disabled') -eq $Enabled -and $line -like ('*"'+$Root+'\backend\scripts\*') -and $line -notlike ('*'+$(if($Root -ieq $default){$old}else{$default})+'\*')}
    foreach($case in @(@{name='listing';clm=$true;rules=@('schtasks /Query /FO CSV /NH @ *Test-OldTasksLeft*');what='Task Scheduler cannot list the tasks after replacing them'},@{name='register';clm=$true;rules=@('schtasks /Create /TN \Roo Industries Protected Session * @ *','schtasks /Change /TN * /ENABLE @ *');what='Task Scheduler cannot register one task again'},@{name='replace';clm=$false;rules=@('Set-ScheduledTask *Roo Industries Protected Session* @ *','Enable-ScheduledTask *Saved Launch Settings* @ *','Enable-ScheduledTask *Protected Session* @ *');what='Windows cannot replace one task'},@{name='receipt';clm=$false;rules=@();what='the timer startup receipt cannot be written'})){
        $old=Join-Path $parent ('cutover-'+$case.name)
        Open-Folder $old
        $run=Install $oldSetup $old ('cutover-'+$case.name+'-older')
        if($run.exit -ne 0){throw ('The earlier version did not install: '+$run.exit)}
        $governor=Register-OldGovernor $old
        $apps=Register-OldAppTasks $old ('cut'+$case.name)
        $timer=if($case.name -eq 'receipt'){Register-Timer $old $other (Join-Path $local 'RooIndustriesOptimizationSuite')}
        [void](Plant (Join-Path $old 'backend\planted.ps1'))
        [IO.File]::WriteAllLines($rules,[string[]]$case.rules)
        $lockdown=[Environment]::GetEnvironmentVariable('__PSLockdownPolicy','Machine')
        if($case.clm){[Environment]::SetEnvironmentVariable('__PSLockdownPolicy','4','Machine')}
        try {
            $lock=if($timer){[IO.File]::Open($timer.receipt,'Open','Read','Read')}
            try {$run=Install $forcedSetup $old ('cutover-'+$case.name)}
            finally {if($lock){$lock.Dispose()};Remove-Item -LiteralPath $rules -ErrorAction SilentlyContinue}
            $tasks=(@($governor,$apps.saved,$apps.protected)|ForEach-Object {& $shown $_}) -join '; '
            $why=@{listing='*Setup could not check the tasks that start programs from '+$old+', so the move is not finished*';register='*Task '+$apps.protected+' still starts a program from '+$old+'*';replace='*Task '+$apps.protected+' still starts a program from '+$old+'*';receipt='*Timer startup refresh failed*'}[$case.name]
            Check ($run.exit -eq 0 -and $run.log -like '*Setup did not finish the move*' -and $run.log -like $why -and (& $movedFrom) -ieq $old) ('When '+$case.what+' during a move, the move stays unfinished and names why') ([string]$run.exit+' '+(& $movedFrom)+' '+(($run.log -split "`n"|Where-Object {$_ -match 'task|overnor|move|esum|uspend|Language'}) -join ' | '))
            if($case.name -in 'register','replace'){Check ((& $at $apps.protected $old $false) -and (& $at $apps.saved $default $true)) ('When '+$case.what+' during a move, that task stays disabled at the old folder and every task already replaced is enabled at the new folder') $tasks}
            if($timer){Check ([IO.File]::ReadAllText($timer.startup) -like ('*'+$default+'\backend\bin\optimizer\*') -and (Get-Content -LiteralPath $timer.receipt -Raw|ConvertFrom-Json).scriptHash -ne (Get-FileHash -LiteralPath $timer.startup).Hash) 'When the timer startup receipt cannot be written during a move, the new script is in place and the receipt still names the old one' ([IO.File]::ReadAllText($timer.startup))}
            $retry=Install $forcedSetup $default ('cutover-'+$case.name+'-retry')
        } finally {if($case.clm){[Environment]::SetEnvironmentVariable('__PSLockdownPolicy',$lockdown,'Machine')}}
        $tasks=(@($governor,$apps.saved,$apps.protected)|ForEach-Object {& $shown $_}) -join '; '
        $finished=$retry.exit -eq 0 -and $retry.log -like ('*Setup replaces the tasks that still start programs from '+$old+'*') -and $retry.log -notlike '*Setup did not finish the move*' -and $null -eq (& $movedFrom) -and (& $at $apps.protected $default $true) -and (& $at $apps.saved $default $true)
        if($timer){$finished=$finished -and $retry.log -like ('*Timer startup: refreshed: timer startup '+$timer.name+'*') -and (Get-Content -LiteralPath $timer.receipt -Raw|ConvertFrom-Json).scriptHash -eq (Get-FileHash -LiteralPath $timer.startup).Hash -and [IO.File]::ReadAllText($timer.startup) -like ('*'+$default+'\backend\bin\optimizer\*')}
        Check $finished ('After '+$case.what+' during a move, the next run replaces what was left and finishes the move') ([string]$retry.exit+' '+(& $movedFrom)+' '+$tasks+' '+(Governor-Lines $retry))
        Uninstall $default
        foreach($name in @($governor,$apps.saved,$apps.protected,$timer.name|Where-Object {$_})){if(Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue){Unregister-ScheduledTask -TaskName $name -Confirm:$false}}
    }
    }

    Section 'running' {
    $running=Join-Path $parent 'running'
    $run=Install $govSetup $running 'running-install'
    if($run.exit -ne 0){throw ('The install for the running case failed: '+$run.exit)}
    $governor=Start-Worker $running
    $app=Start-Process -FilePath (Join-Path $running 'app\RooIndustries.OptimizationSuite.App.exe') -ArgumentList '--hold' -PassThru
    $script:held+=$app
    Start-Sleep -Seconds 2
    Check ($governor.process.Count -eq 1 -and -not $app.HasExited) 'Before the upgrade the governor worker runs from its task and the app is open' ([string]$governor.process.Count)
    $old=[int]@($governor.process)[0].ProcessId
    foreach($stale in 'backend\scripts\Stale.ps1','backend\bin\optimizer\Stale.dll'){[IO.File]::WriteAllText((Join-Path $running $stale),'stale')}
    $run=Install $govSetup $running 'running-upgrade'
    $now=@(Wait-Worker $running $old)
    Check ($run.exit -eq 0 -and $run.log -like '*Suspended 1 governor tasks*' -and [IO.File]::ReadAllText((Join-Path $running 'payload.txt')) -eq '0.10.1') 'An upgrade while the app is open and the governor is set up ends installed' ([string]$run.exit+' '+(Governor-Lines $run))
    Check (-not (Get-Process -Id $old -ErrorAction SilentlyContinue) -and $now.Count -eq 1) 'After the upgrade the old governor process is gone and the worker runs from the new files' ([string]$now.Count)
    $changed=@(foreach($folder in 'backend\scripts','backend\bin\optimizer'){if((Snapshot (Join-Path $running $folder)) -cne (Snapshot (Join-Path $work ('stage-0.10.1\'+$folder)))){$folder}})
    Check ($changed.Count -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $running 'previous-version'))) 'An upgrade leaves exactly the new files in the program folders and no older ones' (($changed -join ', ')+' '+(($run.log -split "`n"|Where-Object {$_ -like '*aside*'}) -join ' '))
    }

    Section 'recheck' {
    $flipSetup=Stage $Source '0.10.4' -HostFrom $flipHost
    $recheck=Join-Path $parent 'recheck'
    $run=Install $newSetup $recheck 'recheck-install'
    if($run.exit -ne 0){throw ('The install for the second check case failed: '+$run.exit)}
    $script:held+=Start-Process -FilePath (Join-Path $recheck 'app\RooIndustries.OptimizationSuite.App.exe') -ArgumentList '--hold' -WindowStyle Hidden -PassThru
    Start-Sleep -Seconds 2
    $before=Ran $appMarker
    $run=Install $flipSetup $recheck 'recheck-upgrade'
    Check ($run.exit -ne 0 -and $run.log -like '*because it is not protected (*changed after its first check)*' -and $run.log -like '*Closed the app running without a window*' -and $run.log -notlike '*Governor Resume*' -and $run.log -notlike '*Started the app again*' -and (Ran $appMarker) -ceq $before) 'A second folder check that refuses after the first passed resumes nothing and starts nothing' ([string]$run.exit+' '+(($run.log -split "`n"|Where-Object {$_ -like '*protected*' -or $_ -like '*app*' -or $_ -like '*Governor*'}) -join ' '))
    }

    Section 'rollback' {
    $markerKey=New-MarkerKey
    $markedSetup=Stage $Source '0.10.6' -Governor -MarkerKey $markerKey
    $trusted=Join-Path $parent 'trusted'
    $run=Install $govSetup $trusted 'trusted-install'
    if($run.exit -ne 0){throw ('The install for the trusted rollback failed: '+$run.exit)}
    $governor=Start-Worker $trusted
    $old=[int]@($governor.process)[0].ProcessId
    $otherSid=(Get-LocalUser -Name $user).SID.Value
    $otherRoot=Join-Path $parent 'other-rules'
    New-RooIndustriesProtectedFolder $otherRoot
    $marker=Get-RooIndustriesDataRootMarkerName $otherRoot
    New-ItemProperty -LiteralPath ('HKLM:\'+$markerKey) -Name $marker -Value $otherSid -PropertyType String|Out-Null
    $other=Register-Governor $trusted $otherSid $otherRoot
    Remove-Item -LiteralPath (Join-Path $trusted 'backend\scripts\Invoke-ProcessPolicyWorker.ps1')
    Remove-Item -LiteralPath (Join-Path $trusted 'payload.txt');New-Item -ItemType Directory -Path (Join-Path $trusted 'payload.txt')|Out-Null
    $program={(Snapshot (Join-Path $trusted 'backend\scripts'))+(Snapshot (Join-Path $trusted 'backend\bin\optimizer'))}
    $kept=& $program
    $run=Install $markedSetup $trusted 'trusted-rollback'
    $now=@(Wait-Worker $trusted $old)
    Check ($run.exit -ne 0 -and $run.log -like '*Governor Resume finished with exit code 0*' -and (Get-ScheduledTask -TaskName $governor.task).State -ne 'Disabled' -and $now.Count -eq 1 -and (& $program) -ceq $kept -and @((Get-ScheduledTask -TaskName $governor.task).Actions)[0].Arguments -like ('*"'+$trusted+'\backend\scripts\Start-RooIndustriesHelper.cmd"*')) 'A failed upgrade of a protected install starts the governor again through the worker setup brought' ([string]$run.exit+' '+(Get-ScheduledTask -TaskName $governor.task).State+' '+$now.Count+' '+(Governor-Lines $run))
    $launcher=Join-Path $trusted 'backend\scripts\Start-RooIndustriesHelper.cmd'
    $action=[string]@((Get-ScheduledTask -TaskName $other).Actions)[0].Arguments
    Check ($run.log -like ('*Registered the governor of Windows user '+$otherSid+' again*') -and $action -like ('*"'+$launcher+'"*') -and (Test-Path -LiteralPath $launcher -PathType Leaf)) 'A failed upgrade of a protected install registers the governor of another Windows user again through the installed launcher' ($action+' '+(Governor-Lines $run))
    Check ($null -eq (Get-Item -LiteralPath $shared -ErrorAction SilentlyContinue|ForEach-Object {$_.GetValue($marker)})) 'The rollback case keeps the marker of the other Windows user in its own fixture key and leaves the shared marker key alone'
    Unregister-ScheduledTask -TaskName $other -Confirm:$false
    Unregister-ScheduledTask -TaskName $governor.task -Confirm:$false
    foreach($worker in $now){Stop-Process -Id $worker.ProcessId -Force -ErrorAction SilentlyContinue}
    $untrusted=Join-Path $parent 'untrusted'
    Open-Folder $untrusted
    $run=Install $oldSetup $untrusted 'untrusted-older'
    if($run.exit -ne 0){throw ('The earlier version did not install: '+$run.exit)}
    $task=Register-Governor $untrusted
    Remove-Item -LiteralPath (Join-Path $untrusted 'payload.txt');New-Item -ItemType Directory -Path (Join-Path $untrusted 'payload.txt')|Out-Null
    $run=Install $govSetup $untrusted 'untrusted-rollback'
    & $recover
    Check ($run.exit -ne 0 -and $run.log -like ('*The Governor stays suspended because '+$untrusted+' did not pass the folder check with nothing changed by others*') -and $run.log -notlike '*Governor Resume*' -and -not (Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue) -and (Get-ScheduledTask -TaskName $task).State -eq 'Disabled') 'A failed upgrade of a folder others could change removes the recovery task, keeps its governor suspended and says why' ([string]$run.exit+' '+(Get-ScheduledTask -TaskName $task).State)
    Unregister-ScheduledTask -TaskName $task -Confirm:$false
    $refused=Join-Path $parent 'refused'
    Open-Folder $refused
    $run=Install $oldSetup $refused 'refused-older'
    if($run.exit -ne 0){throw ('The earlier version did not install: '+$run.exit)}
    $task=Register-OldGovernor $refused
    [void](Plant (Join-Path $refused 'backend\planted.ps1'))
    New-Item -ItemType Directory -Force -Path $default|Out-Null
    $blocker=Join-Path $default 'blocker.txt'
    [IO.File]::WriteAllText($blocker,'fixture')
    & icacls.exe $blocker /setowner $user|Out-Null
    $run=Install $moveSetup $refused 'refused-upgrade'
    & $recover
    Check ($run.exit -ne 0 -and $run.log -like ('*Setup will not use the install folder '+$default+' because it is not protected ('+$blocker+' is owned by *') -and $run.log -like ('*The Governor stays suspended because '+$refused+' is not protected and the move to '+$default+' did not finish*')) 'A move refused at a protected default with a file a standard user owns names the reason and keeps the old governor suspended' ([string]$run.exit+' '+(($run.log -split "`n"|Where-Object {$_ -like '*not protected*' -or $_ -like '*stays suspended*'}) -join ' '))
    Check ($run.exit -ne 0 -and $run.log -like '*Suspended 1 governor tasks*' -and $run.log -like '*Setup removed its Governor recovery task*' -and -not (Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue) -and (Get-ScheduledTask -TaskName $task).State -eq 'Disabled') 'A refused upgrade removes the recovery task and keeps the old governor off after setup exits' ([string]$run.exit+' '+(Get-ScheduledTask -TaskName $task).State+' '+(Governor-Lines $run))
    Remove-Item -LiteralPath $default -Recurse -Force
    $lock=[IO.File]::Open((Join-Path (Rules-Of $refused) 'worker-request.json'),'Open','ReadWrite','None')
    try {$run=Install $moveSetup $refused 'refused-retry'} finally {$lock.Dispose()}
    Check ($run.exit -eq 0 -and $run.log -like ('*Setup moves the install from '+$refused+' to '+$default+'*') -and (Test-Path -LiteralPath (Join-Path $default 'payload.txt') -PathType Leaf) -and [IO.File]::ReadAllText((Join-Path $default 'payload.txt')) -eq '0.10.9') 'Retrying the move after the default was cleared ends installed under the protected default' ([string]$run.exit)
    $now=Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    Check ($run.log -like '*Setup did not finish the move*' -and $run.log -like ('*Task '+$task+' still starts a program from '+$refused+'*') -and $now.State -eq 'Disabled' -and @($now.Actions)[0].Arguments -like ('*'+$refused+'\*') -and @(Worker-Of $default).Count -eq 0 -and (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite' -ErrorAction SilentlyContinue).MovedFrom -ieq $refused) 'A move whose task replacement fails partway leaves the old task disabled at the old folder and does not finish' (Governor-Lines $run)
    Check (-not (Test-Path -LiteralPath (Join-Path $refused 'unins000.exe')) -and (Test-Path -LiteralPath (Join-Path $refused 'backend\planted.ps1')) -and $run.log -notlike ('*Deleted '+$refused+'*') -and $run.log -notlike ('*Left '+$refused+'*')) 'A move that did not finish deletes nothing from the old folder apart from the old uninstaller' (($run.log -split "`n"|Where-Object {$_ -like '*in place*' -or $_ -like '*administrator rights*' -or $_ -like '*Kept *'}) -join ' ')
    $run=Install $moveSetup $default 'refused-replace'
    $now=Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    Check ($run.exit -eq 0 -and $run.log -like ('*Setup replaces the tasks that still start programs from '+$refused+'*') -and $now.State -ne 'Disabled' -and @($now.Actions)[0].Arguments -like ('*"'+$default+'\backend\scripts\*') -and @($now.Actions)[0].Arguments -notlike ('*'+$refused+'\*') -and $null -eq (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite' -ErrorAction SilentlyContinue).MovedFrom) 'A retry after a failed task replacement replaces the old task from the new folder and finishes the move' ([string]$run.exit+' '+(Governor-Lines $run))
    Check (-not (Test-Path -LiteralPath $refused) -and $run.log -like ('*Deleted '+$refused+' without administrator rights*')) 'That retry deletes the folder the install moved from without administrator rights' (($run.log -split "`n"|Where-Object {$_ -like '*in place*' -or $_ -like '*administrator rights*' -or $_ -like '*Kept *'}) -join ' ')
    $started=@(Wait-Worker $default 0)
    $log=Join-Path $work 'refused-uninstall.log'
    Uninstall $default $log
    Check ($started.Count -ge 1 -and @(Worker-Of $default).Count -eq 0) 'Uninstalling the moved install stops the governor it started from the new folder' ('running before: '+$started.Count+'; '+(Governor-Lines ([pscustomobject]@{log=(Read-Log $log)})))
    if(Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue){Unregister-ScheduledTask -TaskName $task -Confirm:$false}
    $leftover=Join-Path $parent 'leftover'
    $run=Install $newSetup $leftover 'leftover-install'
    if($run.exit -ne 0){throw ('The install for the leftover uninstaller failed: '+$run.exit)}
    Grant $leftover 'S-1-5-32-545' 'Modify'
    [void](Plant (Join-Path $leftover 'planted.ps1'))
    $lock=[IO.File]::Open((Join-Path $leftover 'unins000.dat'),'Open','Read','Read')
    try {$run=Install $govSetup $leftover 'leftover-move'} finally {$lock.Dispose()}
    if($run.log -notlike ('*Setup moves the install from '+$leftover+' to '+$default+'*')){throw ('The upgrade did not move the install from '+$leftover+': '+$run.exit)}
    $task=Register-Governor $default
    $moved=(Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite' -ErrorAction SilentlyContinue).MovedFrom
    $group=Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'Performance Vertex Utility'
    $log=Join-Path $work 'leftover-uninstall.log'
    Uninstall $leftover $log
    $entry=Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1' -ErrorAction SilentlyContinue
    Check ($run.log -like ('*Kept the uninstaller in '+$leftover+', because setup could not open *\unins000.dat: *') -and (Read-Log $log) -like ('*Uninstall changed nothing, because it ran from '+$leftover+' and the registered install folder is '+$default+'.*') -and (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $group) -and $entry.UninstallString -like ('"'+$default+'\unins*.exe"*') -and (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite' -ErrorAction SilentlyContinue).MovedFrom -eq $moved -and (Test-Path -LiteralPath (Join-Path $default 'payload.txt'))) 'An uninstaller of this version that setup could not delete from the folder the install moved from changes nothing of the moved install' (Read-Log $log)
    Uninstall $default
    if(Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue){Unregister-ScheduledTask -TaskName $task -Confirm:$false}
    $unfinished=Join-Path $parent 'unfinished'
    Open-Folder $unfinished
    $run=Install $oldSetup $unfinished 'unfinished-older'
    if($run.exit -ne 0){throw ('The earlier version did not install: '+$run.exit)}
    [void](Plant (Join-Path $unfinished 'backend\planted.ps1'))
    $resumeFails=Stage $Source '0.10.8' -ResumeFails
    $ran=Ran $appMarker
    $run=Install $resumeFails $unfinished 'unfinished-move' -Wizard
    Check ($script:wizardItems -eq 1 -and -not @((Ran $appMarker).Substring($ran.Length) -split "`r`n"|Where-Object {$_ -like ('* from '+$default+'\app\')}).Count) 'A wizard upgrade whose move did not finish offers no way to open the app and starts nothing from the new folder' ('items '+$script:wizardItems+'; '+(Ran $appMarker).Substring($ran.Length))
    $moved=(Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite' -ErrorAction SilentlyContinue).MovedFrom
    $payload=Join-Path $default 'payload.txt'
    foreach($case in @{name='cancelled';resumes=0},@{name='failed';resumes=1}){
        Register-ScheduledTask -TaskName $watchdog -TaskPath '\' -Action (New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\cmd.exe') -Argument '/d /c exit 0') -Force|Out-Null
        if($case.name -eq 'cancelled'){Remove-Item -LiteralPath $payload;New-Item -ItemType Directory -Path $payload|Out-Null}
        try {$retry=Install $resumeFails $default ('unfinished-retry-'+$case.name)}
        finally {if($case.name -eq 'cancelled' -and (Test-Path -LiteralPath $payload -PathType Container)){Remove-Item -LiteralPath $payload -Recurse -Force}}
        $resumes=@($retry.log -split "`n"|Where-Object {$_ -like '*Governor Resume finished*'}).Count
        Check ($resumes -eq $case.resumes -and $retry.log -like '*Setup removed its Governor recovery task*' -and $retry.log -like ('*The Governor stays suspended because '+$unfinished+' is not protected*') -and -not (Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue)) ('A '+$case.name+' retry of an unfinished move removes the recovery task and resumes nothing against the rolled-back install') ([string]$retry.exit+' resumes='+$resumes+' '+(Governor-Lines $retry))
    }
    Uninstall $default
    Check ($run.log -like '*Setup did not finish the move*' -and $moved -ieq $unfinished -and $null -eq (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite' -ErrorAction SilentlyContinue).MovedFrom) 'Uninstalling an install whose move did not finish forgets the folder it moved from' ([string]$run.exit+' '+$moved)
    foreach($case in @{name='unfinished';setup=$resumeFails;label='a move that did not finish'},@{name='kept';setup=$govSetup;label='a finished move that kept the old folder'}){
        $earlier=Join-Path $parent ('earlier-'+$case.name)
        if($case.name -eq 'unfinished'){Open-Folder $earlier}
        $run=Install $oldSetup $earlier ('earlier-'+$case.name)
        if($run.exit -ne 0){throw ('The earlier version did not install in '+$earlier+': '+$run.exit)}
        if($case.name -eq 'kept'){Grant $earlier 'S-1-5-32-545' 'Modify'}
        [void](Plant (Join-Path $earlier 'planted.ps1'))
        $run=Install $case.setup $earlier ('earlier-'+$case.name+'-move')
        if($run.log -notlike ('*Setup moves the install from '+$earlier+' to '+$default+'*')){throw ('The upgrade did not move the install from '+$earlier+': '+$run.exit)}
        $task=Register-Governor $default
        $moved=(Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite' -ErrorAction SilentlyContinue).MovedFrom
        $log=Join-Path $work ('earlier-'+$case.name+'-uninstall.log')
        Uninstall $earlier $log
        $entry=Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1' -ErrorAction SilentlyContinue
        Check ((Test-Path -LiteralPath $earlier) -and $moved -eq $(if($case.name -eq 'unfinished'){$earlier}) -and (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite' -ErrorAction SilentlyContinue).MovedFrom -eq $moved -and $entry.UninstallString -like ('"'+$default+'\unins*.exe"*') -and (Test-Path -LiteralPath $group) -and (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath (Join-Path $default 'payload.txt'))) ('The uninstaller an earlier version left in the old folder of '+$case.label+' changes nothing of the moved install') ((Read-Log $log)+' '+(($run.log -split "`n"|Where-Object {$_ -like '*uninstaller*'}) -join ' '))
        Uninstall $default
        if(Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue){Unregister-ScheduledTask -TaskName $task -Confirm:$false}
    }
    foreach($case in @{name='hard';label='A hard link';type='HardLink';reason='has more than one link'},@{name='symbolic';label='A symbolic link';type='SymbolicLink';reason='is not a regular file'},@{name='read-only'}){
        $old=Join-Path $parent ('uninstaller-'+$case.name)
        $run=Install $oldSetup $old ('uninstaller-'+$case.name)
        if($run.exit -ne 0){throw ('The earlier version did not install in '+$old+': '+$run.exit)}
        Grant $old 'S-1-5-32-545' 'Modify'
        [void](Plant (Join-Path $old 'planted.ps1'))
        $data=Join-Path $old 'unins000.dat'
        $program=Join-Path $old 'unins000.exe'
        $target=Join-Path $parent ('uninstaller-'+$case.name+'.dat')
        if($case.type){
            Move-Item -LiteralPath $data -Destination $target
            New-Item -ItemType $case.type -Path $data -Target $target|Out-Null
            $hash=(Get-FileHash -LiteralPath $target).Hash
        } else {foreach($file in $data,$program){[IO.File]::SetAttributes($file,'ReadOnly')}}
        $run=Install $govSetup $old ('uninstaller-'+$case.name+'-move')
        if($run.log -notlike ('*Setup moves the install from '+$old+' to '+$default+'*')){throw ('The upgrade did not move the install from '+$old+': '+$run.exit)}
        $lines=($run.log -split "`n"|Where-Object {$_ -like '*uninstaller*'}) -join ' '
        if($case.type){
            Check ((Get-Item -LiteralPath $data -Force -ErrorAction SilentlyContinue).LinkType -eq $case.type -and (Get-FileHash -LiteralPath $target).Hash -eq $hash -and (Test-Path -LiteralPath $program) -and $run.log -like ('*Kept the uninstaller in '+$old+', because *\unins000.dat '+$case.reason+'.*')) ($case.label+' planted as the old uninstaller''s log is left with its target untouched, the uninstaller beside it too, and setup logs it') $lines
            Remove-Item -LiteralPath $data,$program -Force -ErrorAction SilentlyContinue
        } else {
            Check (-not (Test-Path -LiteralPath $data) -and -not (Test-Path -LiteralPath $program) -and $run.log -like ('*Deleted the uninstaller '+$old+'\unins000.exe*')) 'The move deletes the read-only uninstaller an earlier version left in the old folder' $lines
        }
        Uninstall $default
    }
    $failSetup=Stage $Source '0.10.2' -SuspendFails
    $stopped=Join-Path $parent 'stopped'
    $run=Install $newSetup $stopped 'stopped-install'
    if($run.exit -ne 0){throw ('The install for the suspend failure failed: '+$run.exit)}
    $script:held+=Start-Process -FilePath (Join-Path $stopped 'app\RooIndustries.OptimizationSuite.App.exe') -ArgumentList '--hold' -WindowStyle Hidden -PassThru
    Start-Sleep -Seconds 2
    $before=Ran $appMarker
    $run=Install $failSetup $stopped 'stopped-upgrade'
    Check ($run.exit -ne 0 -and $run.log -like '*Closed the app running without a window*' -and $run.log -notlike '*Started the app again*' -and $run.log -notlike '*Governor Resume*' -and (Ran $appMarker) -ceq $before) 'A setup that fails after protecting the folder does not start the old app again' ([string]$run.exit+' '+(($run.log -split "`n"|Where-Object {$_ -like '*app*' -or $_ -like '*Governor*'}) -join ' '))
    }
} catch {
    $errors.Add($_)
} finally {
    foreach($held in $script:held){try {if(-not $held.HasExited){$held.Kill()}} catch {$errors.Add($_)}}
    foreach($task in @($script:tasks)+'RooIndustriesOptimizationSuite.GovernorSetupWatchdog'){try {if(Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue){Unregister-ScheduledTask -TaskName $task -Confirm:$false}} catch {$errors.Add($_)}}
    foreach($key in $script:keys){try {[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($key,$false)} catch {$errors.Add($_)}}
    foreach($worker in @(Workers ($parent+'\'))){Stop-Process -Id $worker.ProcessId -Force -ErrorAction SilentlyContinue}
    if($script:vhd -and (Test-Path -LiteralPath $script:vhd)){try {[IO.File]::WriteAllText((Join-Path $work 'detach.txt'),('select vdisk file="'+$script:vhd+'"'+"`r`ndetach vdisk`r`n"));& diskpart.exe /s (Join-Path $work 'detach.txt')|Out-Null} catch {$errors.Add($_)}}
    foreach($app in @($default)+@(Get-ChildItem -LiteralPath $parent -Directory -ErrorAction SilentlyContinue|ForEach-Object FullName)){try {Uninstall $app} catch {$errors.Add($_)}}
    if($script:loadedProfile){try {$script:loadedProfile.Dispose()} catch {$errors.Add($_)}}
    if($script:other){try {Get-CimInstance Win32_UserProfile -Filter ("SID='"+$script:other+"'")|Remove-CimInstance} catch {$errors.Add($_)}}
    try {if(Get-LocalUser -Name $user -ErrorAction SilentlyContinue){Remove-LocalUser -Name $user}} catch {$errors.Add($_)}
    foreach($folder in $parent,$parity,$work,$default,(Join-Path $env:LOCALAPPDATA ('roo-industries-rules-'+$id))){try {if(Test-Path -LiteralPath $folder){Remove-Item -LiteralPath $folder -Recurse -Force}} catch {$errors.Add($_)}}
}
if($errors.Count){throw $errors[0]}
Check (-not (Get-LocalUser -Name $user -ErrorAction SilentlyContinue) -and -not ($script:other -and (Get-CimInstance Win32_UserProfile -Filter ("SID='"+$script:other+"'"))) -and -not (Test-Path -LiteralPath $parent) -and -not (Test-Path -LiteralPath $parity) -and -not (Test-Path -LiteralPath $work) -and -not (Test-Path -LiteralPath $default) -and -not @($script:keys|Where-Object {Test-Path -LiteralPath ('HKLM:\'+$_)}).Count) 'The test removes its standard user, its profile, installs, folders and fixture keys'
if($script:Failed -gt 0){throw ($script:Failed.ToString()+' install folder checks failed')}
exit 0
