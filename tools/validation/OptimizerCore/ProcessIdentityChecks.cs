using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using RooIndustries.Optimizer;

static class ProcessIdentityChecks
{
    public static void Run(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-image-path-" + Guid.NewGuid().ToString("N"));
        var directory = Path.Combine(root, new string('a', 100), new string('b', 100));
        ProcessInfo created = default;
        try
        {
            Directory.CreateDirectory(directory);
            var executable = Path.Combine(directory, Path.GetFileName(Environment.ProcessPath)!);
            File.Copy(Environment.ProcessPath!, executable);
            check(executable.Length > 260, "The executable path fixture exceeds the initial image-query buffer");
            var startup = new StartupInfo { Size = Marshal.SizeOf<StartupInfo>() };
            if (!CreateProcess(@"\\?\" + executable, null, IntPtr.Zero, IntPtr.Zero, false, 0x08000004, IntPtr.Zero, null, ref startup, out created))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            var shortBuffer = new StringBuilder(260);
            uint shortLength = (uint)shortBuffer.Capacity;
            var shortRead = QueryFullProcessImageName(created.Process, 0, shortBuffer, ref shortLength);
            var error = Marshal.GetLastWin32Error();
            check(!shortRead && error == 122, "An independent small-buffer Windows query proves that this process needs growth");
            var complete = new StringBuilder(32768);
            uint length = (uint)complete.Capacity;
            if (!QueryFullProcessImageName(created.Process, 0, complete, ref length)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            using var probe = Process.GetProcessById(created.ProcessId);
            using var target = new ProcessTarget(created.ProcessId);
            var identity = target.Identity();
            check(identity.ProcessId == created.ProcessId && identity.ExecutablePath == complete.ToString() && identity.CreationTimeFileTimeUtc == probe.StartTime.ToUniversalTime().ToFileTimeUtc().ToString(System.Globalization.CultureInfo.InvariantCulture),
                "Growing identity queries retain the complete native path and exact process lifetime");
            using var self = new ProcessTarget(Environment.ProcessId);
            check(self.Identity().ExecutablePath == Environment.ProcessPath, "Ordinary process paths remain exact with the smaller buffer");
        }
        finally
        {
            try
            {
                if (created.Process != IntPtr.Zero)
                {
                    if (!TerminateProcess(created.Process, 0)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                    if (WaitForSingleObject(created.Process, 10000) != 0) throw new InvalidOperationException("Long-path fixture shutdown failed.");
                }
            }
            finally
            {
                if (created.Thread != IntPtr.Zero) CloseHandle(created.Thread);
                if (created.Process != IntPtr.Zero) CloseHandle(created.Process);
            }
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "Image-path validation removes its suspended fixture and copied executable");
        HeldClosing(check);
        FreeClosing(check);
        Refusing(check);
        Unowned(check);
#if GOVERNOR_TEST_HOOKS
        Claimed(check);
        Unlisted(check);
#endif
    }

    static string Attempt(Func<object> read)
    {
        try { return read().ToString()!; }
        catch (ProcessEndedException) { return "ended"; }
        catch (Exception error) { return error.Message; }
    }

    static void HeldClosing(Action<bool, string> check)
    {
        var startup = new StartupInfo { Size = Marshal.SizeOf<StartupInfo>() };
        if (!CreateProcess(Path.Combine(Environment.SystemDirectory, "cmd.exe"), new StringBuilder("cmd.exe /d /c exit"), IntPtr.Zero, IntPtr.Zero, false, 0x08000002, IntPtr.Zero, null, ref startup, out var held))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            RunningProcess identity;
            using (var target = new ProcessTarget(held.ProcessId)) identity = target.Identity();
            check(ProtectedSessions.Alive(identity), "A running program counts as running");
            var debug = new byte[176];
            while (true)
            {
                if (!WaitForDebugEvent(debug, 10000)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                var kind = BitConverter.ToInt32(debug, 0);
                if (kind == 5) break;
                if (kind is 3 or 6 && BitConverter.ToInt64(debug, 16) is not 0 and var file) CloseHandle(new IntPtr(file));
                ContinueDebugEvent(BitConverter.ToInt32(debug, 4), BitConverter.ToInt32(debug, 8), 0x10002);
            }
            check(WaitForSingleObject(held.Process, 0) == 258, "A program held in the middle of closing hasn't ended for Windows yet");
            var opened = Attempt(() => { using var target = new ProcessTarget(held.ProcessId); return target.Identity(); });
            var alive = Attempt(() => ProtectedSessions.Alive(identity));
            check(opened == "ended" && alive == "False", "A program held in the middle of closing counts as ended (got " + opened + ", " + alive + ")");
            ContinueDebugEvent(BitConverter.ToInt32(debug, 4), BitConverter.ToInt32(debug, 8), 0x10002);
        }
        finally
        {
            TerminateProcess(held.Process, 0);
            CloseHandle(held.Thread); CloseHandle(held.Process);
        }
    }

    static void FreeClosing(Action<bool, string> check)
    {
        var refused = new List<string>();
        for (var run = 0; run < 40; run++)
        {
            using var probe = Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "PING.EXE"), "-n 300 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true })!;
            using var target = new ProcessTarget(probe.Id);
            var path = target.Identity().ExecutablePath;
            probe.Kill();
            string read;
            var clock = Stopwatch.StartNew();
            do read = Attempt(() => target.Identity().ExecutablePath); while (read == path && clock.ElapsedMilliseconds < 10000);
            if (read != "ended") refused.Add(read);
        }
        check(refused.Count == 0, "Forty closing programs are each read as running or ended, never as refused (got " + refused.Count + ": " + refused.FirstOrDefault() + ")");
    }

    static void Refusing(Action<bool, string> check)
    {
        var listed = ProcessSnapshot.Take().Values.First(process => process.ImageName.Equals("csrss.exe", StringComparison.OrdinalIgnoreCase));
        var opened = Attempt(() => { using var target = new ProcessTarget(listed.ProcessId); return "opened"; });
        check(opened.Contains("OpenProcess failed with Win32 5", StringComparison.Ordinal), "A protected Windows program refuses to be opened (got " + opened + ")");
        var live = new RunningProcess(listed.ProcessId, listed.CreationTimeFileTimeUtc, listed.ImageName);
        var same = Attempt(() => ProtectedSessions.Alive(live));
        check(same == "True" && !ProcessPolicyStore.Exited(live), "A program that refuses access still counts as running (got " + same + ")");
        var earlier = live with { CreationTimeFileTimeUtc = "1" };
        var reused = Attempt(() => ProtectedSessions.Alive(earlier));
        check(reused == "False" && ProcessPolicyStore.Exited(earlier), "An ended program whose process number now belongs to one that refuses access counts as ended (got " + reused + ")");
        var root = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), "roo-industries-reused-id-" + Guid.NewGuid().ToString("N"))).FullName;
        using var probe = Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "PING.EXE"), "-n 300 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true })!;
        try
        {
            var engine = new ProcessControlEngine(_ => false);
            var preview = Path.Combine(root, "preview.json");
            var journal = Path.Combine(root, "journal.json");
            OperationFiles.Write(preview, engine.Preview(probe.Id, new() { ["cpuPriority"] = System.Text.Json.JsonSerializer.SerializeToElement("BelowNormal") }));
            var applied = engine.Apply(preview, OperationFiles.HashFile(preview), journal);
            var moved = applied.Preview with { Identity = earlier with { ExecutablePath = applied.Preview.Identity.ExecutablePath } };
            OperationFiles.Write(preview, moved);
            OperationFiles.Write(journal, new ProcessControlJournal { SchemaVersion = applied.SchemaVersion, Preview = moved, ReviewHash = OperationFiles.HashFile(preview), PreviewPath = applied.PreviewPath, Status = applied.Status, Changes = applied.Changes, UpdatedAtUtc = applied.UpdatedAtUtc });
            var undone = Attempt(() => engine.Restore(journal).Status);
            check(applied.Status == "applied" && undone == "expired", "Undoing a change for an ended program whose process number was reused by one that refuses access finishes (got " + undone + ")");
        }
        finally
        {
            probe.Kill();
            if (!probe.WaitForExit(10000)) throw new TimeoutException("The reused-number fixture did not exit 10 s after it was ended.");
            Directory.Delete(root, true);
        }
    }

    static void Unowned(Action<bool, string> check)
    {
        using var probe = Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "PING.EXE"), "-n 300 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true })!;
        var job = CreateJobObject(IntPtr.Zero, null);
        try
        {
            var handleLimit = 1u;
            if (job == IntPtr.Zero || !SetInformationJobObject(job, 4, ref handleLimit, sizeof(uint)) || !AssignProcessToJobObject(job, probe.Handle))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            var owned = Attempt(() => { using var read = ProcessJob.OwnRead(probe); return "owned"; });
            check(owned.StartsWith("AssignProcessToJobObject failed", StringComparison.Ordinal) && probe.HasExited, "A read that can't be tied to the app is ended before the error is reported (got " + owned + ")");
        }
        finally
        {
            probe.Kill();
            if (job != IntPtr.Zero) CloseHandle(job);
        }
    }

