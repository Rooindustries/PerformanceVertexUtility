$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'BulkUninstall.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-uninstall-apply-package-' + [guid]::NewGuid().ToString('N'))
$outsideRoot = $tempRoot + '-outside'
$markerKey = 'Software\RooIndustriesApplyPackageFixture-' + [guid]::NewGuid().ToString('N')
$dataRoot = Join-Path $tempRoot 'data'
$claimPath = Get-RooIndustriesBulkClaimPath ([pscustomobject]@{appId='fixture:app'}) $tempRoot
$applyScript = Join-Path $PSScriptRoot 'Invoke-UninstallCleanupApplyPackage.ps1'
$restoreScript = Join-Path $PSScriptRoot 'Restore-UninstallCleanupExecution.ps1'
$realRestore = @{ ConfirmApply = $true; AllowRealSystemExecution = $true; UserApproved = $true }
$realRestore += @{ FixtureMarkerKey = $markerKey; AllowDisposableFixtureApply = $true }
function Assert([bool]$Condition, [string]$Message, [string]$Detail = '') {
    if (-not $Condition) { throw ($Message + $(if ($Detail) { ': ' + $Detail })) }
    Write-Host "PASS $Message"
}
function Write-Input($Value, $Path) { $Value | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath $Path -Encoding UTF8 }
function Read-Result($Output) { ($Output -join [Environment]::NewLine) | ConvertFrom-Json }
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
public static class RooIndustriesFixtureProcesses {
    public static string[] Stop(string root, int budget) {
        string folder = LongPath(Path.GetFullPath(root)).TrimEnd('\\') + "\\";
        Stopwatch watch = Stopwatch.StartNew();
        while (true) {
            bool late = watch.ElapsedMilliseconds >= budget;
            bool clean = Pass(root, folder, watch, late ? watch.ElapsedMilliseconds + 10000 : budget);
            if (clean || late) {
                List<string> left;
                bool settled = Verify(root, folder, out left);
                for (int check = 1; late && !settled && check < 5; check++) settled = Verify(root, folder, out left);
                if (settled && left.Count == 0) return new string[0];
                if (late) return left.ToArray();
            }
            else System.Threading.Thread.Sleep(50);
        }
    }
    private static HashSet<string> Names(string root) {
        HashSet<string> names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (!Directory.Exists(root)) return names;
        string[] files = Directory.GetFiles(root, "*.exe", SearchOption.AllDirectories);
        foreach (string file in files) names.Add(Path.GetFileName(file));
        return names;
    }
    private static bool Verify(string root, string folder, out List<string> left) {
        left = new List<string>();
        List<string> changed = new List<string>();
        List<Tuple<string, string, IntPtr>> seen = new List<Tuple<string, string, IntPtr>>();
        List<Tuple<string, string, int>> unseen = new List<Tuple<string, string, int>>();
        try {
            List<Entry> snapshot = Snapshot();
            HashSet<string> names = Names(root);
            int self = Process.GetCurrentProcess().Id;
            foreach (Entry entry in snapshot) {
                if (entry.Id == self) continue;
                string label = entry.Id + " " + entry.Name + ": ";
                bool named = names.Contains(entry.Name);
                IntPtr process = OpenProcess(0x101000, false, entry.Id);
                if (process == IntPtr.Zero) {
                    int error = Marshal.GetLastWin32Error();
                    if (!named) continue;
                    if (error == 87) changed.Add(label + "exited during the final check");
                    else unseen.Add(Tuple.Create(label, "could not be opened: " + Describe(error), entry.Id));
                    continue;
                }
                bool kept = false;
                try {
                    StringBuilder image = new StringBuilder(32768);
                    int size = image.Capacity;
                    string state = "still running";
                    if (!QueryFullProcessImageNameW(process, 0, image, ref size)) {
                        int error = Marshal.GetLastWin32Error();
                        if (!named) continue;
                        state = "its path could not be read: " + Describe(error);
                    }
                    else if (!LongPath(image.ToString()).StartsWith(folder, StringComparison.OrdinalIgnoreCase)) {
                        continue;
                    }
                    seen.Add(Tuple.Create(label, state, process));
                    kept = true;
                }
                finally { if (!kept) CloseHandle(process); }
            }
            HashSet<int> present = new HashSet<int>();
            foreach (Entry entry in Snapshot()) present.Add(entry.Id);
            foreach (Tuple<string, string, int> item in unseen) {
                if (present.Contains(item.Item3)) left.Add(item.Item1 + item.Item2);
                else changed.Add(item.Item1 + "exited during the final check");
            }
            if (seen.Count > 64) throw new InvalidOperationException(Uncheckable);
            if (seen.Count > 0) {
                IntPtr[] handles = new IntPtr[seen.Count];
                for (int i = 0; i < handles.Length; i++) handles[i] = seen[i].Item3;
                uint state = WaitForMultipleObjects((uint)handles.Length, handles, false, 0);
                if (state == 0xFFFFFFFF) throw new Win32Exception(Marshal.GetLastWin32Error(), Uncheckable);
                if (state == 0x102) {
                    foreach (Tuple<string, string, IntPtr> item in seen) left.Add(item.Item1 + item.Item2);
                }
                else changed.Add(seen[(int)state].Item1 + "exited during the final check");
            }
            left.AddRange(changed);
            return changed.Count == 0;
        }
        finally {
            foreach (Tuple<string, string, IntPtr> item in seen) CloseHandle(item.Item3);
        }
    }
    private static bool Pass(string root, string folder, Stopwatch watch, long until) {
        bool clean = true;
        List<IntPtr> held = new List<IntPtr>();
        try {
            List<Entry> snapshot = Snapshot();
            HashSet<string> names = Names(root);
            int self = Process.GetCurrentProcess().Id;
            foreach (Entry entry in snapshot) {
                if (entry.Id == self) continue;
                bool named = names.Contains(entry.Name);
                bool denied = false;
                IntPtr process = OpenProcess(0x101001, false, entry.Id);
                if (process == IntPtr.Zero && Marshal.GetLastWin32Error() != 87) {
                    denied = true;
                    process = OpenProcess(0x101000, false, entry.Id);
                }
                if (process == IntPtr.Zero) {
                    if (named) clean = false;
                    continue;
                }
                bool kept = false;
                try {
                    if (WaitForSingleObject(process, 0) == 0) {
                        if (named) clean = false;
                        continue;
                    }
                    StringBuilder image = new StringBuilder(32768);
                    int size = image.Capacity;
                    if (!QueryFullProcessImageNameW(process, 0, image, ref size)) {
                        if (!named) continue;
                        clean = false;
                        held.Add(process);
                        kept = true;
                        continue;
                    }
                    if (!LongPath(image.ToString()).StartsWith(folder, StringComparison.OrdinalIgnoreCase)) continue;
                    clean = false;
                    if (!denied) TerminateProcess(process, 1);
                    held.Add(process);
                    kept = true;
                }
                finally { if (!kept) CloseHandle(process); }
            }
            foreach (IntPtr process in held) {
                WaitForSingleObject(process, (uint)Math.Max(0, until - watch.ElapsedMilliseconds));
            }
            return clean;
        }
        finally {
            foreach (IntPtr process in held) CloseHandle(process);
        }
    }
    private static string Describe(int error) {
        return new Win32Exception(error).Message;
    }
    private static string LongPath(string path) {
        StringBuilder full = new StringBuilder(32768);
        uint length = GetLongPathNameW(path, full, (uint)full.Capacity);
        return length > 0 && length < full.Capacity ? full.ToString() : path;
    }
    private struct Entry {
        internal int Id;
        internal string Name;
    }
    private const string Unlisted = "Running processes could not be listed.";
    private const string Uncheckable = "The fixture processes could not be checked together.";
    private static List<Entry> Snapshot() {
        IntPtr snapshot = CreateToolhelp32Snapshot(2, 0);
        if (snapshot == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error(), Unlisted);
        try {
            List<Entry> result = new List<Entry>();
            ProcessEntry entry = new ProcessEntry();
            entry.Size = (uint)Marshal.SizeOf(typeof(ProcessEntry));
            if (!Process32FirstW(snapshot, ref entry)) throw new Win32Exception(Marshal.GetLastWin32Error(), Unlisted);
            do result.Add(new Entry { Id = (int)entry.ProcessId, Name = entry.ExeFile });
            while (Process32NextW(snapshot, ref entry));
            int last = Marshal.GetLastWin32Error();
            if (last != 18) throw new Win32Exception(last, Unlisted);
            return result;
        }
        finally { CloseHandle(snapshot); }
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ProcessEntry {
        public uint Size, Usage, ProcessId;
        public IntPtr DefaultHeapId;
        public uint ModuleId, Threads, ParentProcessId;
        public int PriorityClassBase;
        public uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string ExeFile;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint id);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool Process32FirstW(IntPtr snapshot, ref ProcessEntry entry);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool Process32NextW(IntPtr snapshot, ref ProcessEntry entry);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inherit, int id);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, StringBuilder name, ref int size);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetLongPathNameW(string path, StringBuilder full, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForMultipleObjects(uint count, IntPtr[] handles, bool all, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
}
'@
$primaryFailure=$null
function Stop-FixtureProcesses {
    $running=@([RooIndustriesFixtureProcesses]::Stop($tempRoot, 30000))
    if ($running.Count) { throw ('Fixture processes still running: ' + ($running -join '; ')) }
}
function New-Case([string]$Name) {
    $root = Join-Path $tempRoot $Name
    New-Item -ItemType Directory -Path (Join-Path $root 'cache\nested') -Force | Out-Null
    Set-Content (Join-Path $root 'cache\nested\data.txt') 'original cache'
    Set-Content (Join-Path $root 'loose.txt') 'original file'
    $targets = @((Join-Path $root 'cache'), (Join-Path $root 'loose.txt'))
    $official = @{ actionId='apps.previewOfficialUninstall'; status='preview'; commands=@(@{appId='fixture:app'; executable=$null; blocked=$false; protected=$false; reviewRequired=$false}); errors=@() }
    $manifest = @{ appId='fixture:app'; manifestId=$Name; displayName='Fixture'; errors=@(); items=@(
        @{itemId='cache'; type='folder'; target=$targets[0]; protected=$false},
        @{itemId='file'; type='file'; target=$targets[1]; protected=$false}
    ) }
    $officialPath=Join-Path $root 'official.json'; $manifestPath=Join-Path $root 'cleanup.json'
    Write-Input $official $officialPath; Write-Input $manifest $manifestPath
    $args = @{OfficialPreviewPath=$officialPath; CleanupManifestPath=$manifestPath; ApprovedAppId='fixture:app'; ExecutorMode='Real';
        ExactTargetAllowlist=$targets; BackupRoot=(Join-Path $root 'backup'); RollbackManifestPath=(Join-Path $root 'backup\rollback.json');
        ConfirmApply=$true; OfficialUninstallCommandApproved=$true; CleanupDeletionManifestApproved=$true; UserApproved=$true; AllowRealSystemExecution=$true; FixtureRoot=$tempRoot; AllowFixtureClaims=$true; DataRoot=$dataRoot;
        OfficialPreviewSha256=(Get-FileHash $officialPath -Algorithm SHA256).Hash; CleanupManifestSha256=(Get-FileHash $manifestPath -Algorithm SHA256).Hash }
    return @{root=$root; targets=$targets; official=$official; manifest=$manifest; args=$args}
}
function Set-Remover($Case, [string]$Executable, [string[]]$Arguments) {
    $Case.official.commands[0].executable = $Executable
    $Case.official.commands[0].arguments = $Arguments
    $Case.official.commands[0].commandLine = Get-RooIndustriesUninstallCommandLine $Executable (Join-RooIndustriesWindowsArguments $Arguments)
    $Case.official.commands[0].executableSha256 = (Get-FileHash -LiteralPath $Executable -Algorithm SHA256).Hash.ToLowerInvariant()
    $Case.args.AllowedOfficialExecutablePath = $Executable; Refresh-Hashes $Case
}
function New-HandoffCase([string]$Name, [string]$Mode, [string[]]$Extra = @()) {
    $case = New-Case $Name
    $case.remover = Join-Path $case.root 'remover state'
    Set-Remover $case $handoffExe (@($case.remover, $Mode) + $Extra)
    return $case
}
function Measure-PipedChildApply([hashtable]$Arguments, [string]$Root, [int]$WaitSeconds) {
    $argsPath = Join-Path $Root ('piped arguments ' + [guid]::NewGuid().ToString('N') + '.json')
    $Arguments | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $argsPath -Encoding UTF8
    $script = Join-Path $Root ('piped apply ' + [guid]::NewGuid().ToString('N') + '.ps1')
    Set-Content -LiteralPath $script -Encoding UTF8 -Value "param([string]`$ApplyScript,[string]`$ArgumentsPath)`n`$ErrorActionPreference='Stop'`n`$values=@{}; (Get-Content -LiteralPath `$ArgumentsPath -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { `$values[`$_.Name]=`$_.Value }`n`$values.ExactTargetAllowlist=[string[]]@(`$values.ExactTargetAllowlist)`n& `$ApplyScript @values`n"
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'), ('-NoProfile -ExecutionPolicy Bypass -File "' + $script + '" -ApplyScript "' + $applyScript + '" -ArgumentsPath "' + $argsPath + '"'))
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $child = [Diagnostics.Process]::Start($start)
    $stdout = $child.StandardOutput.ReadToEndAsync(); $stderr = $child.StandardError.ReadToEndAsync()
    $finished = [Threading.Tasks.Task]::WaitAll(@($stdout, $stderr), $WaitSeconds * 1000)
    $watch.Stop()
    return [pscustomobject]@{ finished = $finished; seconds = $watch.Elapsed.TotalSeconds; hostExited = $child.WaitForExit(0) }
}
function Invoke-ChildApply([hashtable]$Arguments, [string]$Prelude, [string]$Root) {
    $argsPath = Join-Path $Root ('child arguments ' + [guid]::NewGuid().ToString('N') + '.json')
    $Arguments | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $argsPath -Encoding UTF8
    $script = Join-Path $Root ('child apply ' + [guid]::NewGuid().ToString('N') + '.ps1')
    $log = $script + '.log'
    Set-Content -LiteralPath $script -Encoding UTF8 -Value ("param([string]`$ApplyScript,[string]`$ArgumentsPath,[string]`$OutputPath)`n`$ErrorActionPreference='Stop'`n" + $Prelude + "`n`$values=@{}; (Get-Content -LiteralPath `$ArgumentsPath -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { `$values[`$_.Name]=`$_.Value }`n`$values.ExactTargetAllowlist=[string[]]@(`$values.ExactTargetAllowlist)`n& `$ApplyScript @values *> `$OutputPath`n")
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'), ('-NoProfile -ExecutionPolicy Bypass -File "' + $script + '" -ApplyScript "' + $applyScript + '" -ArgumentsPath "' + $argsPath + '" -OutputPath "' + $log + '"'))
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true
    $child = [Diagnostics.Process]::Start($start)
    if (-not $child.WaitForExit(90000)) { $child.Kill(); throw 'The child apply run did not return.' }
    if (Test-Path -LiteralPath $log) { return @(Get-Content -LiteralPath $log) }
    return @()
}
function Refresh-Hashes($Case) {
    Write-Input $Case.official $Case.args.OfficialPreviewPath; Write-Input $Case.manifest $Case.args.CleanupManifestPath
    $Case.args.OfficialPreviewSha256=(Get-FileHash $Case.args.OfficialPreviewPath -Algorithm SHA256).Hash
    $Case.args.CleanupManifestSha256=(Get-FileHash $Case.args.CleanupManifestPath -Algorithm SHA256).Hash
}
$fixtureMarker = $null
function Set-FixtureProtection([string]$Root, [DateTime]$ProtectedAtUtc) {
    if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Restore checks need administrator rights to protect the fixture folder as the app protects its data folder.' }
    if ($null -eq $script:fixtureMarker) {
        [IO.Directory]::CreateDirectory($Root) | Out-Null
        $script:fixtureMarker = Get-RooIndustriesDataRootMarkerName $Root
    }
    $key = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($markerKey, $true)
    try {
        $key.SetValue($script:fixtureMarker + '|protected-at', $ProtectedAtUtc.ToFileTimeUtc(), [Microsoft.Win32.RegistryValueKind]::QWord)
        $key.SetValue($script:fixtureMarker, [Security.Principal.WindowsIdentity]::GetCurrent().User.Value, [Microsoft.Win32.RegistryValueKind]::String)
    } finally { $key.Dispose() }
}
function Remove-FixtureProtection { [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey, $false) }
try {
    Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -Folders @($tempRoot, $outsideRoot)
    New-RooIndustriesFixtureFolder $tempRoot
    Set-FixtureProtection $tempRoot ([DateTime]::UtcNow)
    $case=New-Case 'preview'; $a=$case.args
    $preview=Read-Result (& $applyScript -OfficialPreviewPath $a.OfficialPreviewPath -CleanupManifestPath $a.CleanupManifestPath -DataRoot $dataRoot)
    Assert ($preview.status -eq 'preview' -and (Test-Path $case.targets[0]) -and -not (Test-Path $a.BackupRoot)) 'Default preview writes no backup or deletion state'
    Assert ($preview.approval.officialPreviewSha256 -eq $a.OfficialPreviewSha256) 'Preview binds approval to the exact input bytes'
    $vanished=New-Case 'targets-disappeared'; $vanishedArgs=$vanished.args
    $reviewArgs=$vanishedArgs.Clone(); $reviewArgs.ExecutorMode='Preview'; $reviewArgs.ConfirmApply=$false
    $reviewed=Read-Result (& $applyScript @reviewArgs)
    Assert ($reviewed.status -eq 'preview' -and $reviewed.summary.approvalReady) 'Vanishing-target case begins with an approved preview'
    Remove-Item -LiteralPath $vanished.targets -Recurse -Force
    $unchanged=Read-Result (& $applyScript @vanishedArgs)
    Assert ($unchanged.status -eq 'success' -and -not $unchanged.dryRun -and $unchanged.summary.deletedCount -eq 0 -and -not $unchanged.summary.restoreReady) 'Targets missing at apply produce a confirmed no-op without invented recovery'
    foreach ($scenario in @('missing-allowlist','wrong-app','mixed-app','stale-hash','manual-review','preview-error','overlap','backup-inside-target','duplicate-id','unsupported-type')) {
        $case=New-Case $scenario; $a=$case.args
        switch ($scenario) {
            'missing-allowlist' {$a.ExactTargetAllowlist=@()}
            'wrong-app' {$a.ApprovedAppId='other'}
            'mixed-app' {$case.official.commands[0].appId='other'; Refresh-Hashes $case}
            'stale-hash' {$a.CleanupManifestSha256='old-hash'}
            'manual-review' {$case.official.commands[0].reviewRequired=$true; Refresh-Hashes $case}
            'preview-error' {$case.official.errors=@(@{code='FAILED'}); Refresh-Hashes $case}
            'overlap' {$case.manifest.items[1].target=Join-Path $case.targets[0] 'nested\data.txt'; $a.ExactTargetAllowlist=@($case.targets[0],$case.manifest.items[1].target); Refresh-Hashes $case}
            'backup-inside-target' {$a.BackupRoot=Join-Path $case.targets[0] 'backup'}
            'duplicate-id' {$case.manifest.items[1].itemId='cache'; Refresh-Hashes $case}
            'unsupported-type' {$case.manifest.items[1].type='registryKey'; Refresh-Hashes $case}
        }
        $result=Read-Result (& $applyScript @a)
        Assert ($result.status -eq 'blocked' -and $result.dryRun -and (Test-Path $case.targets[0]) -and (Test-Path $case.targets[1]) -and -not (Test-Path $a.RollbackManifestPath)) "Invalid $scenario input cannot delete or create recovery state"
    }
    $claims=Join-Path $tempRoot 'claims'; New-Item -ItemType Directory -Path $claims -Force | Out-Null
    $case=New-Case 'linked-leftover'; $a=$case.args; $a.FixtureRoot=$claims
    $canary=Join-Path $tempRoot 'canary'; New-RooIndustriesAdminCanary $canary
    try {
        $linked=Join-Path (New-RooIndustriesWalledLink (Join-Path $case.root 'walled') $canary) 'keep.txt'
        $case.manifest.items += @{itemId='linked'; type='file'; target=$linked; protected=$false}; $a.ExactTargetAllowlist=@($case.targets + $linked); Refresh-Hashes $case
        $result=Read-Result (& $applyScript @a)
        Assert (Test-RooIndustriesAdminCanary $canary) 'A leftover under a link the check cannot read never reaches the link target'
        Assert ($result.status -eq 'success' -and $result.summary.deletedCount -eq 2 -and $result.summary.skippedCount -eq 1 -and $result.skipped[0].target -eq $linked -and $result.skipped[0].reason -like '*link*' -and -not (Test-Path -LiteralPath $case.targets[0])) 'That leftover is named as left in place and the other leftovers are removed' ($result | Select-Object status, summary, skipped, errors, gates | ConvertTo-Json -Depth 8 -Compress)
    } finally { Remove-RooIndustriesFixtureLinks $case.root }
    $case=New-Case 'unreadable-leftover'; $a=$case.args; $a.FixtureRoot=$claims
    try {
        $unreadable=Join-Path $case.root 'held'; New-Item -ItemType Directory -Path (Join-Path $unreadable 'sealed') -Force | Out-Null
        icacls.exe (Join-Path $unreadable 'sealed') /deny '*S-1-5-32-544:(RD)' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'The unreadable fixture folder could not be made' }
        $case.manifest.items += @{itemId='held'; type='folder'; target=$unreadable; protected=$false}; $a.ExactTargetAllowlist=@($case.targets + $unreadable); Refresh-Hashes $case
        $result=Read-Result (& $applyScript @a)
        Assert ($result.status -eq 'success' -and $result.summary.skippedCount -eq 1 -and $result.skipped[0].target -eq $unreadable -and [IO.Directory]::Exists($unreadable) -and -not (Test-Path -LiteralPath $case.targets[0])) 'A leftover holding a folder the check cannot read is named as left in place and the other leftovers are removed' ($result | Select-Object status, summary, skipped, errors, gates | ConvertTo-Json -Depth 8 -Compress)
    } finally { Remove-RooIndustriesFixtureLinks $case.root }
    $case=New-Case 'kind-mismatch'; $a=$case.args; $a.FixtureRoot=$claims
    $canary=Join-Path $tempRoot 'kind-canary'; New-RooIndustriesAdminCanary $canary
    try {
        $swapped=Join-Path $case.root 'note.txt'; New-RooIndustriesJunction $swapped $canary
        $case.manifest.items += @{itemId='note'; type='file'; target=$swapped; protected=$false}; $a.ExactTargetAllowlist=@($case.targets + $swapped); Refresh-Hashes $case
        $result=Read-Result (& $applyScript @a)
        Assert ((Test-RooIndustriesAdminCanary $canary) -and $result.status -eq 'success' -and $result.summary.skippedCount -eq 1 -and $result.skipped[0].target -eq $swapped -and -not (Test-Path -LiteralPath $case.targets[0])) 'A file leftover replaced by a folder link is named as left in place and the other leftovers are removed' ($result | Select-Object status, summary, skipped, errors, gates | ConvertTo-Json -Depth 8 -Compress)
    } finally { Remove-RooIndustriesFixtureLinks $case.root }
    $case=New-Case 'success'; $a=$case.args
    $case.official.commands[0].reviewRequired=$true; Refresh-Hashes $case; $a.ManualReviewApproved=$true
    $result=Read-Result (& $applyScript @a)
    if ($result.status -ne 'success') { Write-Host ($result | ConvertTo-Json -Depth 12) }
    Assert ($result.status -eq 'success' -and -not $result.dryRun -and $result.summary.deletedCount -eq 2 -and $result.summary.restoreReady) 'Approved dependency review permits backed-up file and folder execution'
    $journal=Get-Content $a.RollbackManifestPath -Raw | ConvertFrom-Json
    Assert ($journal.fileBackups.Count -eq 2 -and $journal.fileBackups[0].deleteAttempted) 'Durable journal records originals and attempted deletion'
    $again=Read-Result (& $applyScript @a)
    Assert ($again.executionReused -and $again.summary.deletedCount -eq 2) 'Duplicate apply reuses the saved operation without executing again'
    1..2 | ForEach-Object {
        $restore=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
        if ($restore.status -ne 'success') { Write-Host ($restore | ConvertTo-Json -Depth 12) }
        Assert ($restore.status -eq 'success' -and (Get-Content (Join-Path $case.targets[0] 'nested\data.txt') -Raw).Trim() -eq 'original cache' -and (Get-Content $case.targets[1] -Raw).Trim() -eq 'original file') "Restore attempt $_ returns the exact original contents"
        Assert (@(Get-ChildItem $case.targets[0] -Recurse -File).Count -eq 1) 'Repeated folder restore does not nest backup folders'
    }
    Set-FixtureProtection $tempRoot ([DateTime]::UtcNow)
    $earlier=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
    $gate=@($earlier.gates | Where-Object { $_.gateId -eq 'written-after-protection' })
    Assert ($earlier.status -eq 'blocked' -and $gate.Count -eq 1 -and $gate[0].blocking -and @($earlier.gates | Where-Object { $_.blocking }).Count -eq 1 -and @($earlier.restoredItems).Count -eq 0) 'A backup written before its folder was protected is refused by the protection gate alone'
    Set-FixtureProtection $tempRoot ([DateTime]::UtcNow.AddDays(-1))
    $escape=Get-Content $a.RollbackManifestPath -Raw | ConvertFrom-Json
    $outsideTarget=Join-Path $outsideRoot 'loose.txt'
    @($escape.fileBackups | Where-Object { $_.type -eq 'file' })[0].source=$outsideTarget; $escape.exactTargetAllowlist+=$outsideTarget
    $escapePath=Join-Path $case.root 'escape-rollback.json'; Write-Input $escape $escapePath
    $escaped=Read-Result (& $restoreScript -RollbackManifestPath $escapePath @realRestore)
    Assert ($escaped.status -eq 'failed' -and $escaped.dryRun -and $escaped.errors[0].message -like '*crosses into another test fixture*' -and -not (Test-Path -LiteralPath $outsideRoot)) 'A test restore whose target sits outside the test fixture is refused and puts nothing there' ($escaped | Select-Object status, gates, errors | ConvertTo-Json -Depth 8 -Compress)
    $escape.PSObject.Properties.Remove('fixtureOwner'); foreach ($backup in $escape.fileBackups) { $backup.source=Join-Path $outsideRoot (Split-Path $backup.source -Leaf) }
    $escape.exactTargetAllowlist=@($escape.fileBackups.source); Write-Input $escape $escapePath
    $legacy=Read-Result (& $restoreScript -RollbackManifestPath $escapePath @realRestore)
    Assert ($legacy.status -eq 'success' -and (Get-Content (Join-Path $outsideRoot 'cache\nested\data.txt') -Raw).Trim() -eq 'original cache' -and (Get-Content (Join-Path $outsideRoot 'loose.txt') -Raw).Trim() -eq 'original file') 'An earlier backup that saved no test fixture still restores with the test marker when every target sits outside the test fixtures' ($legacy | Select-Object status, gates, errors | ConvertTo-Json -Depth 8 -Compress)
    $case=New-Case 'ordinary-scope'; $a=$case.args; $store=Join-Path $case.root 'roo-industries-store'
    New-RooIndustriesFixtureFolder $store
    $a.DataRoot=Join-Path $outsideRoot 'data'; $a.BackupRoot=Join-Path $store 'backup'; $a.RollbackManifestPath=Join-Path $store 'backup\rollback.json'
    $applied=Read-Result (& $applyScript @a)
    $undone=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
    Assert ($applied.status -eq 'success' -and $undone.status -eq 'success' -and (Get-Content $case.targets[1] -Raw).Trim() -eq 'original file') 'A cleanup outside fixture scope restores with the test marker even when its backup sits in a test fixture' ($undone | Select-Object status, gates, errors | ConvertTo-Json -Depth 8 -Compress)
    $case=New-Case 'nested-fixture'; $a=$case.args
    $inner=Join-Path $case.targets[0] 'roo-industries-inner'
    New-RooIndustriesFixtureFolder $inner
    $keep=Join-Path $inner 'keep.txt'; [IO.File]::WriteAllText($keep,'excluded')
    Write-Input @{schemaVersion=1;owner=Get-RooIndustriesOperationOwner;exclusions=@{paths=@($keep);registry=@()}} (Join-Path $inner 'cleanup-exclusions.json')
    $refused=Read-Result (& $applyScript @a)
    Assert ($refused.status -eq 'failed' -and $refused.dryRun -and $refused.errors[0].message -like '*another test fixture*' -and
        -not (Test-Path $a.RollbackManifestPath) -and [IO.File]::ReadAllText($keep) -eq 'excluded') 'Cleaning a parent folder cannot remove a nested fixture and its excluded file'
    $case=New-Case 'junction-in-tree'; $a=$case.args; $a.FixtureRoot=$claims
    try {
        New-RooIndustriesJunction (Join-Path $case.targets[0] 'link') $claims
        $refused=Read-Result (& $applyScript @a)
        Assert ($refused.status -eq 'failed' -and $refused.errors[0].message -like '*contains a link*' -and -not (Test-Path $a.RollbackManifestPath) -and (Test-Path $case.targets[1])) 'A junction inside a fixture folder stops the package before its sibling file is removed'
    } finally { Remove-RooIndustriesFixtureLinks $case.root }
    $case=New-Case 'owner-marker'; $a=$case.args; $marker=Join-Path $tempRoot $script:RooIndustriesFixtureMarker
    $case.manifest.items+=@{itemId='marker';type='file';target=$marker;protected=$false}; $a.ExactTargetAllowlist=@($case.targets+$marker); Refresh-Hashes $case
    $refused=Read-Result (& $applyScript @a)
    Assert ($refused.status -eq 'failed' -and $refused.errors[0].message -like '*own test fixture marker*' -and -not (Test-Path $a.RollbackManifestPath) -and (Test-Path $marker) -and (Test-Path $case.targets[1]) -and (Test-Path (Join-Path $case.targets[0] 'nested\data.txt'))) 'A package cannot remove its own fixture marker or any accompanying files'
    function Invoke-WithBackupMarker([scriptblock]$markBackup) {
        function Copy-Item([string]$LiteralPath,[string]$Destination,[switch]$Recurse,[switch]$Force) {
            Microsoft.PowerShell.Management\Copy-Item @PSBoundParameters; & $markBackup $LiteralPath $Destination
        }
        Read-Result (& $applyScript @a)
        Get-Content -LiteralPath $a.RollbackManifestPath -Raw | ConvertFrom-Json
    }
    $case=New-Case 'recovery-owner'; $a=$case.args; $a.BackupRoot=Join-Path $case.root 'roo-industries-recovery'
    $refused,$saved=Invoke-WithBackupMarker { param($source) if ($source -eq $case.targets[1]) { New-RooIndustriesFixtureFolder $a.BackupRoot } }
    Assert ($refused.status -eq 'partial' -and $refused.errors[0].message -like '*another test fixture*' -and $saved.fileBackups.Count -eq 2 -and (Test-Path (Join-Path $saved.fileBackups[0].backupPath 'nested\data.txt')) -and (Test-Path (Join-Path $case.targets[0] 'nested\data.txt')) -and (Test-Path $case.targets[1])) 'A marker added after backup keeps both originals and their recovery records'
    $case=New-Case 'recovery-child'; $a=$case.args
    [IO.Directory]::Move((Join-Path $case.targets[0] 'nested'),(Join-Path $case.targets[0] 'roo-industries-inner'))
    $refused,$saved=Invoke-WithBackupMarker { param($source,$copy) if ($source -eq $case.targets[0]) { New-RooIndustriesFixtureFolder (Join-Path $copy 'roo-industries-inner') } }
    Assert ($refused.status -eq 'failed' -and $refused.errors[0].message -like '*another test fixture*' -and $saved.fileBackups.Count -eq 2 -and (Test-Path (Join-Path $saved.fileBackups[0].backupPath 'roo-industries-inner\data.txt')) -and (Test-Path (Join-Path $case.targets[0] 'roo-industries-inner\data.txt')) -and (Test-Path $case.targets[1])) 'A fixture created inside a backup keeps the originals and recovery records intact'
    $case=New-Case 'nested-restore'; $a=$case.args
    $inner=Join-Path $case.targets[0] 'roo-industries-inner'
    [IO.Directory]::Move((Join-Path $case.targets[0] 'nested'),$inner)
    $applied=Read-Result (& $applyScript @a)
    function Restore-WithMarker($markWhenCreated) {
        function New-Item([string]$Path,[string]$ItemType,[switch]$Force) {
            Microsoft.PowerShell.Management\New-Item @PSBoundParameters
            if ($Path -eq $markWhenCreated) { New-RooIndustriesFixtureFolder $inner }
        }
        Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
    }
    $refused=Restore-WithMarker $case.targets[0]
    Assert ($applied.status -eq 'success' -and $refused.status -eq 'partial' -and $refused.errors[0].message -like '*another test fixture*' -and
        (Test-Path (Join-Path $inner $script:RooIndustriesFixtureMarker)) -and -not (Test-Path (Join-Path $inner 'data.txt'))) 'Restore rechecks a nested fixture created after approval before copying files'
    $case=New-Case 'standalone-restore'; $a=$case.args; $inner=Join-Path $case.root 'roo-industries-inner'
    [IO.Directory]::Move((Join-Path $case.targets[0] 'nested'),$inner); $file=Join-Path $inner 'data.txt'
    $case.manifest.items=@($case.manifest.items[1]); $case.manifest.items[0].target=$file; $a.ExactTargetAllowlist=@($file); Refresh-Hashes $case
    $applied=Read-Result (& $applyScript @a); [IO.Directory]::Move($inner,(Join-Path $case.root 'empty'))
    $refused=Restore-WithMarker $inner
    Assert ($applied.status -eq 'success' -and $refused.status -eq 'partial' -and $refused.errors[0].message -like '*another test fixture*' -and (Test-Path (Join-Path $inner $script:RooIndustriesFixtureMarker)) -and -not (Test-Path $file)) 'A standalone file cannot be restored into a newly marked parent'
    $case=New-Case 'preflight-restore'; $a=$case.args; $late=Join-Path $case.root 'roo-industries-late'; $file=Join-Path $late 'loose.txt'
    [IO.Directory]::CreateDirectory($late)|Out-Null; [IO.File]::Move($case.targets[1],$file)
    $case.manifest.items[1].target=$file; $a.ExactTargetAllowlist=@($case.targets[0],$file); Refresh-Hashes $case
    $applied=Read-Result (& $applyScript @a); New-RooIndustriesFixtureFolder $late
    $refused=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
    Assert ($applied.status -eq 'success' -and $refused.status -eq 'failed' -and $refused.errors[0].message -like '*another test fixture*' -and -not (Test-Path $case.targets[0]) -and -not (Test-Path $file)) 'Restore checks every file owner before it writes anything'
    $unkeyed=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath -ConfirmApply -AllowRealSystemExecution -UserApproved -AllowDisposableFixtureApply)
    Assert ($unkeyed.status -eq 'failed' -and $unkeyed.errors[0].message -like '*another test fixture*' -and -not (Test-Path $file)) 'A restore without the test marker key still refuses a newly marked fixture when the cleanup ran in a test fixture' ($unkeyed | Select-Object status, gates, errors | ConvertTo-Json -Depth 8 -Compress)
    $case=New-Case 'roo-industries-successor'; $a=$case.args; $applied=Read-Result (& $applyScript @a); New-RooIndustriesFixtureFolder $case.root
    $moved=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
    Assert ($applied.status -eq 'success' -and $moved.status -eq 'failed' -and $moved.dryRun -and $moved.errors[0].message -like '*test fixture changed after cleanup*' -and -not (Test-Path $case.targets[0]) -and -not (Test-Path $case.targets[1])) 'Restore refuses a cleanup whose files now all sit in a different test fixture than the one it ran in' ($moved | Select-Object status, gates, errors | ConvertTo-Json -Depth 8 -Compress)
    $case=New-Case 'partial'; $a=$case.args
    $held=[IO.File]::Open($case.targets[1],[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try { $partial=Read-Result (& $applyScript @a) } finally { $held.Dispose() }
    Assert ($partial.status -eq 'success' -and -not $partial.dryRun -and $partial.summary.deletedCount -eq 1 -and $partial.summary.partlyRemovedCount -eq 0 -and $partial.summary.restoreReady -and $partial.summary.skippedCount -eq 1 -and $partial.skipped[0].target -eq $case.targets[1] -and (Test-Path -LiteralPath $case.targets[1])) 'A target another program holds open is kept and named while the other target is removed'
    $partialJournal=Get-Content $a.RollbackManifestPath -Raw | ConvertFrom-Json
    Assert ($partialJournal.fileBackups[1].deleteAttempted -and -not $partialJournal.fileBackups[1].deleted) 'Failed deletion remains distinguishable from successful deletion'
    $retry=Read-Result (& $applyScript @a)
    Assert ($retry.executionReused -and $retry.status -eq 'success' -and (Test-Path $case.targets[1]) -and $retry.summary.skippedCount -eq 1 -and $retry.skipped[0].target -eq $case.targets[1]) 'Repeating the same approved cleanup names the same kept target and deletes nothing more'
    $restored=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
    Assert ($restored.status -eq 'success' -and (Test-Path (Join-Path $case.targets[0] 'nested\data.txt')) -and @($restored.restoredItems | Where-Object { @($_.left) -contains $case.targets[1] }).Count -eq 1) 'A cleanup that kept a target is recovered through the normal restore command, which says the kept target was left'
    $case=New-Case 'changed-after-backup'; $a=$case.args
    $changePrelude=@'
Import-Module Microsoft.PowerShell.Management
function global:Copy-Item {
    [CmdletBinding()] param([string]$LiteralPath, [string]$Destination, [switch]$Recurse, [switch]$Force)
    Microsoft.PowerShell.Management\Copy-Item @PSBoundParameters
    if ($LiteralPath -like '*\cache') { [IO.File]::AppendAllText((Join-Path $LiteralPath 'nested\data.txt'), ' changed after backup') }
}
'@
    $changed=Read-Result (Invoke-ChildApply $a $changePrelude $case.root)
    $changedFile=Join-Path $case.targets[0] 'nested\data.txt'
    Assert ($changed.status -eq 'success' -and -not (Test-Path -LiteralPath $case.targets[1]) -and (Test-Path -LiteralPath $changedFile) -and (Get-Content -LiteralPath $changedFile -Raw) -like '*changed after backup*' -and @($changed.skipped | Where-Object { $_.target -eq $changedFile }).Count -eq 1) 'A file changed after its backup is kept and named while unchanged targets are deleted'
    Assert ($changed.summary.deletedCount -eq 1 -and @($changed.skipped | Where-Object { $_.target -eq $case.targets[1] }).Count -eq 0) 'A target that still matches its backup is removed, counted and not named as kept'
    $undone=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
    Assert ($undone.status -eq 'success' -and (Get-Content -LiteralPath $case.targets[1] -Raw).Trim() -eq 'original file' -and (Get-Content -LiteralPath $changedFile -Raw) -like '*changed after backup*' -and @($undone.restoredItems | Where-Object { @($_.left) -contains $changedFile }).Count -eq 1) 'Undo after a partial cleanup puts back what was deleted and leaves the newer kept file as it is, saying so'
    $entryEscape=Get-Content $a.RollbackManifestPath -Raw | ConvertFrom-Json
    $escapeFolder=@($entryEscape.fileBackups | Where-Object { $_.type -eq 'folder' })[0]
    $escapeFolder.entries=@($escapeFolder.entries) + [pscustomobject]@{ relative='..\escape.txt'; folder=$false }
    Set-Content -LiteralPath (Join-Path (Split-Path $escapeFolder.backupPath -Parent) 'escape.txt') 'escaped'
    $escapeTarget=Join-Path (Split-Path $escapeFolder.source -Parent) 'escape.txt'
    $entryEscapePath=Join-Path $case.root 'entry-escape-rollback.json'; Write-Input $entryEscape $entryEscapePath
    $entryEscaped=Read-Result (& $restoreScript -RollbackManifestPath $entryEscapePath @realRestore)
    Assert ($entryEscaped.status -eq 'failed' -and @($entryEscaped.errors | Where-Object { $_.message -like '*escaped its saved folder*' }).Count -eq 1 -and -not (Test-Path -LiteralPath $escapeTarget)) 'A saved folder entry that points outside its folder is refused before anything is restored' ($entryEscaped | Select-Object status, errors | ConvertTo-Json -Depth 8 -Compress)
    $case=New-Case 'changed-before-delete'; $a=$case.args
    $nested=Join-Path $case.targets[0] 'nested'; $sibling=Join-Path $nested 'sibling.txt'; $sub=Join-Path $nested 'sub'; $inner=Join-Path $sub 'inner.txt'
    New-Item -ItemType Directory -Path $sub | Out-Null; Set-Content -LiteralPath $sibling 'original sibling'; Set-Content -LiteralPath $inner 'original inner'
    $deletePrelude=@'
function global:ConvertTo-Json {
    [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)][AllowNull()][object]$InputObject, [int]$Depth = 2, [switch]$Compress)
    begin { $step = { Microsoft.PowerShell.Utility\ConvertTo-Json @PSBoundParameters }.GetSteppablePipeline(); $step.Begin($PSCmdlet) }
    process {
        if ($InputObject -is [hashtable] -and $InputObject.ContainsKey('entries') -and [string]$InputObject.fileTargets[0] -like '*\cache') { [IO.File]::AppendAllText((Join-Path ([string]$InputObject.fileTargets[0]) 'nested\data.txt'), ' changed before delete') }
        $step.Process($_)
    }
    end { $step.End() }
}
'@
    $late=Read-Result (Invoke-ChildApply $a $deletePrelude $case.root)
    $lateFile=Join-Path $case.targets[0] 'nested\data.txt'
    Assert ($late.status -eq 'success' -and -not (Test-Path -LiteralPath $case.targets[1]) -and (Get-Content -LiteralPath $lateFile -Raw) -like '*changed before delete*' -and @($late.skipped | Where-Object { $_.target -eq $lateFile }).Count -eq 1) 'A file changed after its backup finished and before the delete reached it is kept and named'
    Assert ((@($late.skipped.target | Sort-Object) -join '|') -eq (@($case.targets[0], $nested, $lateFile) -join '|') -and -not (Test-Path -LiteralPath $sibling) -and -not (Test-Path -LiteralPath $sub)) 'In a folder that keeps one changed file, only that file and the folders holding it are named as kept, and the file and subfolder beside it are removed' ($late.skipped | ConvertTo-Json -Compress)
    Set-Content -LiteralPath $sibling 'made after cleanup'
    $refused=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
    $gate=@($refused.gates | Where-Object { $_.gateId -eq 'restore-destinations-unchanged' })
    Assert ($refused.status -eq 'blocked' -and $gate.Count -eq 1 -and $gate[0].blocking -and @($gate[0].evidence.conflicts | Where-Object { $_.target -eq $sibling }).Count -eq 1 -and (Get-Content -LiteralPath $sibling -Raw).Trim() -eq 'made after cleanup' -and -not (Test-Path -LiteralPath $sub) -and -not (Test-Path -LiteralPath $case.targets[1])) 'Undo refuses a deleted file whose path was made again with new content, keeps that content and puts nothing back' ($refused | Select-Object status, gates, errors | ConvertTo-Json -Depth 8 -Compress)
    Remove-Item -LiteralPath $sibling
    $undone=Read-Result (& $restoreScript -RollbackManifestPath $a.RollbackManifestPath @realRestore)
    Assert ($undone.status -eq 'success' -and (Get-Content -LiteralPath $sibling -Raw).Trim() -eq 'original sibling' -and (Get-Content -LiteralPath $inner -Raw).Trim() -eq 'original inner' -and (Get-Content -LiteralPath $case.targets[1] -Raw).Trim() -eq 'original file') 'Undo after a partial cleanup puts back the file and the subfolder deleted beside the kept file with their original contents' ($undone | Select-Object status, gates, errors | ConvertTo-Json -Depth 8 -Compress)
    Assert ((Get-Content -LiteralPath $lateFile -Raw) -like '*changed before delete*' -and @($undone.restoredItems | Where-Object { @($_.left) -contains $lateFile }).Count -eq 1) 'Undo leaves the kept file with its newer content and names it as left'
    $case=New-Case 'only-partly-removed'; $a=$case.args
    $case.manifest.items=@($case.manifest.items[0]); $a.ExactTargetAllowlist=@($case.targets[0]); Refresh-Hashes $case
    $sibling=Join-Path $case.targets[0] 'nested\sibling.txt'; Set-Content -LiteralPath $sibling 'original sibling'
    $only=Read-Result (Invoke-ChildApply $a $deletePrelude $case.root)
    $replay=Read-Result (& $applyScript @a)
    Assert ($only.status -eq 'success' -and -not (Test-Path -LiteralPath $sibling) -and $only.summary.deletedCount -eq 0 -and $only.summary.partlyRemovedCount -eq 1 -and $replay.executionReused -and $replay.summary.partlyRemovedCount -eq 1) 'A cleanup whose only item is partly removed counts it as partly removed, also when the same cleanup is repeated' (@($only.summary, $replay.summary) | ConvertTo-Json -Compress)
    $case=New-Case 'concurrent'; $a=$case.args
    New-Item -ItemType Directory -Path $a.BackupRoot | Out-Null
    $held=[IO.File]::Open($a.RollbackManifestPath+'.lock',[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try { $blocked=Read-Result (& $applyScript @a) } finally { $held.Dispose() }
    Assert ($blocked.status -eq 'failed' -and $blocked.dryRun -and (Test-Path $case.targets[0])) 'Concurrent operation lock fails before mutation'
    $case=New-Case 'vendor-changes-content'; $a=$case.args
    $vendorExe=Join-Path $case.root 'Roo Industries Vendor Fixture.exe'
    Add-Type -TypeDefinition 'using System.IO; public class RooIndustriesVendorFixture {public static int Main(string[] args) {File.WriteAllText(Path.Combine(args[0],"nested","data.txt"),"changed by vendor"); File.WriteAllText(Path.Combine(args[0],"new user file.txt"),"created during removal"); return 0;}}' -OutputAssembly $vendorExe -OutputType ConsoleApplication
    Set-Remover $case $vendorExe @($case.targets[0])
    $review=Read-Result (& $applyScript @a)
    if ($review.status -ne 'cleanup-review-required' -or -not $review.summary.officialRunnerCompleted -or $review.summary.restoreReady -or $review.summary.deletedCount -ne 0) {Write-Host ($review|ConvertTo-Json -Depth 20)}
    Assert ($review.status -eq 'cleanup-review-required' -and $review.summary.officialRunnerCompleted -and $review.summary.deletedCount -eq 0 -and -not $review.summary.restoreReady) 'Vendor removal invalidates the old cleanup approval and creates no misleading file rollback'
    Assert ((Get-Content (Join-Path $case.targets[0] 'nested\data.txt') -Raw) -eq 'changed by vendor' -and (Test-Path (Join-Path $case.targets[0] 'new user file.txt'))) 'Changed and newly created vendor-stage files survive the earlier cleanup list'
    Assert ($review.postUninstallReview.reviewRequired -and @($review.postUninstallReview.targets[0].entries | Where-Object {$_.path -like '*new user file.txt' -and $_.sha256}).Count -eq 1) 'A fresh post-vendor scan returns current content hashes for separate review'
    $replay=Read-Result (& $applyScript @a)
    Assert ($replay.executionReused -and $replay.status -eq 'cleanup-review-required' -and $replay.executionSequence.Count -eq 0) 'Replaying vendor completion neither relaunches it nor deletes leftovers'
    $handoffExe = Join-Path $tempRoot 'Roo Industries Handoff Fixture.exe'
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
public class RooIndustriesHandoffFixture {
    public static int Main(string[] args) {
        if(args[1]=="child"){Thread.Sleep(3000);File.WriteAllText(args[0]+".done","finished");return 0;}
        if(args[1]=="child-hang"){Thread.Sleep(120000);return 0;}
        if(args[1]=="noop")return 0;
        if(args[1]=="pipe-holder"){
            string shell=Path.Combine(Path.GetDirectoryName(args[0]),"shell host\\explorer.exe");
            Directory.CreateDirectory(Path.GetDirectoryName(shell));
            File.Copy(System.Reflection.Assembly.GetEntryAssembly().Location,shell,true);
            ProcessStartInfo holder=new ProcessStartInfo(shell,"\""+args[0]+"\" child-hang");
            holder.UseShellExecute=false;holder.CreateNoWindow=true;
            Process.Start(holder).Dispose();
            return 0;
        }
        if(args[1]=="self-delete"){
            File.AppendAllText(args[0]+".launches","launched"+Environment.NewLine);
            ProcessStartInfo remove=new ProcessStartInfo("cmd.exe","/c ping -n 3 127.0.0.1 >nul & del /f /q \""+System.Reflection.Assembly.GetEntryAssembly().Location+"\"");
            remove.UseShellExecute=false;remove.CreateNoWindow=true;
            Process.Start(remove).Dispose();
            return 0;
        }
        if(args[1]=="spawner"){
            long until=Int64.Parse(args[2]);
            string self=System.Reflection.Assembly.GetEntryAssembly().Location;
            ThreadStart work=delegate{
                while(!File.Exists(args[0]+".stop")&&DateTime.UtcNow.Ticks<until){
                    ProcessStartInfo helper=new ProcessStartInfo(self,"\""+args[0]+"\" noop");
                    helper.UseShellExecute=false;helper.CreateNoWindow=true;
                    using(Process started=Process.Start(helper))started.WaitForExit();
                }
            };
            Thread[] threads=new Thread[3];
            for(int i=0;i<threads.Length;i++){threads[i]=new Thread(work);threads[i].Start();}
            foreach(Thread thread in threads)thread.Join();
            return 0;
        }
        File.AppendAllText(args[0]+".launches","launched"+Environment.NewLine);
        if(args[1]=="hang"){Thread.Sleep(120000);return 0;}
        string copy=Path.Combine(Path.GetDirectoryName(args[0]),"temp copy\\~nsu1.tmp\\Au_.exe");
        Directory.CreateDirectory(Path.GetDirectoryName(copy));
        File.Copy(System.Reflection.Assembly.GetEntryAssembly().Location,copy,true);
        ProcessStartInfo start=new ProcessStartInfo(copy,"\""+args[0]+"\" "+(args[1]=="handoff"?"child":"child-hang"));
        start.UseShellExecute=true;start.WindowStyle=ProcessWindowStyle.Hidden;
        Process.Start(start).Dispose();
        return 0;
    }
}
'@ -OutputAssembly $handoffExe -OutputType ConsoleApplication
    $case=New-HandoffCase 'handoff' 'handoff'; $a=$case.args
    $handoff=Read-Result (& $applyScript @a)
    Assert ($handoff.status -eq 'cleanup-review-required' -and $handoff.summary.officialRunnerCompleted -and (Test-Path -LiteralPath ($case.remover+'.done'))) 'A leftover-tab remover that hands off to a temporary copy completes only after that copy finishes'
    $case=New-HandoffCase 'no-leftovers' 'noop'; $case.manifest.items=@(); $case.args.ExactTargetAllowlist=[string[]]@(); Refresh-Hashes $case; $a=$case.args
    $emptyReview=$a.Clone(); $emptyReview.ExecutorMode='Preview'; $emptyReview.ConfirmApply=$false
    $emptyPreview=Read-Result (& $applyScript @emptyReview)
    Assert ($emptyPreview.status -eq 'preview' -and $emptyPreview.summary.approvalReady -and @($emptyPreview.gates | Where-Object { $_.blocking -and $_.gateId -eq 'exact-target-allowlist' }).Count -eq 0) 'An app with no leftover files passes the final check'
    $emptyRun=Read-Result (& $applyScript @a)
    Assert ($emptyRun.summary.officialRunnerCompleted -and $emptyRun.summary.deletedCount -eq 0 -and $emptyRun.status -in @('cleanup-review-required','success')) "An app with no leftover files runs only its remover ($($emptyRun.status))"
    $case=New-Case 'nothing-to-do'; $case.manifest.items=@(); $case.args.ExactTargetAllowlist=[string[]]@(); Refresh-Hashes $case; $a=$case.args
    $nothingRun=Read-Result (& $applyScript @a)
    Assert ($nothingRun.status -ne 'success' -and -not $nothingRun.summary.approvalReady -and @($nothingRun.gates | Where-Object { $_.blocking -and $_.gateId -eq 'exact-target-allowlist' }).Count -eq 1) "An app with no remover and no leftover files cannot report a finished cleanup ($($nothingRun.status))"
    $case=New-HandoffCase 'no-items-list' 'noop'; $case.manifest.Remove('items'); $case.args.ExactTargetAllowlist=[string[]]@(); Refresh-Hashes $case; $a=$case.args
    $missingReview=$a.Clone(); $missingReview.ExecutorMode='Preview'; $missingReview.ConfirmApply=$false
    $missing=Read-Result (& $applyScript @missingReview)
    Assert (-not $missing.summary.approvalReady -and @($missing.gates | Where-Object { $_.blocking -and $_.gateId -eq 'exact-target-allowlist' }).Count -eq 1) 'A cleanup list with no items field cannot authorize a remover-only run'
    $case=New-HandoffCase 'handoff-hang' 'handoff-hang'; $a=$case.args; $a.TimeoutSeconds=3
    $hung=Read-Result (& $applyScript @a)
    $claimFolder = Join-Path $tempRoot '.removal-claims\'
    $claimKept = $claimPath.StartsWith($claimFolder, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $claimPath)
    Assert $claimKept 'A running leftover-tab remover keeps its claim in the fixture claim folder'
    $journal=Get-Content -LiteralPath $a.RollbackManifestPath -Raw | ConvertFrom-Json
    $child=@($journal.officialInvocation.descendants | Where-Object { $_.name -ieq 'Au_.exe' })
    Assert ($hung.status -eq 'needs-reconciliation' -and -not $hung.summary.officialRunnerCompleted -and $child.Count -eq 1) 'A handed-off remover still running at the timeout is reported as needing checking'
    $childProcess=[Diagnostics.Process]::GetProcessById([int]$child[0].processId)
    Assert (-not $childProcess.HasExited) 'The handed-off remover is not stopped at the timeout'
    $second=New-HandoffCase 'handoff-second' 'handoff'; $secondArgs=$second.args
    $blocked=Read-Result (& $applyScript @secondArgs)
    Assert ($blocked.status -eq 'failed' -and -not (Test-Path -LiteralPath ($second.remover+'.launches')) -and -not $childProcess.HasExited) 'Another removal of the same app cannot launch while the earlier remover is still running'
    $childProcess.Kill(); Assert ($childProcess.WaitForExit(10000)) 'Disposable handed-off remover is explicitly stopped and its exit verified'
    $case=New-HandoffCase 'root-hang' 'hang'; $a=$case.args; $a.TimeoutSeconds=3
    $rootHung=Read-Result (& $applyScript @a)
    $journal=Get-Content -LiteralPath $a.RollbackManifestPath -Raw | ConvertFrom-Json
    $rootProcess=[Diagnostics.Process]::GetProcessById([int]$journal.officialInvocation.processId)
    Assert ($rootHung.status -eq 'needs-reconciliation' -and -not $rootProcess.HasExited) 'A remover that never exits is reported as needing checking and is not killed'
    $script:firstRecord=$null
    $jobState=Join-Path $tempRoot 'job check state'
    $jobRun=Invoke-RooIndustriesObservedRemover $handoffExe ('"' + $jobState + '" noop') $tempRoot 10 { param($invocation) if ($null -eq $script:firstRecord) { $script:firstRecord=[pscustomobject]@{ treeContained=[bool]$invocation.treeContained; processId=$invocation.processId } } } ('"' + $handoffExe + '" "' + $jobState + '" noop')
    Assert ($jobRun.processStarted -and $null -ne $script:firstRecord -and $script:firstRecord.treeContained -and [int]$script:firstRecord.processId -gt 0) 'The first record of a launched remover already shows it inside its tracking job'
    $powershellExe=Join-Path $PSHOME 'powershell.exe'
    $powershellArgs='-NoProfile -NonInteractive -Command "[Console]::Out.Write(''appx route''); exit 7"'
    $powershellRun=Invoke-RooIndustriesObservedRemover $powershellExe $powershellArgs $tempRoot 30 $null (Get-RooIndustriesUninstallCommandLine $powershellExe $powershellArgs)
    Assert ($powershellRun.processStarted -and $powershellRun.exitCode -eq 7 -and $powershellRun.stdout -like '*appx route*') "A PowerShell (Appx-style) remover starts suspended, resumes and reports its exit code and output ($($powershellRun.exitCode) $($powershellRun.startError))"
    $manifest=Join-Path $tempRoot 'require-administrator.manifest'
    Set-Content -LiteralPath $manifest -Encoding UTF8 -Value '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0"><trustInfo xmlns="urn:schemas-microsoft-com:asm.v3"><security><requestedPrivileges><requestedExecutionLevel level="requireAdministrator" uiAccess="false"/></requestedPrivileges></security></trustInfo></assembly>'
    $adminExe=Join-Path $tempRoot 'Roo Industries Admin Remover.exe'
    $adminSource=Join-Path $tempRoot 'admin remover.cs'
    Set-Content -LiteralPath $adminSource -Encoding UTF8 -Value 'public static class RooIndustriesAdminRemover { public static int Main() { return 3; } }'
    & (Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'csc.exe') /nologo /target:exe "/win32manifest:$manifest" "/out:$adminExe" "$adminSource" | Out-Null
    $adminRun=Invoke-RooIndustriesObservedRemover $adminExe '' $tempRoot 30 $null (Get-RooIndustriesUninstallCommandLine $adminExe '')
    Assert ($adminRun.processStarted -and $adminRun.exitCode -eq 3) "A remover whose manifest requires administrator starts from the elevated host ($($adminRun.exitCode) $($adminRun.startError))"
    $msiexec=Join-Path ([Environment]::SystemDirectory) 'msiexec.exe'
    $msiArgs='/x {00000000-1111-2222-3333-444444444444} /qn /norestart'
    $msiRun=Invoke-RooIndustriesObservedRemover $msiexec $msiArgs $tempRoot 60 $null (Get-RooIndustriesUninstallCommandLine $msiexec $msiArgs)
    Assert ($msiRun.processStarted -and $msiRun.exitCode -eq 1605) "msiexec starts suspended, resumes and reports an unknown product ($($msiRun.exitCode) $($msiRun.startError))"
    $rootProcess.Kill(); Assert ($rootProcess.WaitForExit(10000)) 'Disposable hung remover is explicitly stopped and its exit verified'
    $second=New-HandoffCase 'after-stale-claim' 'handoff'; $secondArgs=$second.args
    $afterStale=Read-Result (& $applyScript @secondArgs)
    Assert ($afterStale.status -eq 'cleanup-review-required' -and (Test-Path -LiteralPath ($second.remover+'.done')) -and -not (Test-Path -LiteralPath $claimPath)) 'An exited earlier remover no longer blocks the app and a completed removal releases its claim'
    foreach ($scenario in @('changed-command-line','missing-command-line')) {
        $case=New-HandoffCase $scenario 'handoff'; $a=$case.args
        if ($scenario -eq 'changed-command-line') { $case.official.commands[0].commandLine = $case.official.commands[0].commandLine + ' /extra' } else { $case.official.commands[0].commandLine = $null }
        Refresh-Hashes $case
        $result=Read-Result (& $applyScript @a)
        Assert ($result.status -eq 'blocked' -and @($result.gates | Where-Object { $_.gateId -eq 'reviewed-command-line' -and $_.blocking }).Count -eq 1 -and -not (Test-Path -LiteralPath ($case.remover+'.launches')) -and -not (Test-Path $a.RollbackManifestPath)) "A remover whose command differs from the reviewed command ($scenario) never launches"
    }
    foreach ($scenario in @('swapped-remover','missing-remover-hash')) {
        $case=New-Case $scenario; $a=$case.args
        $ownExe=Join-Path $case.root 'Roo Industries Own Remover.exe'; Copy-Item -LiteralPath $handoffExe -Destination $ownExe
        $case.remover=Join-Path $case.root 'remover state'
        Set-Remover $case $ownExe @($case.remover, 'handoff')
        if ($scenario -eq 'swapped-remover') { [IO.File]::AppendAllText($ownExe, 'swapped after review') } else { $case.official.commands[0].executableSha256 = $null; Refresh-Hashes $case }
        $result=Read-Result (& $applyScript @a)
        Assert ($result.status -eq 'blocked' -and @($result.gates | Where-Object { $_.gateId -eq 'reviewed-executable-unchanged' -and $_.blocking }).Count -eq 1 -and -not (Test-Path -LiteralPath ($case.remover+'.launches')) -and -not (Test-Path $a.RollbackManifestPath)) "A remover file that no longer matches its reviewed hash ($scenario) never launches"
    }
    $case=New-HandoffCase 'fixture-root-without-switch' 'handoff'; $a=$case.args; $a.Remove('AllowFixtureClaims')
    $result=Read-Result (& $applyScript @a)
    Assert ($result.status -eq 'failed' -and -not (Test-Path -LiteralPath ($case.remover+'.launches')) -and -not (Test-Path $a.RollbackManifestPath)) 'A fixture claim root is refused unless the validation switch is passed'
    $case=New-Case 'remover-in-another-fixture'; $a=$case.args
    $foreign=Join-Path $case.root 'roo-industries-other-remover'; New-RooIndustriesFixtureFolder $foreign
    $foreignExe=Join-Path $foreign 'Roo Industries Other Remover.exe'; Copy-Item -LiteralPath $handoffExe -Destination $foreignExe
    $case.remover=Join-Path $case.root 'remover state'
    Set-Remover $case $foreignExe @($case.remover, 'handoff')
    $result=Read-Result (& $applyScript @a)
    Assert ($result.status -eq 'failed' -and $result.dryRun -and $result.errors[0].message -like '*remover from another test fixture*' -and -not (Test-Path -LiteralPath ($case.remover+'.launches')) -and -not (Test-Path $a.RollbackManifestPath) -and (Test-Path $case.targets[1])) 'A test fixture cleanup never starts a remover from another test fixture'
    [IO.Directory]::CreateDirectory($outsideRoot)|Out-Null; $plainExe=Join-Path $outsideRoot 'Roo Industries Plain Remover.exe'; Copy-Item -LiteralPath $handoffExe -Destination $plainExe
    Set-Remover $case $plainExe @($case.remover, 'handoff')
    foreach ($name in @('FixtureRoot','AllowFixtureClaims','ConfirmApply','UserApproved','AllowRealSystemExecution')) { $a.Remove($name) }
    $a.ExecutorMode='Preview'
    $plain=Read-Result (& $applyScript @a)
    Assert ($plain.status -eq 'preview' -and @($plain.errors).Count -eq 0 -and -not (Test-Path -LiteralPath ($case.remover+'.launches'))) 'A test fixture cleanup still offers an approved remover that sits outside every test fixture'
    $killBeforeRecord=@'
Import-Module Microsoft.PowerShell.Management
function global:Get-ItemProperty {
    [CmdletBinding()] param([string]$LiteralPath, [string[]]$Name)
    if ($Name -contains 'BootId') { [Diagnostics.Process]::GetCurrentProcess().Kill() }
    Microsoft.PowerShell.Management\Get-ItemProperty @PSBoundParameters
}
'@
    $killAfterRecord=@'
Import-Module Microsoft.PowerShell.Utility
function global:Start-Sleep {
    [CmdletBinding()] param([int]$Seconds, [int]$Milliseconds)
    if ($Milliseconds -eq 250) { [Diagnostics.Process]::GetCurrentProcess().Kill() }
    Microsoft.PowerShell.Utility\Start-Sleep @PSBoundParameters
}
'@
    $case=New-HandoffCase 'host-killed-before-record' 'hang'; $a=$case.args
    [void](Invoke-ChildApply $a $killBeforeRecord $case.root)
    $settle=[DateTime]::UtcNow.AddSeconds(10)
    while (@(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($case.remover) }).Count -gt 0 -and [DateTime]::UtcNow -lt $settle) { Start-Sleep -Milliseconds 100 }
    Start-Sleep -Seconds 1
    $unrecordedClaim=if (Test-Path -LiteralPath $claimPath) { (Read-RooIndustriesOperationJson $claimPath).data } else { $null }
    $leftBehind=@(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($case.remover) }).Count
    Assert (-not (Test-Path -LiteralPath ($case.remover+'.launches')) -and $leftBehind -eq 0 -and $null -ne $unrecordedClaim -and $null -eq $unrecordedClaim.invocation) "A leftover run killed before it records its remover leaves a remover that never ran ($leftBehind left)"
    $afterKilled=New-HandoffCase 'after-host-killed-before-record' 'handoff'; $afterArgs=$afterKilled.args
    $clearedKilled=Read-Result (& $applyScript @afterArgs)
    Assert ($clearedKilled.status -eq 'cleanup-review-required' -and (Test-Path -LiteralPath ($afterKilled.remover+'.done')) -and -not (Test-Path -LiteralPath $claimPath)) 'The next leftover run clears a claim whose remover never ran'
    $case=New-HandoffCase 'remover-outlives-host' 'hang'; $a=$case.args; $a.TimeoutSeconds=3
    $piped=Measure-PipedChildApply $a $case.root 40
    $outlivingClaim=if (Test-Path -LiteralPath $claimPath) { (Read-RooIndustriesOperationJson $claimPath).data } else { $null }
    if ($null -ne $outlivingClaim -and [int]$outlivingClaim.invocation.processId -gt 0) { Stop-Process -Id ([int]$outlivingClaim.invocation.processId) -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $claimPath) { Remove-Item -LiteralPath $claimPath -Force }
    Assert ($piped.finished -and $piped.seconds -lt 35 -and $null -ne $outlivingClaim) "The host's own output ends when the host exits, even while its remover keeps running ($([math]::Round($piped.seconds,1)) s)"
    $case=New-HandoffCase 'untracked-pipe-holder' 'pipe-holder'; $a=$case.args
    $holderRun=Read-Result (& $applyScript @a)
    $holderClaim=Test-Path -LiteralPath $claimPath
    foreach ($holder in @(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($case.root, [StringComparison]::OrdinalIgnoreCase) })) { Stop-Process -Id $holder.ProcessId -Force -ErrorAction SilentlyContinue }
    if ($holderClaim) { Remove-Item -LiteralPath $claimPath -Force }
    Assert ($holderRun.status -eq 'needs-reconciliation' -and $holderClaim -and -not $holderRun.summary.officialRunnerCompleted) "A remover whose untracked child still holds its output keeps its claim and needs checking ($($holderRun.status))"
    $treeSource=Join-Path $PSScriptRoot '..\native\ProcessOutput\RooIndustriesProcessTree.cs'
    $case=New-HandoffCase 'host-killed-before-resume' 'hang'; $a=$case.args
    $killBeforeResume="Add-Type -Path '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($treeSource))'`n[RooIndustries.Optimization.ProcessOutput.Launch]::AfterJobReleaseForTests=[Action]{ [Diagnostics.Process]::GetCurrentProcess().Kill() }"
    [void](Invoke-ChildApply $a $killBeforeResume $case.root)
    $suspendedClaim=if (Test-Path -LiteralPath $claimPath) { (Read-RooIndustriesOperationJson $claimPath).data } else { $null }
    Import-RooIndustriesBulkProcessTypes
    [RooIndustries.Optimization.ProcessOutput.Tree]::NeverRanGraceSeconds=1
    Start-Sleep -Seconds 2
    try {
        $afterSuspended=New-HandoffCase 'after-suspended-remover' 'handoff'; $afterArgs=$afterSuspended.args
        $clearedSuspended=Read-Result (& $applyScript @afterArgs)
    } finally { [RooIndustries.Optimization.ProcessOutput.Tree]::NeverRanGraceSeconds=60 }
    $suspendedLeft=@(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($case.remover) })
    foreach ($orphan in $suspendedLeft) { Stop-Process -Id $orphan.ProcessId -Force -ErrorAction SilentlyContinue }
    Assert ($null -ne $suspendedClaim -and [int]$suspendedClaim.invocation.processId -gt 0 -and -not $suspendedClaim.launchConfirmed) 'A remover recorded but never resumed is claimed as not yet confirmed'
    Assert (-not (Test-Path -LiteralPath ($case.remover+'.launches')) -and $suspendedLeft.Count -eq 0 -and $clearedSuspended.status -eq 'cleanup-review-required' -and -not (Test-Path -LiteralPath $claimPath)) "A recorded remover that never ran is ended and its claim cleared by the next run ($($suspendedLeft.Count) left, $($clearedSuspended.status))"
    $case=New-HandoffCase 'resume-fails' 'hang'; $a=$case.args
    $failResume="Add-Type -Path '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($treeSource))'`n[RooIndustries.Optimization.ProcessOutput.Launch]::SimulateResumeFailureForTests=[Func[bool]]{ `$true }"
    $resumeOutput=Invoke-ChildApply $a $failResume $case.root
    Start-Sleep -Seconds 1
    $resumeLeft=@(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($case.remover) })
    foreach ($orphan in $resumeLeft) { Stop-Process -Id $orphan.ProcessId -Force -ErrorAction SilentlyContinue }
    Assert (-not (Test-Path -LiteralPath ($case.remover+'.launches')) -and $resumeLeft.Count -eq 0 -and -not (Test-Path -LiteralPath $claimPath) -and (($resumeOutput -join ' ') -like '*The remover could not be started*')) "A remover that fails to resume is ended before it runs and reported as not started ($($resumeLeft.Count) left)"
    $case=New-HandoffCase 'host-killed-after-create' 'hang'; $a=$case.args
    $treeSource=Join-Path $PSScriptRoot '..\native\ProcessOutput\RooIndustriesProcessTree.cs'
    $killAfterCreate="Add-Type -Path '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($treeSource))'`n[RooIndustries.Optimization.ProcessOutput.Launch]::AfterCreateForTests=[Action]{ [Diagnostics.Process]::GetCurrentProcess().Kill() }"
    [void](Invoke-ChildApply $a $killAfterCreate $case.root)
    $settle=[DateTime]::UtcNow.AddSeconds(10)
    while (@(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($case.remover) }).Count -gt 0 -and [DateTime]::UtcNow -lt $settle) { Start-Sleep -Milliseconds 100 }
    $orphans=@(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($case.remover) })
    foreach ($orphan in $orphans) { Stop-Process -Id $orphan.ProcessId -Force -ErrorAction SilentlyContinue }
    Assert (-not (Test-Path -LiteralPath ($case.remover+'.launches')) -and $orphans.Count -eq 0) "A host killed right after creating the suspended remover leaves no remover process behind ($($orphans.Count) left)"
    $case=New-HandoffCase 'host-killed-after-record' 'hang'; $a=$case.args
    [void](Invoke-ChildApply $a $killAfterRecord $case.root)
    $launchDeadline=[DateTime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath ($case.remover+'.launches')) -and [DateTime]::UtcNow -lt $launchDeadline) { Start-Sleep -Milliseconds 100 }
    $recordedClaim=if (Test-Path -LiteralPath $claimPath) { (Read-RooIndustriesOperationJson $claimPath).data } else { $null }
    Assert ($null -ne $recordedClaim -and [int]$recordedClaim.invocation.processId -gt 0 -and (Test-Path -LiteralPath ($case.remover+'.launches'))) 'A leftover run killed after it records its remover leaves that remover running and recorded'
    $blockedCase=New-HandoffCase 'while-recorded-remover-runs' 'handoff'; $blockedArgs=$blockedCase.args
    $refused=Read-Result (& $applyScript @blockedArgs)
    Assert ($refused.status -eq 'failed' -and -not (Test-Path -LiteralPath ($blockedCase.remover+'.launches')) -and (Test-Path -LiteralPath $claimPath)) 'Another removal is refused while the recorded remover from a killed run is alive'
    $recordedProcess=[Diagnostics.Process]::GetProcessById([int]$recordedClaim.invocation.processId)
    $recordedProcess.Kill(); Assert ($recordedProcess.WaitForExit(10000)) 'Disposable recorded remover is explicitly stopped and its exit verified'
    $afterRecorded=New-HandoffCase 'after-recorded-remover' 'handoff'; $afterArgs=$afterRecorded.args
    $clearedRecorded=Read-Result (& $applyScript @afterArgs)
    Assert ($clearedRecorded.status -eq 'cleanup-review-required' -and (Test-Path -LiteralPath ($afterRecorded.remover+'.done')) -and -not (Test-Path -LiteralPath $claimPath)) 'Once the recorded remover has exited, a later removal clears its claim'
    $powershellExe=Join-Path $PSHOME 'powershell.exe'
    Write-RooIndustriesOperationJson ([pscustomobject]@{ kind='cleanup-apply'; appId='fixture:app'; executable=$powershellExe; claimedAtUtc=(Get-RooIndustriesUtcStamp); launchConfirmed=$false; invocation=$null }) $claimPath
    $unrelatedStart=[Diagnostics.ProcessStartInfo]::new($powershellExe, '-NoProfile -Command Start-Sleep -Seconds 60'); $unrelatedStart.UseShellExecute=$false; $unrelatedStart.CreateNoWindow=$true
    $unrelated=[Diagnostics.Process]::Start($unrelatedStart)
    try {
        $case=New-HandoffCase 'appx-style-claim' 'handoff'; $a=$case.args
        $appxCleared=Read-Result (& $applyScript @a)
    } finally { if (-not $unrelated.HasExited) { $unrelated.Kill() }; [void]$unrelated.WaitForExit(10000) }
    Assert ($appxCleared.status -eq 'cleanup-review-required' -and (Test-Path -LiteralPath ($case.remover+'.done')) -and -not (Test-Path -LiteralPath $claimPath)) 'A claim with no recorded remover is cleared even while an unrelated powershell.exe runs'
    $case=New-Case 'self-deleting-remover'; $a=$case.args
    $ownExe=Join-Path $case.root 'Roo Industries Self Deleting Remover.exe'; Copy-Item -LiteralPath $handoffExe -Destination $ownExe
    $case.remover=Join-Path $case.root 'remover state'
    Set-Remover $case $ownExe @($case.remover, 'self-delete')
    $firstRun=Read-Result (& $applyScript @a)
    $replayRun=Read-Result (& $applyScript @a)
    Assert ($firstRun.status -eq 'cleanup-review-required' -and -not (Test-Path -LiteralPath $ownExe) -and $replayRun.status -eq 'cleanup-review-required' -and $replayRun.executionReused -and @(Get-Content -LiteralPath ($case.remover+'.launches')).Count -eq 1) "Replaying a finished run whose remover deleted itself returns the recorded result ($($firstRun.status), $($replayRun.status))"
    $case=New-HandoffCase 'remover-with-outside-leftover' 'handoff'; $a=$case.args
    $outsideLeftover=Join-Path $outsideRoot 'leftover.txt'; [IO.Directory]::CreateDirectory($outsideRoot)|Out-Null; Set-Content -LiteralPath $outsideLeftover 'outside leftover'
    $case.manifest.items+=@{itemId='outside'; type='file'; target=$outsideLeftover; protected=$false}; $a.ExactTargetAllowlist+=$outsideLeftover; Refresh-Hashes $case
    $outsideRun=Read-Result (& $applyScript @a)
    Assert ($outsideRun.status -eq 'cleanup-review-required' -and (Test-Path -LiteralPath ($case.remover+'.done')) -and (Get-Content -LiteralPath $outsideLeftover -Raw).Trim() -eq 'outside leftover') "A fixture remover still runs beside a reviewed leftover outside the fixture, and that leftover is never deleted ($($outsideRun.status))"
    $case=New-Case 'linked-remover'; $a=$case.args
    $realDir=Join-Path $case.root 'real remover'; $linkDir=Join-Path $case.root 'linked remover'
    New-Item -ItemType Directory -Path $realDir | Out-Null
    Copy-Item -LiteralPath $handoffExe -Destination (Join-Path $realDir 'remover.exe')
    cmd.exe /c mklink /J "$linkDir" "$realDir" | Out-Null
    $case.remover=Join-Path $case.root 'remover state'
    Set-Remover $case (Join-Path $linkDir 'remover.exe') @($case.remover, 'handoff')
    foreach ($name in @('FixtureRoot','AllowFixtureClaims','ConfirmApply','UserApproved','AllowRealSystemExecution')) { $a.Remove($name) }
    $a.ExecutorMode='Preview'; $a.DataRoot=Join-Path $outsideRoot 'data'
    $linked=Read-Result (& $applyScript @a)
    Assert ((Test-Path -LiteralPath $linkDir) -and $linked.status -eq 'preview' -and @($linked.gates | Where-Object { $_.gateId -eq 'reviewed-executable-unchanged' -and $_.blocking }).Count -eq 1 -and -not (Test-Path -LiteralPath ($case.remover+'.launches'))) 'A remover reached through a junction fails its review gate'
    cmd.exe /c rmdir "$linkDir" | Out-Null
    $case=New-Case 'swapped-inside-lease'; $a=$case.args
    $ownExe=Join-Path $case.root 'Roo Industries Swapped Remover.exe'; Copy-Item -LiteralPath $handoffExe -Destination $ownExe
    $case.remover=Join-Path $case.root 'remover state'
    Set-Remover $case $ownExe @($case.remover, 'handoff')
    $swapPrelude=@'
