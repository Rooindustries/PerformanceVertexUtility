. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
$script:RooIndustriesGovernorManaged='Managed by the governor'
$script:RooIndustriesGovernorOwnership=$null
$script:RooIndustriesGovernorOwnershipFailedAtUtc=[DateTime]::MinValue
$script:RooIndustriesGovernorOwnershipLoggedAtUtc=[DateTime]::MinValue
$script:RooIndustriesGovernorDamagedLoggedAtUtc=[DateTime]::MinValue
$script:RooIndustriesGovernorAllControls=@('cpuPriority','affinity','cpuSets','ioPriority','gpuPriority','memoryPriority','executionQoS','priorityBoost')
$script:RooIndustriesProcessOperationPreview=$null

$script:RooIndustriesGovernorLogExceptions=@('Other','IOException','FileNotFoundException','DirectoryNotFoundException','PathTooLongException','DriveNotFoundException','EndOfStreamException',
    'UnauthorizedAccessException','InvalidDataException','JsonException','InvalidOperationException','ArgumentException','ArgumentNullException',
    'ArgumentOutOfRangeException','FormatException','NotSupportedException','TimeoutException','OverflowException','Win32Exception','COMException',
    'ObjectDisposedException','OperationCanceledException','KeyNotFoundException','NullReferenceException','OutOfMemoryException','AbandonedMutexException')
$script:RooIndustriesGovernorLogReasons=@('UnsupportedVersion','OtherOwner','OutsideOperations','MixedOperations','UnknownControl','UnknownStatus','NoUserSid','EmptyDocument','DuplicateMember','NameMismatch',
    'IncompleteRule','OpaqueCpuSets','NoAffinityTopology','RealtimeCpuPriority','RealtimeGpuPriority','NoQosState','UnknownPowerBits','DefaultWithSelector','UnknownSelection',
    'NoSelectionTopology','NoProcessors','RepeatedProcessor','ProcessorsWithoutLogical','SelectionPlacement','NoEnabledState','InvalidCpuPriority','NoAffinity','ZeroAffinity',
    'NoCpuSets','RepeatedCpuSet','IoPriorityRange','GpuPriorityRange','MemoryPriorityRange','StillFinishing','ReviewedBytesChanged','IncompleteSessionState','SessionSourceChanged',
    'NoSessionIdentity','IncompleteSessionPreview','UnknownSessionControl','UnsupportedGameImage','LauncherDefaultsDisagree','LauncherDefaultsChanged','IdentityChanged',
    'NoLaunchFileName','LaunchIoPriorityRange','LaunchMemoryPriorityRange','NoAffinityEvidence','AffinityOutsideGroup','LauncherPathEscaped','NoGameIdentity',
    'IncompleteGameFields','UnreviewedControl','OriginalUnknown','NoApplyReadback','RecoveryPathEscaped','StatusDisagrees','SnapshotFailed',
    'TemporaryReplaced','PrivilegeNotRestored')

function New-RooIndustriesGovernorProblem([string]$Message,[string]$Reason) {
    $problem=[IO.InvalidDataException]::new($Message)
    $problem.Data['GovernorReason']=$Reason
    return $problem
}

function ConvertTo-RooIndustriesGovernorFailure([Exception]$Exception) {
    while($Exception -is [Management.Automation.MethodInvocationException] -and $Exception.InnerException){$Exception=$Exception.InnerException}
    $reason=$null
    for($tagged=$Exception;$tagged -and -not $reason;$tagged=$tagged.InnerException){if($tagged.Data['GovernorReason'] -cin $script:RooIndustriesGovernorLogReasons){$reason=$tagged.Data['GovernorReason']}}
    for($inner=$Exception.InnerException;$inner;$inner=$inner.InnerException){if($inner -is [IO.IOException] -or $inner -is [UnauthorizedAccessException] -or $inner -is [ComponentModel.Win32Exception]){$Exception=$inner}}
    $type=$Exception.GetType()
    while($type.Name -cnotin $script:RooIndustriesGovernorLogExceptions -and $type.BaseType){$type=$type.BaseType}
    $failure=[ordered]@{exception=$(if($type.Name -cin $script:RooIndustriesGovernorLogExceptions){$type.Name}else{'Other'});hResult=$Exception.HResult}
    if($Exception -is [ComponentModel.Win32Exception]){$failure.win32Error=$Exception.NativeErrorCode}
    elseif((($Exception.HResult -shr 16) -band 0xFFFF) -eq 0x8007){$failure.win32Error=$Exception.HResult -band 0xFFFF}
    if($reason){$failure.reason=$reason}
    return $failure
}