#if GOVERNOR_TEST_HOOKS
    static void Unlisted(Action<bool, string> check)
    {
        var listed = ProcessSnapshot.Take().Values.First(process => process.ImageName.Equals("csrss.exe", StringComparison.OrdinalIgnoreCase));
        var earlier = new RunningProcess(listed.ProcessId, "1", listed.ImageName);
        string Changed(Action<Dictionary<int, SnapshotProcess>> change, Func<object> read)
        {
            ProcessSnapshot.Taken = change;
            try { return Attempt(read); }
            finally { ProcessSnapshot.Taken = null; }
        }
        Action<Dictionary<int, SnapshotProcess>> unread = _ => throw new InvalidOperationException("The program list can't be read.");
        var kept = Changed(unread, () => ProcessPolicyStore.Exited(new RunningProcess(0, "1", "")));
        check(kept == "False", "A program that refuses access counts as running when the program list can't be read (got " + kept + ")");
        var gone = Changed(found => found.Remove(listed.ProcessId), () => ProtectedSessions.Replaced(earlier, long.MaxValue));
        var unknown = Changed(unread, () => ProtectedSessions.Replaced(earlier, long.MaxValue));
        check(gone == "False" && unknown == "False", "A parent that is gone, or can't be looked up, isn't taken for a reused process number (got " + gone + ", " + unknown + ")");
        using var self = Process.GetCurrentProcess();
        var readable = new RunningProcess(self.Id, "1", "");
        foreach (var (identity, started, kind) in new[] { (earlier, long.Parse(listed.CreationTimeFileTimeUtc, System.Globalization.CultureInfo.InvariantCulture), "refuses access"), (readable, self.StartTime.ToFileTimeUtc(), "can be read") })
        {
            var before = Attempt(() => ProtectedSessions.Replaced(identity, started + 1));
            var after = Attempt(() => ProtectedSessions.Replaced(identity, started - 1));
            check(before == "True" && after == "False", "A process number reused by a program that " + kind + " rules out the recorded parent only when that program started before the child (got " + before + ", " + after + ")");
        }
    }

    static void Claimed(Action<bool, string> check)
    {
        var listed = ProcessSnapshot.Take().Values.First(process => process.ImageName.Equals("csrss.exe", StringComparison.OrdinalIgnoreCase));
        var root = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), "roo-industries-claimed-id-" + Guid.NewGuid().ToString("N"))).FullName;
        try
        {
            var path = Path.Combine(root, "RooIndustriesClaimed.exe");
            var rule = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = new(Environment.MachineName, "S-1-5-18"), Name = "claimed", Enabled = true, MatchMode = "path",
                ExecutablePath = path, ExecutableHash = null, Controls = new() { ["cpuPriority"] = System.Text.Json.JsonSerializer.SerializeToElement("BelowNormal") }, CpuSelection = null,
            };
            string Saved(DateTime started)
            {
                var backup = Path.Combine(root, "settings", "process-profile-backup.json");
                var snapshot = new { processId = listed.ProcessId, executablePath = path, originalPriorityClass = "Normal", capturedAtUtc = DateTime.UtcNow.ToString("o"), processStartTimeUtc = started.ToString("o") };
                OperationFiles.Write(backup, new { actionId = "performance.applyProfile", backupId = "claimed", dryRun = false, snapshots = new[] { snapshot } });
                OperationFiles.Write(Path.Combine(root, "settings", "process-profile-recovery.json"), new { path = backup, id = "claimed" });
                var taken = 0;
                ProcessSnapshot.Taken = found => { if (taken++ == 0) found[listed.ProcessId] = listed with { CreationTimeFileTimeUtc = started.ToFileTimeUtc().ToString(System.Globalization.CultureInfo.InvariantCulture) }; };
                try { return Attempt(() => { GovernorClaims.RequireUnclaimed(rule, root, null); return "saved"; }); }
                finally { ProcessSnapshot.Taken = null; }
            }
            var running = DateTime.FromFileTimeUtc(long.Parse(listed.CreationTimeFileTimeUtc, System.Globalization.CultureInfo.InvariantCulture));
            var held = Saved(running);
            check(held.StartsWith("Undo the Background priorities change", StringComparison.Ordinal), "A saved change on a running program that refuses access still blocks a rule (got " + held + ")");
            var reused = Saved(running.AddDays(-1));
            check(reused == "saved", "A saved change stops blocking a rule when its program ends and the process number goes to one that refuses access (got " + reused + ")");
        }
        finally { Directory.Delete(root, true); }
    }
#endif

    [StructLayout(LayoutKind.Sequential)]
    struct StartupInfo
    {
        public int Size;
        public IntPtr Reserved, Desktop, Title;
        public uint X, Y, Width, Height, XChars, YChars, Fill, Flags;
        public ushort Show, ReservedSize;
        public IntPtr ReservedBytes, Input, Output, Error;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ProcessInfo { public IntPtr Process, Thread; public int ProcessId, ThreadId; }
    [DllImport("kernel32.dll", EntryPoint = "CreateProcessW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcess(string application, StringBuilder? command, IntPtr processAttributes, IntPtr threadAttributes, bool inherit, uint flags, IntPtr environment, string? directory, ref StartupInfo startup, out ProcessInfo process);
    [DllImport("kernel32.dll", EntryPoint = "QueryFullProcessImageNameW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool QueryFullProcessImageName(IntPtr process, uint flags, StringBuilder path, ref uint size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr process, uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", EntryPoint = "CreateJobObjectW", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr attributes, string? name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int kind, ref uint value, uint size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool WaitForDebugEvent(byte[] debug, uint milliseconds);
    [DllImport("kernel32.dll")] static extern bool ContinueDebugEvent(int processId, int threadId, uint status);
}