Import-Module Microsoft.PowerShell.Utility
function global:Get-FileHash {
    [CmdletBinding()] param([string]$LiteralPath, [string]$Algorithm)
    $value = Microsoft.PowerShell.Utility\Get-FileHash @PSBoundParameters
    if ($LiteralPath -like '*Roo Industries Swapped Remover.exe') { [IO.File]::AppendAllText($LiteralPath, 'swapped after the gate') }
    return $value
}
'@
    $swappedOutput=Invoke-ChildApply $a $swapPrelude $case.root
    if (-not ((($swappedOutput -join ' ') -like '*changed after review*'))) { Write-Host ('swap output: launched=' + (Test-Path -LiteralPath ($case.remover+'.launches')) + ' claim=' + (Test-Path -LiteralPath $claimPath) + ' ' + (($swappedOutput -join ' ') -replace '\s+',' ')) }
    Assert (-not (Test-Path -LiteralPath ($case.remover+'.launches')) -and -not (Test-Path -LiteralPath $claimPath) -and (($swappedOutput -join ' ') -like '*changed after review*')) 'A remover swapped after the review gate but before launch is caught by the locked re-hash'
    $case=New-HandoffCase 'capture-dispose-throws' 'hang'; $a=$case.args; $a.TimeoutSeconds=3
    $capturePrelude=@'