function Add-RooIndustriesGovernorFailure($Failures,[Exception]$Exception) {
    $failure=ConvertTo-RooIndustriesGovernorFailure $Exception
    $Failures[($failure|ConvertTo-Json -Compress)]=$failure
}

$script:RooIndustriesGovernorLogFile=@'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;
public static class RooIndustriesGovernorLogFile
{
    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle handle, uint[] information);
    [DllImport("kernel32.dll", EntryPoint = "GetFinalPathNameByHandleW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetFinalPathNameByHandle(SafeFileHandle handle, StringBuilder path, uint length, uint flags);
    [DllImport("kernel32.dll", EntryPoint = "GetLongPathNameW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetLongPathName(string path, StringBuilder longPath, uint length);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetKernelObjectSecurity(SafeFileHandle handle, uint information, byte[] descriptor, uint length, out uint needed);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, byte[] information, int length);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern SafeFileHandle ReOpenFile(SafeFileHandle handle, uint access, uint share, uint flags);

    const uint Pin = 0x1 | 0x80 | 0x20000 | 0x100000, Append = Pin | 0x2 | 0x4, Archive = 0x80 | 0x20000 | 0x10000 | 0x100000, FolderFlags = 0x02200000, FileFlags = 0x00200000;
    const int WriteRights = 0xD0156 | 0x10000000 | 0x40000000;
    static readonly string[] TrustedSids = { "S-1-5-32-544", "S-1-5-18", "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464" };

    public static bool Write(string root, string line, string note)
    {
        try
        {
            if (!Directory.Exists(root)) return false;
            var folder = Path.Combine(root, "logs");
            var path = Path.Combine(folder, "governor.log");
            using (var parent = Open(root, Pin, 3, FolderFlags, 3))
            {
                if (!Safe(parent, root, true)) return false;
                Directory.CreateDirectory(folder);
                using (var pinned = Open(folder, Pin, 3, FolderFlags, 3))
                {
                    if (!Safe(pinned, folder, true)) return false;
                    for (var clock = Stopwatch.StartNew(); ; Thread.Sleep(20))
                    {
                        try
                        {
                            var added = Add(path, line, note);
                            if (added.HasValue) return added.Value;
                        }
                        catch (IOException error)
                        {
                            if (error.HResult != unchecked((int)0x80070020) && error.HResult != unchecked((int)0x80070021) || clock.Elapsed.TotalSeconds >= 2) return false;
                        }
                    }
                }
            }
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }

    static bool? Add(string path, string line, string note)
    {
        using (var log = new FileStream(Open(path, Append, 5, FileFlags, 4), FileAccess.ReadWrite))
        {
            if (!Safe(log.SafeFileHandle, path, false)) return false;
            if (log.Length > 256 * 1024 && Rotated(log, path)) return null;
            var text = Saved(path + ".1", line) || Saved(log, line) ? "" : line + "\r\n";
            var lead = "";
            if (log.Length > 0)
            {
                log.Position = log.Length - 1;
                if (log.ReadByte() != '\n') lead = "\r\n";
            }
            var bytes = new UTF8Encoding(false).GetBytes(lead + text + note + "\r\n");
            log.Position = log.Length;
            log.Write(bytes, 0, bytes.Length);
            log.Flush(true);
            return true;
        }
    }

    static bool Saved(string archive, string line)
    {
        try
        {
            using (var stream = new FileStream(Open(archive, Pin, 7, FileFlags, 3), FileAccess.Read))
            {
                return Safe(stream.SafeFileHandle, archive, false) && Saved(stream, line);
            }
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }

    static bool Saved(FileStream stream, string line)
    {
        stream.Position = 0;
        var bytes = new byte[stream.Length];
        for (var read = 0; read < bytes.Length; ) { var count = stream.Read(bytes, read, bytes.Length - read); if (count == 0) break; read += count; }
        return Encoding.UTF8.GetString(bytes).Contains(line + "\r\n");
    }

    static bool Rotated(FileStream log, string path)
    {
        try
        {
            using (var archive = Open(path + ".1", Archive, 0, FileFlags, 4))
            {
                if (!Safe(archive, path + ".1", false) || !SetFileInformationByHandle(archive, 4, new byte[] { 1 }, 1)) return false;
            }
            using (var active = ReOpenFile(log.SafeFileHandle, 0x10000 | 0x100000, 7, 0))
            {
                if (active.IsInvalid) return false;
                var name = Encoding.Unicode.GetBytes(Path.GetFullPath(path + ".1"));
                var offset = IntPtr.Size == 8 ? 20 : 12;
                var rename = new byte[offset + 4 + name.Length];
                BitConverter.GetBytes(name.Length).CopyTo(rename, offset - 4);
                name.CopyTo(rename, offset);
                return SetFileInformationByHandle(active, 3, rename, rename.Length);
            }
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }

    static SafeFileHandle Open(string path, uint access, uint share, uint flags, uint disposition)
    {
        var handle = CreateFile(path, access, share, IntPtr.Zero, disposition, flags, IntPtr.Zero);
        if (!handle.IsInvalid) return handle;
        var code = Marshal.GetLastWin32Error();
        handle.Dispose();
        throw new IOException("The governor log could not be opened.", unchecked((int)0x80070000) | code);
    }

    static bool Safe(SafeFileHandle handle, string path, bool directory)
    {
        var info = new uint[13];
        if (!GetFileInformationByHandle(handle, info) || (info[0] & 0x400) != 0 || ((info[0] & 0x10) != 0) != directory || !directory && info[10] != 1) return false;
        var final = new StringBuilder(1024);
        var named = new StringBuilder(1024);
        var finalLength = GetFinalPathNameByHandle(handle, final, 1024, 0);
        var namedLength = GetLongPathName(path, named, 1024);
        var opened = final.ToString();
        if (opened.StartsWith(@"\\?\", StringComparison.Ordinal) && !opened.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)) opened = opened.Substring(4);
        var expected = namedLength == 0 || namedLength >= 1024 ? path : named.ToString();
        if (finalLength == 0 || finalLength >= 1024 || !string.Equals(opened.TrimEnd('\\'), expected.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase)) return false;
        uint needed;
        GetKernelObjectSecurity(handle, 7, null, 0, out needed);
        if (needed == 0 || needed > 1 << 20) return false;
        var descriptor = new byte[needed];
        if (!GetKernelObjectSecurity(handle, 7, descriptor, needed, out needed)) return false;
        FileSystemSecurity security = directory ? (FileSystemSecurity)new DirectorySecurity() : new FileSecurity();
        security.SetSecurityDescriptorBinaryForm(descriptor);
        if (!Trusted(security.GetOwner(typeof(SecurityIdentifier)))) return false;
        foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
        {
            if (rule.AccessControlType != AccessControlType.Allow || Trusted(rule.IdentityReference)) continue;
            if ((rule.PropagationFlags & PropagationFlags.InheritOnly) != 0 && rule.IdentityReference.Value == "S-1-3-0") continue;
            if (((int)rule.FileSystemRights & WriteRights) != 0) return false;
        }
        return true;
    }

    static bool Trusted(IdentityReference owner)
    {
        return owner != null && Array.IndexOf(TrustedSids, owner.Value) >= 0;
    }
}
'@

function Write-RooIndustriesGovernorOwnershipLog([string]$Kind,$Record) {
    $root=Join-Path (Get-RooIndustriesLocalDataRoot) 'process-rules'
    $line=[DateTime]::UtcNow.ToString('o')+' '+$Kind+': '+($Record|ConvertTo-Json -Compress -Depth 4)
    $failed=[ordered]@{}
    try {
        $repo=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
        $hostDirectory=Join-Path $repo 'backend\bin\optimizer'
        $start=[Diagnostics.ProcessStartInfo]::new((Join-Path $hostDirectory 'Optimizer.Host.exe'),'governor-log -')
        if(-not (Test-Path -LiteralPath (Join-Path $hostDirectory 'hostpolicy.dll'))){
            $start.FileName=Get-RooIndustriesDevelopmentDotNet $hostDirectory $env:ROO_INDUSTRIES_DOTNET_EXE
            $start.Arguments='"'+(Join-Path $hostDirectory 'Optimizer.Host.dll')+'" governor-log -'
        }
        $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardInput=$true;$start.RedirectStandardOutput=$true
        $process=[Diagnostics.Process]::Start($start)
        try {
            $output=$process.StandardOutput.ReadToEndAsync()
            try {
                $bytes=[Text.UTF8Encoding]::new($false).GetBytes((@{schemaVersion=1;repoRoot=$repo;policyRoot=$root;message=$line}|ConvertTo-Json -Compress))
                $process.StandardInput.BaseStream.Write($bytes,0,$bytes.Length);$process.StandardInput.Close()
            } catch {}
            if(-not $process.WaitForExit(10000)){
                try {$process.Kill()} catch {}
                [void]$process.WaitForExit(5000)
                $failed.failure=ConvertTo-RooIndustriesGovernorFailure ([TimeoutException]::new())
            } else {
                $confirmed=$false
                try {$confirmed=$process.ExitCode -eq 0 -and $output.Wait(5000) -and ($output.Result|ConvertFrom-Json).status -ceq 'completed'} catch {}
                if($confirmed){return $true}
                $failed.exitCode=$process.ExitCode
            }
        } finally {$process.Dispose()}
    } catch {$failed.failure=ConvertTo-RooIndustriesGovernorFailure $_.Exception}
    if(-not ('RooIndustriesGovernorLogFile' -as [type])){Add-Type -TypeDefinition $script:RooIndustriesGovernorLogFile}
    return [RooIndustriesGovernorLogFile]::Write($root,$line,[DateTime]::UtcNow.ToString('o')+" The app's log writer did not save a record from a script, so the script saved it: "+($failed|ConvertTo-Json -Compress -Depth 4))
}

function Read-RooIndustriesGovernorJson {
    param([string]$Path,[int]$Budget,[Diagnostics.Stopwatch]$Clock,[bool]$RetryContent=$false)
    while($true){
        $text=$null;$failure=$null;$content=$false
        try {
            $stream=[IO.FileStream]::new($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try {$text=[IO.StreamReader]::new($stream,[Text.UTF8Encoding]::new($false),$true).ReadToEnd()} finally {$stream.Dispose()}
        } catch {
            $failure=$_.Exception
            while($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException){$failure=$failure.InnerException}
        }
        if($null -eq $failure){
            try {
                $data=$text.TrimStart([char]0xfeff)|ConvertFrom-Json -ErrorAction Stop
                if($null -eq $data){throw (New-RooIndustriesGovernorProblem 'The file holds no JSON value.' 'EmptyDocument')}
                return [pscustomobject]@{state='read';data=$data;message=$null;failure=$null;objectRoot=$text.TrimStart([char]0xfeff).TrimStart().StartsWith('{',[StringComparison]::Ordinal)}
            } catch {$failure=$_.Exception;$content=$true}
        }
        if($failure -is [IO.FileNotFoundException] -or $failure -is [IO.DirectoryNotFoundException]){return [pscustomobject]@{state='missing';data=$null;message=$failure.Message;failure=$failure}}
        $expired=$Clock.ElapsedMilliseconds -ge $Budget
        if($content -and (-not $RetryContent -or $expired)){return [pscustomobject]@{state='damaged';data=$null;message=$failure.Message;failure=$failure}}
        if($expired){return [pscustomobject]@{state='unreadable';data=$null;message=$failure.Message;failure=$failure}}
        Start-Sleep -Milliseconds 50
    }
}

function Get-RooIndustriesProcessOperationDirectories {
    param([string]$Path)
    try {
        $attributes = [IO.File]::GetAttributes($Path)
        if (($attributes -band [IO.FileAttributes]::Directory) -eq 0) { throw [IO.InvalidDataException]::new('The saved operations path is not a directory.') }
        foreach ($directory in [IO.Directory]::EnumerateDirectories($Path)) { [IO.DirectoryInfo]::new($directory) }
    } catch {
        $failure = $_.Exception
        while ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
        if ($failure -is [IO.FileNotFoundException] -or $failure -is [IO.DirectoryNotFoundException]) { return }
        throw $failure
    }
}

function New-RooIndustriesDamagedOperation([string]$Path, [string]$Reason) {
    $data = (Get-RooIndustriesLocalDataRoot).TrimEnd([char[]]'\/')
    $shown = if ($Path.StartsWith($data, [StringComparison]::OrdinalIgnoreCase)) { $Path.Substring($data.Length).TrimStart([char[]]'\/') } else { $Path }
    return [IO.InvalidDataException]::new('A saved change file is damaged: ' + $shown + ' (' + $Reason + ').')
}

function Get-RooIndustriesProcessOperationJournals {
    $journals = New-Object System.Collections.Generic.List[string]
    $root = Join-Path (Get-RooIndustriesLocalDataRoot) 'operations'
    foreach ($operation in @(Get-RooIndustriesProcessOperationDirectories $root)) {
        if ($operation.Name -like 'process-*') {
            $journals.Add((Join-Path $operation.FullName 'journal.json')) | Out-Null
        } elseif ($operation.Name -like 'game-session-*') {
            $session = Join-Path $operation.FullName 'session'
            $journals.Add((Join-Path $session 'launcher-journal.json')) | Out-Null
            foreach ($instance in @(Get-RooIndustriesProcessOperationDirectories (Join-Path $session 'games'))) {
                foreach ($field in @(Get-RooIndustriesProcessOperationDirectories $instance.FullName)) {
                    $journals.Add((Join-Path $field.FullName 'journal.json')) | Out-Null
                }
            }
        }
    }
    return @($journals.ToArray())
}

function Read-RooIndustriesProcessOperationReleases {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $releases = New-Object System.Collections.Generic.List[object]
    try { $journals = @(Get-RooIndustriesProcessOperationJournals) } catch { return @() }
    foreach ($path in $journals) {
        try {
            $read = Read-RooIndustriesGovernorJson $path 800 $clock $true
            if ($read.state -ne 'read' -or -not $read.objectRoot -or $read.data -isnot [pscustomobject]) { continue }
            $journal = $read.data
            $identity = if ($journal.preview -is [pscustomobject]) { $journal.preview.identity } else { $null }
            $created = 0L
            if ($identity -isnot [pscustomobject] -or ($identity.processId -isnot [int] -and $identity.processId -isnot [long]) -or
                $identity.creationTimeFileTimeUtc -isnot [string] -or -not [long]::TryParse($identity.creationTimeFileTimeUtc, [ref]$created)) { continue }
            foreach ($change in @(@($journal.changes) | Where-Object { $_ -is [pscustomobject] -and $_.status -ceq 'restored' -and $_.name -is [string] -and $null -ne $_.PSObject.Properties['released'] })) {
                $control = switch -CaseSensitive ($change.name) { 'priorityClass' { 'cpuPriority' } 'affinityMask' { 'affinity' } default { $change.name } }
                foreach ($claim in @($change.released)) {
                    if ($claim -is [pscustomobject] -and $claim.feature -is [string] -and $claim.record -is [string] -and $claim.record) {
                        $releases.Add([pscustomobject]@{ processId = [long]$identity.processId; creationTimeFileTimeUtc = $created; control = $control; feature = $claim.feature; original = $claim.original; record = $claim.record }) | Out-Null
                    }
                }
            }
        } catch { continue }
    }
    return @($releases.ToArray())
}

function Read-RooIndustriesProcessOperationOwnership {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $claims = New-Object System.Collections.Generic.List[object]
    foreach ($path in @(Get-RooIndustriesProcessOperationJournals)) {
        $read = Read-RooIndustriesGovernorJson $path 800 $clock $true
        if ($read.state -eq 'missing') { continue }
        if ($read.state -ne 'read') { throw (New-RooIndustriesDamagedOperation $path ('it could not be read: ' + $read.message)) }
        $journal = $read.data
        if (-not $read.objectRoot -or $journal -isnot [pscustomobject] -or ($journal.schemaVersion -isnot [int] -and $journal.schemaVersion -isnot [long]) -or $journal.schemaVersion -ne 1 -or
            $journal.status -isnot [string] -or $journal.status -cnotin @('applying','applied','needsReconciliation','restored','expired')) {
            throw (New-RooIndustriesDamagedOperation $path 'unknown schema or state')
        }
        if ($journal.status -cin @('restored','expired')) { continue }
        if ($journal.changes -isnot [array] -or $journal.preview -isnot [pscustomobject] -or $journal.preview.identity -isnot [pscustomobject]) {
            throw (New-RooIndustriesDamagedOperation $path 'no complete identity or change list')
        }
        $identity = $journal.preview.identity
        $creation = 0L
        $processId = $identity.processId
        $executable = $identity.executablePath
        if (($processId -isnot [int] -and $processId -isnot [long]) -or $processId -le 0 -or $processId -gt [int]::MaxValue -or
            $identity.creationTimeFileTimeUtc -isnot [string] -or -not [long]::TryParse($identity.creationTimeFileTimeUtc, [ref]$creation) -or $creation -le 0 -or
            $executable -isnot [string] -or [string]::IsNullOrWhiteSpace($executable) -or -not [IO.Path]::IsPathRooted($executable) -or
            ([IO.Path]::DirectorySeparatorChar -eq '\' -and $executable -notmatch '^(?:[A-Za-z]:[\\/]|\\\\[^\\]+\\[^\\]+(?:\\|$))')) {
            throw (New-RooIndustriesDamagedOperation $path 'invalid process identity')
        }
        $attempted = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($change in $journal.changes) {
            if ($change -isnot [pscustomobject] -or $change.name -isnot [string] -or $change.status -isnot [string] -or
                $change.status -cnotin @('pending','unchanged','applyIntent','applied','restoreIntent','restored','leftAsSet')) {
                throw (New-RooIndustriesDamagedOperation $path 'unknown change state')
            }
            $control = switch -CaseSensitive ($change.name) { 'priorityClass' { 'cpuPriority' } 'affinityMask' { 'affinity' } default { $change.name } }
            if ($script:RooIndustriesGovernorAllControls -cnotcontains $control) { throw (New-RooIndustriesDamagedOperation $path 'unknown control') }
            if ($change.status -cin @('applyIntent','applied','restoreIntent') -or ($change.status -ceq 'pending' -and $journal.status -ceq 'applying')) {
                [void]$attempted.Add($control)
            }
        }
        $claims.Add([pscustomobject]@{ processId = [int]$processId; creationTimeFileTimeUtc = $creation; controls = @($attempted) }) | Out-Null
    }
    return [pscustomobject]@{ claims = @($claims.ToArray()); failure = $null }
}

function Get-RooIndustriesProcessOperationControls {
    param([System.Diagnostics.Process]$Process, [switch]$ForPreview)
    if ($null -eq $Process) { throw [IO.InvalidDataException]::new('The live process identity could not be read.') }
    if ($ForPreview) {
        if ($null -eq $script:RooIndustriesProcessOperationPreview) {
            try { $script:RooIndustriesProcessOperationPreview = Read-RooIndustriesProcessOperationOwnership }
            catch { $script:RooIndustriesProcessOperationPreview = [pscustomobject]@{ claims = @(); failure = $_.Exception } }
        }
        $snapshot = $script:RooIndustriesProcessOperationPreview
    } else {
        $snapshot = Read-RooIndustriesProcessOperationOwnership
    }
    if ($null -ne $snapshot.failure) { throw $snapshot.failure }
    $owned = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($claim in $snapshot.claims) {
        if ($claim.processId -ne $Process.Id) { continue }
        $liveCreation = $Process.StartTime.ToUniversalTime().ToFileTimeUtc()
        if ($liveCreation -le 0) { throw [IO.InvalidDataException]::new('The live process identity could not be read.') }
        if ($claim.creationTimeFileTimeUtc -ne $liveCreation) { continue }
        foreach ($control in $claim.controls) { [void]$owned.Add($control) }
    }
    return @($owned)
}

function Get-RooIndustriesGovernorOwnership {
    $now=[DateTime]::UtcNow
    $cached=$script:RooIndustriesGovernorOwnership
    if($null -ne $cached -and ($now-$cached.readAtUtc).TotalMilliseconds -lt 1000 -and ($now-$cached.readAtUtc).TotalMilliseconds -ge 0){return $cached}
    $root=Join-Path (Get-RooIndustriesLocalDataRoot) 'process-rules'
    $sinceFailure=($now-$script:RooIndustriesGovernorOwnershipFailedAtUtc).TotalMilliseconds
    $budget=if($sinceFailure -ge 0 -and $sinceFailure -lt 10000){0}else{800}
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $attempts=0
    while($true){
    $attempts++
    $readAtUtc=[DateTime]::UtcNow
    $rules=New-Object System.Collections.Generic.List[object]
    $instances=New-Object System.Collections.Generic.List[object]
    $damaged=0
    $damagedFailures=[ordered]@{}
    $unreadable=0
    $unreadableFailures=[ordered]@{}
    $unknown=0
    $unknownFailures=[ordered]@{}
    $hostFailure=$null
    $failure=$null
    $hostError=$null
    $folderError=$null
    try {
        $rulesPath=Join-Path $root 'rules'
        if(Test-Path -LiteralPath $rulesPath){
            foreach($file in @(Get-ChildItem -LiteralPath $rulesPath -Filter '*.json' -File)){
                $read=Read-RooIndustriesGovernorJson $file.FullName $budget $clock
                if($read.state -eq 'missing'){continue}
                if($read.state -eq 'unreadable'){$unreadable++;Add-RooIndustriesGovernorFailure $unreadableFailures $read.failure;continue}
                try {
                    if($read.state -ne 'read'){throw $read.failure}
                    $rule=$read.data
                    if($rule.enabled -isnot [bool]){throw (New-RooIndustriesGovernorProblem 'The saved rule has no enabled state.' 'NoEnabledState')}
                    if(-not $rule.enabled){continue}
                    $controls=@($rule.controls.PSObject.Properties|ForEach-Object {$_.Name})
                    if($null -ne $rule.cpuSelection){$controls+='cpuSets'}
                    $rules.Add([pscustomobject]@{matchMode=[string]$rule.matchMode;executablePath=[string]$rule.executablePath;controls=$controls})
                } catch {
                    $damaged++
                    Add-RooIndustriesGovernorFailure $damagedFailures $_.Exception
                }
            }
        }
        $statePath=Join-Path $root 'host.json'
        if(Test-Path -LiteralPath $statePath){
            $hostRead=Read-RooIndustriesGovernorJson $statePath $budget $clock $true
            if($hostRead.state -in @('unreadable','damaged')){$hostFailure=$hostRead.message;$hostError=$hostRead.failure}
            elseif($hostRead.state -eq 'read'){
                try {
                    foreach($instance in @($hostRead.data.instances)){
                        if([string]$instance.status -notin @('applying','active','conflict')){continue}
                        if($instance.PSObject.Properties['field'] -and $instance.field){$fields=@([string]$instance.field)}
                        else {
                            $preview=Read-RooIndustriesGovernorJson ([string]$instance.previewPath) $budget $clock $true
                            if($preview.state -eq 'read'){$fields=@($preview.data.desired.PSObject.Properties|ForEach-Object {$_.Name})}
                            else {$fields=$script:RooIndustriesGovernorAllControls;$unknown++;Add-RooIndustriesGovernorFailure $unknownFailures $preview.failure}
                        }
                        $instances.Add([pscustomobject]@{processId=[int]$instance.process.processId;creationTimeFileTimeUtc=[string]$instance.process.creationTimeFileTimeUtc;controls=$fields})
                    }
                } catch {$hostFailure=if($_.Exception.Message){$_.Exception.Message}else{$_.Exception.GetType().FullName};$hostError=$_.Exception}
            }
        }
    } catch {$failure=if($_.Exception.Message){$_.Exception.Message}else{$_.Exception.GetType().FullName};$folderError=$_.Exception}
    if(-not $failure -or $clock.ElapsedMilliseconds -ge $budget){break}
    Start-Sleep -Milliseconds 50
    }
    $ownership=[pscustomobject]@{readAtUtc=$readAtUtc;rules=@($rules.ToArray());instances=@($instances.ToArray());failure=$failure;hostFailure=$hostFailure}
    $failed=$failure -or $hostFailure -or $unreadable -gt 0 -or $unknown -gt 0
    if($failed){
        $script:RooIndustriesGovernorOwnershipFailedAtUtc=[DateTime]::UtcNow
        $sinceLog=([DateTime]::UtcNow-$script:RooIndustriesGovernorOwnershipLoggedAtUtc).TotalSeconds
        if($sinceLog -lt 0 -or $sinceLog -ge 60){
            $record=[ordered]@{attempts=$attempts;elapsedMs=$clock.ElapsedMilliseconds}
            if($failure){$record.folder=ConvertTo-RooIndustriesGovernorFailure $folderError}
            if($hostFailure){$record.hostState=ConvertTo-RooIndustriesGovernorFailure $hostError}
            $record.previews=$unknown
            $record.previewFailures=@($unknownFailures.Values)
            $record.ruleFiles=$unreadable
            $record.ruleFileFailures=@($unreadableFailures.Values)
            if(Write-RooIndustriesGovernorOwnershipLog 'Could not read the saved rules' $record){$script:RooIndustriesGovernorOwnershipLoggedAtUtc=[DateTime]::UtcNow}}
    }
    if($damaged -gt 0){
        $sinceDamaged=([DateTime]::UtcNow-$script:RooIndustriesGovernorDamagedLoggedAtUtc).TotalSeconds
        if($sinceDamaged -lt 0 -or $sinceDamaged -ge 60){
            if(Write-RooIndustriesGovernorOwnershipLog 'Skipped damaged saved rules while checking which process settings the governor manages' ([ordered]@{rules=$damaged;failures=@($damagedFailures.Values)})){$script:RooIndustriesGovernorDamagedLoggedAtUtc=[DateTime]::UtcNow}}
    }
    if($failed){return $ownership}
    $script:RooIndustriesGovernorOwnership=$ownership
    return $ownership
}

function Enter-RooIndustriesGovernorGate([double]$Seconds=30) {
    $name='Global\RooIndustriesGovernorGate-'+[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($true){
        $mutex=$null
        try {$mutex=[Threading.Mutex]::new($false,$name)}
        catch {
            $failure=$_.Exception
            while($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException){$failure=$failure.InnerException}
            if($failure -isnot [UnauthorizedAccessException]){throw}
            if($clock.Elapsed.TotalSeconds -ge $Seconds){return $null}
            Start-Sleep -Milliseconds 100
            continue
        }
        $held=$false
        try {$held=$mutex.WaitOne([TimeSpan]::FromSeconds([Math]::Max(0.0,$Seconds-$clock.Elapsed.TotalSeconds)))}
        catch {
            $failure=$_.Exception
            while($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException){$failure=$failure.InnerException}
            if($failure -isnot [Threading.AbandonedMutexException]){$mutex.Dispose();throw}
            $held=$true
        }
        if(-not $held){$mutex.Dispose();return $null}
        $script:RooIndustriesGovernorOwnership=$null
        return $mutex
    }
}

function Exit-RooIndustriesGovernorGate($Gate) {
    if($null -eq $Gate){return}
    try {$Gate.ReleaseMutex()} finally {$Gate.Dispose()}
}

function Get-RooIndustriesGovernorOwnedControls {
    param([int]$ProcessId,[string]$ExecutablePath,[string]$ImageName,[string]$CreationTimeFileTimeUtc)
    $ownership=Get-RooIndustriesGovernorOwnership
    if($ownership.failure){return $script:RooIndustriesGovernorAllControls}
    $owned=New-Object 'System.Collections.Generic.HashSet[string]'
    $matched=$false
    if(-not $ImageName -and $ExecutablePath){$ImageName=[IO.Path]::GetFileName($ExecutablePath)}
    foreach($rule in $ownership.rules){
        $ruleName=[IO.Path]::GetFileName($rule.executablePath)
        $match=if($rule.matchMode -eq 'filename' -or -not $ExecutablePath){$ruleName -ieq $ImageName}else{$rule.executablePath -ieq $ExecutablePath}
        if($match){$matched=$true;foreach($control in $rule.controls){[void]$owned.Add([string]$control)}}
    }
    if($ownership.hostFailure -and $matched){return $script:RooIndustriesGovernorAllControls}
    foreach($instance in $ownership.instances){
        if($instance.processId -eq $ProcessId -and (-not $CreationTimeFileTimeUtc -or $instance.creationTimeFileTimeUtc -eq $CreationTimeFileTimeUtc)){
            foreach($control in $instance.controls){[void]$owned.Add([string]$control)}
        }
    }
    return @($owned)
}

function Get-RooIndustriesGovernorProcessControls {
    param([System.Diagnostics.Process]$Process)
    if($null -eq $Process){return @()}
    $path=$null;try{$path=$Process.Path}catch{}
    $created=$null;try{$created=[string]$Process.StartTime.ToUniversalTime().ToFileTimeUtc()}catch{}
    $image=$null;try{$image=if($path){[IO.Path]::GetFileName($path)}else{$Process.ProcessName+'.exe'}}catch{}
    return @(Get-RooIndustriesGovernorOwnedControls -ProcessId $Process.Id -ExecutablePath $path -ImageName $image -CreationTimeFileTimeUtc $created)
}

function Test-RooIndustriesGovernorOwnsControl {
    param([System.Diagnostics.Process]$Process,[string]$Control)
    if($null -eq $Process){return $false}
    $native=switch($Control){'priorityClass'{'cpuPriority'} 'affinityMask'{'affinity'} default{$Control}}
    return @(Get-RooIndustriesGovernorProcessControls $Process) -contains $native
}