Add-Type -TypeDefinition 'namespace RooIndustries.Optimization.ProcessOutput { public sealed class Capture : System.IDisposable { public Capture(System.IO.Stream stdout, System.IO.Stream stderr, int limit) {} public bool Complete(int timeout) { return true; } public string Stdout { get { return ""; } } public string Stderr { get { return ""; } } public bool Truncated { get { return false; } } public void Dispose() { throw new System.InvalidOperationException("Simulated failure while closing output."); } } }'
'@
    $captureOutput=Invoke-ChildApply $a $capturePrelude $case.root
    $keptClaim=if (Test-Path -LiteralPath $claimPath) { (Read-RooIndustriesOperationJson $claimPath).data } else { $null }
    Assert ($null -ne $keptClaim -and [int]$keptClaim.invocation.processId -gt 0 -and (($captureOutput -join ' ') -like '*Simulated failure while closing output*')) 'A failure after the remover started keeps its claim'
    $capturedProcess=[Diagnostics.Process]::GetProcessById([int]$keptClaim.invocation.processId)
    $capturedProcess.Kill(); Assert ($capturedProcess.WaitForExit(10000)) 'Disposable remover from the output-failure run is stopped and its exit verified'
    Remove-Item -LiteralPath $claimPath -Force
    $case=New-Case 'real-remover-with-fixture-claims'; $a=$case.args
    $case.remover=Join-Path $case.root 'remover state'
    $whoami=Join-Path ([Environment]::SystemDirectory) 'whoami.exe'
    Set-Remover $case $whoami @()
    $realRemover=Read-Result (& $applyScript @a)
    Assert ($realRemover.status -eq 'failed' -and @($realRemover.executionSequence).Count -eq 0 -and -not (Test-Path $a.RollbackManifestPath)) 'Fixture claims are refused for a remover outside the fixture root'
    $case=New-Case 'linked-inside-lease'; $a=$case.args
    $binDir=Join-Path $case.root 'bin'; New-Item -ItemType Directory -Path $binDir | Out-Null
    Copy-Item -LiteralPath $handoffExe -Destination (Join-Path $binDir 'remover.exe')
    $case.remover=Join-Path $case.root 'remover state'
    Set-Remover $case (Join-Path $binDir 'remover.exe') @($case.remover, 'handoff')
    $linkPrelude=@'
Import-Module Microsoft.PowerShell.Management
function global:Test-Path {
    [CmdletBinding()] param([Parameter(Position=0)][string[]]$Path, [string[]]$LiteralPath, [Microsoft.PowerShell.Commands.TestPathType]$PathType)
    if ("$LiteralPath" -like '*\.removal-claims\*' -and -not $global:RooIndustriesLinked) {
        $global:RooIndustriesLinked = $true
        $bin = Join-Path (Split-Path (Split-Path "$LiteralPath" -Parent) -Parent) 'linked-inside-lease\bin'
        [IO.Directory]::Move($bin, $bin + '-real')
        cmd.exe /c mklink /J "$bin" "$bin-real" | Out-Null
    }
    Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
}
'@
    $linkedOutput=Invoke-ChildApply $a $linkPrelude $case.root
    $linkedJunction=(Get-Item -LiteralPath $binDir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint
    cmd.exe /c rmdir "$binDir" | Out-Null
    Assert ($linkedJunction -and -not (Test-Path -LiteralPath ($case.remover+'.launches')) -and -not (Test-Path -LiteralPath $claimPath) -and (($linkedOutput -join ' ') -like '*reached through a link*')) 'A remover path that becomes a link after the review gate is refused inside the launch lease'
    $waitShell=[powershell]::Create()
    [void]$waitShell.AddScript(". '" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent((Join-Path $PSScriptRoot 'BulkUninstall.Common.ps1')) + "'`n" + '$tree=[pscustomobject]@{Count=1}; $tree | Add-Member ScriptMethod Refresh { $this.Count++ }; $tree | Add-Member ScriptMethod Live { ,@() }; Wait-RooIndustriesRemoverTree ([pscustomobject]@{Id=0;HasExited=$true}) $tree 2 $null; $tree.Count')
    $waitWatch=[Diagnostics.Stopwatch]::StartNew()
    $waitHandle=$waitShell.BeginInvoke()
    $waitFinished=$waitHandle.AsyncWaitHandle.WaitOne(30000)
    $waitWatch.Stop()
    $waitResult=@(if ($waitFinished) { $waitShell.EndInvoke($waitHandle) } else { $waitShell.Stop() })
    $waitShell.Dispose()
    $refreshes=if ($waitResult.Count -eq 2) { [int]$waitResult[1] - 1 } else { -1 }
    Assert ($waitFinished -and $waitWatch.Elapsed.TotalSeconds -lt 10 -and $waitResult.Count -eq 2 -and -not $waitResult[0].completed -and -not $waitResult[0].rootRunning -and $refreshes -ge 1 -and $refreshes -le 30) "A remover tree whose helpers keep appearing and exiting returns at its 2 s deadline after a paced number of refreshes ($([math]::Round($waitWatch.Elapsed.TotalSeconds,1)) s, $refreshes refreshes)"
    $refreshScript=Join-Path $tempRoot 'refresh limit.ps1'
    Set-Content -LiteralPath $refreshScript -Encoding UTF8 -Value @'
param([string]$TreeSource, [string]$Executable, [string]$State)
$ErrorActionPreference = 'Stop'
Add-Type -Path $TreeSource
Add-Type -TypeDefinition 'public static class RooIndustriesRefreshPasses {
    public static int Count;
    public static readonly System.Func<bool> Hook = Next;
    private static bool Next() { System.Threading.Interlocked.Increment(ref Count); return true; }
}'
$launch = [RooIndustries.Optimization.ProcessOutput.Launch]::Suspended($Executable, ('"' + $State + '" noop'), $null)
try {
    $tree = [RooIndustries.Optimization.ProcessOutput.Tree]::new($launch)
    try {
        [RooIndustries.Optimization.ProcessOutput.Tree]::SimulateNewMemberForTests = [RooIndustriesRefreshPasses]::Hook
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $tree.Refresh()
        $seconds = $watch.Elapsed.TotalSeconds.ToString([Globalization.CultureInfo]::InvariantCulture)
        $seconds + ' ' + [RooIndustriesRefreshPasses]::Count
    } finally { $tree.Dispose() }
} finally {
    $launch.Resume()
    $launch.Dispose()
}
'@
    $refreshArguments='-NoProfile -ExecutionPolicy Bypass -File "' + $refreshScript + '"'
    $refreshArguments+=' -TreeSource "' + $treeSource + '"'
    $refreshArguments+=' -Executable "' + $handoffExe + '" -State "' + (Join-Path $tempRoot 'refresh limit') + '"'
    $refreshStart=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'), $refreshArguments)
    $refreshStart.UseShellExecute=$false
    $refreshStart.CreateNoWindow=$true
    $refreshStart.RedirectStandardOutput=$true
    $refreshStart.RedirectStandardError=$true
    $refreshChild=[Diagnostics.Process]::Start($refreshStart)
    try {
        $refreshOut=$refreshChild.StandardOutput.ReadToEndAsync()
        $refreshErr=$refreshChild.StandardError.ReadToEndAsync()
        $refreshReturned=$refreshChild.WaitForExit(15000)
        if (-not $refreshReturned) {
            $refreshChild.Kill()
            [void]$refreshChild.WaitForExit(10000)
        }
        $refreshRead=[Threading.Tasks.Task]::WaitAll(@($refreshOut, $refreshErr), 10000)
        $refreshExit=if ($refreshReturned) { $refreshChild.ExitCode } else { $null }
    } finally { $refreshChild.Dispose() }
    $refreshText=if ($refreshRead) { $refreshOut.Result.Trim() } else { '' }
    $refreshErrors=if ($refreshRead) { $refreshErr.Result.Trim() } else { 'output not read' }
    $refreshValues=@($refreshText -split ' ')
    $invariant=[Globalization.CultureInfo]::InvariantCulture
    $refreshSeconds=if ($refreshValues.Count -eq 2) { [double]::Parse($refreshValues[0], $invariant) } else { -1 }
    $refreshPasses=if ($refreshValues.Count -eq 2) { [int]$refreshValues[1] } else { -1 }
    $refreshClean=$refreshReturned -and $refreshExit -eq 0 -and -not $refreshErrors
    $refreshLimited=$refreshClean -and $refreshPasses -ge 5 -and $refreshSeconds -ge 1.9 -and $refreshSeconds -lt 2.5
    $refreshNote="$([math]::Round($refreshSeconds,2)) s, $refreshPasses passes"
    if (-not $refreshReturned) { $refreshNote='did not return in 15 s' }
    if ($refreshErrors) { $refreshNote+=", errors: $refreshErrors" }
    Assert $refreshLimited "One tree refresh that finds a new member on every pass stops at its 2 s limit ($refreshNote)"
    $simulateMember='[RooIndustries.Optimization.ProcessOutput.Tree]::SimulateNewMemberForTests=[Func[bool]]{ $true }'
    $newMemberEachPass="Add-Type -Path '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($treeSource))'`n$simulateMember"
    $case=New-HandoffCase 'endless-helpers' 'spawner' @([DateTime]::UtcNow.AddSeconds(90).Ticks.ToString()); $a=$case.args; $a.TimeoutSeconds=3
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $endless=Read-Result (Invoke-ChildApply $a $newMemberEachPass $case.root)
    $watch.Stop()
    [IO.File]::WriteAllText($case.remover+'.stop','stop')
    Assert ($endless.status -eq 'needs-reconciliation' -and $watch.Elapsed.TotalSeconds -lt 45) "A remover that keeps starting helpers, with a new tree member on every pass, is reported at the timeout instead of refreshing its process tree forever ($([int]$watch.Elapsed.TotalSeconds) s)"
    if (Test-Path -LiteralPath $claimPath) { Remove-Item -LiteralPath $claimPath -Force }
} catch {
    $primaryFailure=$_
    throw
} finally {
    try { Remove-FixtureProtection } catch { Write-Host "FAIL Fixture protection marker cleanup failed: $($_.Exception.Message)" }
    $cleanupFailure=$null
    try { Stop-FixtureProcesses }
    catch {
        $cleanupFailure=$_
        Write-Host "FAIL Fixture process cleanup failed: $($_.Exception.Message)"
    }
    try {
        foreach ($folder in @($tempRoot, $outsideRoot)) { if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction Stop } }
    }
    catch {
        if ($null -eq $cleanupFailure) { $cleanupFailure=$_ }
        Write-Host "FAIL Fixture folder removal failed: $($_.Exception.Message)"
    }
    if ($null -eq $primaryFailure -and $null -ne $cleanupFailure) { throw $cleanupFailure }
}
Assert (-not (Test-Path -LiteralPath ('HKLM:\' + $markerKey))) 'Restore tests remove the fixture folder protection marker'
$stateRoot=Join-Path $repoRoot 'backend\state'
Assert ((-not (Test-Path $stateRoot)) -or @(Get-ChildItem $stateRoot -Force -Recurse).Count -eq 0) 'backend/state remains empty'
