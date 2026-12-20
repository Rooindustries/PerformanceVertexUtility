using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class DataRootHarness
{
    public static readonly string Local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);

    public static IDisposable CreateRegistryFixture()
    {
#if GOVERNOR_TEST_HOOKS
        return new RegistryFixtureScope(
            @"Software\RooIndustriesOptimizerCoreFixture-" + Guid.NewGuid().ToString("N"));
#else
        throw new InvalidOperationException("Data-root checks require GovernorTestHooks=true.");
#endif
    }

#if GOVERNOR_TEST_HOOKS
    private sealed class RegistryFixtureScope : IDisposable
    {
        private const string Variable = "ROO_INDUSTRIES_TEST_REGISTRY_ROOT";
        private readonly OwnedRegistryKey machineKey;
        private readonly OwnedRegistryKey userKey;
        private readonly string? previous;

        public RegistryFixtureScope(string root)
        {
            previous = Environment.GetEnvironmentVariable(Variable);
            machineKey = OwnedRegistryKey.Create(Registry.LocalMachine, root);
            OwnedRegistryKey? currentUserKey = null;
            try
            {
                currentUserKey = OwnedRegistryKey.Create(Registry.CurrentUser, root);
                Environment.SetEnvironmentVariable(Variable, root);
                userKey = currentUserKey;
            }
            catch
            {
                currentUserKey?.Dispose();
                machineKey.Dispose();
                throw;
            }
        }

        public void Dispose()
        {
            try { Environment.SetEnvironmentVariable(Variable, previous); }
            finally
            {
                try { userKey.Dispose(); }
                finally { machineKey.Dispose(); }
            }
        }
    }
#endif

    public static string Name(string label) => "RooIndustriesDataFix-" + label + "-" + Guid.NewGuid().ToString("N")[..12];

#if GOVERNOR_TEST_HOOKS
    public static void WritableRoot(string path, SecurityIdentifier owner, SecurityIdentifier other)
    {
        var acl = new DirectorySecurity();
        acl.SetAccessRuleProtection(true, false);
        acl.SetOwner(owner);
        var inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        acl.AddAccessRule(new(owner, FileSystemRights.FullControl, inherit,
            PropagationFlags.None, AccessControlType.Allow));
        acl.AddAccessRule(new(other, FileSystemRights.Modify, inherit,
            PropagationFlags.None, AccessControlType.Allow));
        new DirectoryInfo(path).Create(acl);
    }
#endif

    public static void Junction(string link, string target)
    {
        var (exit, output) = Run("cmd.exe", "/c mklink /J \"" + link + "\" \"" + target + "\"");
        if (exit != 0) throw new InvalidOperationException("mklink /J failed for " + link + ": " + output);
    }

    public static (int Exit, string Output) Run(string file, string arguments, int timeout = 60000)
    {
        using var child = RooIndustriesJobChild.Start(new ProcessStartInfo(file, arguments) { RedirectStandardOutput = true, RedirectStandardError = true });
        child.Finish(timeout, file);
        return (child.ExitCode, child.Output + child.Error);
    }

    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool GetTokenInformation(IntPtr token, int kind, out int value, int size, out int returned);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);
    [DllImport("user32.dll")] public static extern IntPtr GetShellWindow();

    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool GetTokenInformation(IntPtr token, int kind, IntPtr value, int size, out int returned);

    public static bool? AdministratorsEnabled(int processId)
    {
        try
        {
            using var process = Process.GetProcessById(processId);
            if (!OpenProcessToken(process.Handle, 0x8, out var token)) return null;
            try
            {
                GetTokenInformation(token, 2, IntPtr.Zero, 0, out var needed);
                var buffer = Marshal.AllocHGlobal(needed);
                try
                {
                    if (!GetTokenInformation(token, 2, buffer, needed, out _)) return null;
                    var count = Marshal.ReadInt32(buffer);
                    var offset = IntPtr.Size;
                    for (var index = 0; index < count; index++)
                    {
                        var sid = new System.Security.Principal.SecurityIdentifier(Marshal.ReadIntPtr(buffer, offset + index * 2 * IntPtr.Size));
                        var attributes = Marshal.ReadInt32(buffer, offset + index * 2 * IntPtr.Size + IntPtr.Size);
                        if (sid.Value == "S-1-5-32-544") return (attributes & 0x4) != 0 && (attributes & 0x10) == 0;
                    }
                    return false;
                }
                finally { Marshal.FreeHGlobal(buffer); }
            }
            finally { CloseHandle(token); }
        }
        catch (Exception error) when (error is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception) { return null; }
    }

    public static bool ShellElevated
    {
        get
        {
            var session = System.Diagnostics.Process.GetCurrentProcess().SessionId;
            var shell = System.Diagnostics.Process.GetProcessesByName("explorer").Where(candidate => candidate.SessionId == session).Select(candidate => candidate.Id).FirstOrDefault();
            return shell > 0 && Elevated(shell) == true;
        }
    }

    public static bool? Elevated(int processId)
    {
        try
        {
            using var process = Process.GetProcessById(processId);
            if (!OpenProcessToken(process.Handle, 0x8, out var token)) return null;
            try { return GetTokenInformation(token, 20, out var elevation, 4, out _) ? elevation != 0 : null; }
            finally { CloseHandle(token); }
        }
        catch (Exception error) when (error is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception) { return null; }
    }

    public static bool IsLink(string path) => Directory.Exists(path) && new DirectoryInfo(path).Attributes.HasFlag(FileAttributes.ReparsePoint);

    public static Process Start(string[] args, Dictionary<string, string>? env = null) => Process.Start(StartInfo(args, env))!;

    public static RooIndustriesJobChild Job(string[] args, Dictionary<string, string>? env = null) => RooIndustriesJobChild.Start(StartInfo(args, env));

    private static ProcessStartInfo StartInfo(string[] args, Dictionary<string, string>? env)
    {
        var start = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var argument in args) start.ArgumentList.Add(argument);
        foreach (var pair in env ?? []) start.Environment[pair.Key] = pair.Value;
        return start;
    }

    public static (int Exit, string Output) Child(string[] args, Dictionary<string, string>? env = null, int timeout = RooIndustriesJobChild.ChildDeadline)
    {
        using var child = Job(args, env);
        child.Finish(timeout, "The child process " + string.Join(" ", args));
        return (child.ExitCode, (child.Output + child.Error).Trim());
    }

    public static void Ready(RooIndustriesJobChild probe)
    {
        var line = probe.ReadLine(RooIndustriesJobChild.ChildDeadline, "The ready probe");
        if (line == "ready") return;
        if (!probe.HasExited)
            try { probe.Stop("The ready probe printed " + (line ?? "nothing") + " instead of ready"); }
            catch (TimeoutException wrong) { throw new InvalidOperationException(wrong.Message); }
        probe.Finish(10000, "The ready probe");
        throw new InvalidOperationException("The ready probe exited before it was ready (exit " + probe.ExitCode + ": " + (probe.Output + " " + probe.Error).Trim() + ")");
    }

    public static string Standard(params string[] args)
    {
        var result = Path.Combine(Local, "RooIndustriesDataFix-std-" + Guid.NewGuid().ToString("N") + ".txt");
        var dotnet = Path.Combine(Environment.GetEnvironmentVariable("DOTNET_ROOT") ?? Path.GetDirectoryName(Environment.ProcessPath)!, "dotnet.exe");
        var dll = System.Reflection.Assembly.GetEntryAssembly()!.Location;
        var script = "$env:DOTNET_ROOT=" + RooIndustriesPowerShellText.Literal(Path.GetDirectoryName(dotnet)!) + "; & " + RooIndustriesPowerShellText.Literal(dotnet) + " " + RooIndustriesPowerShellText.Literal(dll) + " --child-standard " + string.Join(" ", args.Select(RooIndustriesPowerShellText.Literal)) + " *> " + RooIndustriesPowerShellText.Literal(result + ".part") + "; Move-Item -LiteralPath " + RooIndustriesPowerShellText.Literal(result + ".part") + " -Destination " + RooIndustriesPowerShellText.Literal(result);
        var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
        var system = Environment.SystemDirectory;
        var (exit, output) = Run(Path.Combine(system, "runas.exe"), "/trustlevel:0x20000 \"" + Path.Combine(system, "conhost.exe") + " --headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded + "\"", 90000);
        var clock = Stopwatch.StartNew();
        string? text = null;
        while (text is null && clock.ElapsedMilliseconds < RooIndustriesJobChild.ChildDeadline)
            try { using var reader = new StreamReader(new FileStream(result, FileMode.Open, FileAccess.Read, FileShare.None)); text = reader.ReadToEnd().Trim(); }
            catch (IOException) { Thread.Sleep(200); }
        if (text is null) throw new InvalidOperationException("The standard-token helper did not report within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s (runas exit " + exit + "): " + output);
        File.Delete(result);

        return text;
    }

    public static void Forget(params string[] paths)
    {
        using (var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true))
        using (var suspended = Registry.LocalMachine.OpenSubKey(DataFolder.SuspendKey, true))
        {
            foreach (var path in paths)
            {
                var name = PolicyRootSecurity.MarkerName(path);
                markers?.DeleteValue(name, false); markers?.DeleteValue(name + PolicyRootSecurity.ProtectedAtSuffix, false);
                suspended?.DeleteValue(name, false);
            }
            if (suspended is null || suspended.ValueCount != 0 || suspended.SubKeyCount != 0) return;
        }
        Registry.LocalMachine.DeleteSubKey(DataFolder.SuspendKey, false);
    }

    public static string Long(string path) => path.StartsWith(@"\\?\", StringComparison.Ordinal) ? path : @"\\?\" + Path.GetFullPath(path);

    public static void Delete(params string[] paths)
    {
        foreach (var path in paths)
        {
            var directory = new DirectoryInfo(Long(path));
            if (directory.Exists) Remove(directory);
            else if (File.Exists(Long(path))) { File.SetAttributes(Long(path), FileAttributes.Normal); File.Delete(Long(path)); }
        }
    }

    private static void Remove(DirectoryInfo root)
    {
        var folders = new Stack<DirectoryInfo>();
        var visited = new List<DirectoryInfo>();
        folders.Push(root);
        while (folders.Count > 0)
        {
            var folder = folders.Pop();
            if (folder.Attributes.HasFlag(FileAttributes.ReparsePoint)) { folder.Delete(); continue; }
            visited.Add(folder);
            foreach (var entry in folder.EnumerateFileSystemInfos("*", new EnumerationOptions { AttributesToSkip = 0, IgnoreInaccessible = true }))
            {
                if (entry is DirectoryInfo child) folders.Push(child);
                else { try { entry.Attributes = FileAttributes.Normal; entry.Delete(); } catch (Exception error) when (error is IOException or UnauthorizedAccessException) { Take(entry.FullName); entry.Attributes = FileAttributes.Normal; entry.Delete(); } }
            }
        }
        visited.Reverse();
        foreach (var folder in visited) { try { folder.Attributes = FileAttributes.Directory; folder.Delete(); } catch (Exception error) when (error is IOException or UnauthorizedAccessException) { Take(folder.FullName); folder.Delete(); } }
    }

    private static void Take(string path)
    {
        Run("takeown.exe", "/F \"" + path.Replace(@"\\?\", "") + "\" /A");
        Run("icacls.exe", "\"" + path.Replace(@"\\?\", "") + "\" /reset /C /Q");
    }

    public static void Sweep(string name)
    {
        foreach (var path in Directory.GetDirectories(Local, name + ".*").Concat(Directory.GetDirectories(Local, name + "-*"))) Delete(path);
    }

    public static long Length(string path) => File.Exists(Long(path)) ? new FileInfo(Long(path)).Length : -1;

    public static string? Read(string path) { try { return File.ReadAllText(Long(path)); } catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; } }

    public static string[] Names(string folder) => Directory.Exists(folder) ? Directory.EnumerateFileSystemEntries(folder, "*", SearchOption.AllDirectories).Select(path => Path.GetRelativePath(folder, path)).OrderBy(path => path, StringComparer.OrdinalIgnoreCase).ToArray() : [];

    public static object? Api(Type type, string name, params object?[] arguments)
    {
        var method = type.GetMethod(name, arguments.Select(argument => argument?.GetType() ?? typeof(string)).ToArray()) ?? throw new MissingMethodException(type.Name + "." + name);
        try { return method.Invoke(null, arguments); }
        catch (System.Reflection.TargetInvocationException error) { throw error.InnerException!; }
    }

    public static bool Has(Type type, string name) => type.GetMethods().Any(method => method.Name == name);

    public static string[] Aside(string root, string kind = "untrusted") => Directory.GetDirectories(Path.GetDirectoryName(root)!, Path.GetFileName(root) + "." + kind + "-*");
}

static class DataRootChild
{
    public static void Run(string[] args)
    {
        try
        {
            switch (args[0])
            {
                case "--timer-worker-fake":
                    if (args.Length > 3 && args[2] == "--exit-on-stop")
                    {
                        while (!File.Exists(Path.Combine(args[3], "stop.json"))) Thread.Sleep(20);
                        if (args.Length > 4)
                        {
                            var state = System.Text.Json.JsonSerializer.Deserialize<TimerWorkerState>(File.ReadAllText(args[4]), OperationFiles.Json)!;
                            File.WriteAllText(args[4], System.Text.Json.JsonSerializer.Serialize(state with { ReleaseStatus = unchecked((int)0xC0000245), Error = "release refused by the fake worker" }, OperationFiles.Json));
                        }
                        return;
                    }
                    Thread.Sleep(TimeSpan.FromMinutes(3)); return;
                case "--child-resume-data":
                    DataFolder.ResumeInterrupted(args[1]);
                    Console.WriteLine("RESUMED " + args[1]);
                    return;
                case "--child-secure-data":
                    var migrated = PolicyRootSecurity.Secure(args[1], DataFolder.Kind);
                    if (args.Contains("--resume")) typeof(DataFolder).GetMethod("ResumeInterrupted", [typeof(string)])?.Invoke(null, [args[1]]);
                    Console.WriteLine("SECURED migrated=" + migrated);
                    return;
                case "--child-secure-operations": Console.WriteLine("SECURED migrated=" + OperationsFolder.Secure(args[1])); return;
                case "--child-resolve": Console.WriteLine("ROOT " + BrandCompatibility.DataRoot(args[1])); return;
                case "--child-data-root":
                    if (args[1] == "pin-first") { RooIndustries.Optimizer.RuntimeEnvironment.Sanitize(); RooIndustries.Optimizer.RuntimeEnvironment.PinProfile(); }
                    Console.WriteLine("ROOT " + BrandCompatibility.LocalDataRoot);
                    Console.WriteLine("LOCAL " + Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData));
                    return;
                case "--child-writer": Writer(args[1], int.Parse(args[2]), int.Parse(args[3])); return;
                case "--child-standard": Standard(args[1..]); return;
                case "--child-timer-in-job":
                    Native.EnterEndingJobWithoutShell();
                    if (args[1] == "sign-in") TimerControl.RunAutostart(args[2]);
                    else
                    {
                        var store = new WindowsControlStore(); var timer = new ControlAddress("timer", "system", "half-millisecond");
                        store.Write(store.Read(timer), ControlValues.From(true));
                    }
                    Console.WriteLine("STARTED");
                    return;
            }
        }
        catch (Exception error) { Console.WriteLine("FAILED " + error.GetType().Name + ": " + error.Message); Environment.ExitCode = 1; }
    }

    private static void Writer(string root, int milliseconds, int limit)
    {
        var clock = Stopwatch.StartNew(); var count = 0;
        while (clock.ElapsedMilliseconds < milliseconds && count < limit)
        {
            if (!Directory.Exists(root))
            {
                try { Directory.CreateDirectory(root); File.WriteAllText(Path.Combine(root, "writer-" + count + ".txt"), "written while the folder was being protected " + count); count++; }
                catch (IOException) { }
            }
            Thread.SpinWait(2000);
        }
        Console.WriteLine("WRITER recreated " + count);
    }

    private static void Standard(string[] args)
    {
        switch (args[0])
        {
            case "whoami":
                using (var identity = System.Security.Principal.WindowsIdentity.GetCurrent())
                    Console.WriteLine("WHOAMI admin-group=" + new System.Security.Principal.WindowsPrincipal(identity).IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator) + " assembly=" + System.Reflection.Assembly.GetEntryAssembly()!.Location);
                return;
            case "junction": Console.WriteLine(Native.Junction(args[1], args[2])); return;
            case "write":
                try { File.WriteAllText(args[1], args[2]); Console.WriteLine("WROTE"); } catch (Exception error) { Console.WriteLine("DENIED " + error.GetType().Name); }
                return;
            case "rename":
                try { Directory.Move(args[1], args[2]); Console.WriteLine("RENAMED"); } catch (Exception error) { Console.WriteLine("DENIED " + error.GetType().Name); }
                return;
            case "delete":
                try { File.Delete(args[1]); Console.WriteLine("DELETED"); } catch (Exception error) { Console.WriteLine("DENIED " + error.GetType().Name); }
                return;
            case "plant":
                try
                {
                    foreach (var item in args[2..])
                    {
                        var split = item.IndexOf('|');
                        var path = Path.Combine(args[1], item[..split]);
                        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                        File.WriteAllText(path, item[(split + 1)..]);
                    }
                    Console.WriteLine("PLANTED");
                }
                catch (Exception error) { Console.WriteLine("DENIED " + error.GetType().Name + " " + error.Message); }
                return;
            case "junction-new":
                try { Directory.CreateDirectory(args[1]); Console.WriteLine(Native.Junction(args[1], args[2])); } catch (Exception error) { Console.WriteLine("DENIED " + error.GetType().Name); }
                return;
            case "open-write":
                var files = Directory.GetFiles(args[1], "*", SearchOption.AllDirectories);
                foreach (var file in files)
                    try { using (File.Open(file, FileMode.Open, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete)) Console.WriteLine("OPENED " + Path.GetFileName(file)); } catch (Exception error) { Console.WriteLine("DENIED " + error.GetType().Name); }
                Console.WriteLine("CHECKED " + files.Length);
                return;
            case "mkdir":
                try { Directory.CreateDirectory(args[1]); Console.WriteLine("CREATED"); } catch (Exception error) { Console.WriteLine("DENIED " + error.GetType().Name); }
                return;
            case "plant-owned":
                try
                {
                    var security = new System.Security.AccessControl.FileSecurity();
                    security.SetAccessRuleProtection(true, false);
                    security.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(System.Security.Principal.WindowsIdentity.GetCurrent().User!, System.Security.AccessControl.FileSystemRights.FullControl, System.Security.AccessControl.AccessControlType.Allow));
                    using (var owned = new FileInfo(Path.Combine(args[1], "owned.txt")).Create(FileMode.CreateNew, System.Security.AccessControl.FileSystemRights.WriteData, FileShare.None, 4096, FileOptions.None, security)) owned.WriteByte(1);
                    File.WriteAllText(Path.Combine(Directory.CreateDirectory(Path.Combine(args[1], "sub")).FullName, "inner.txt"), "inner");
                    Console.WriteLine("PLANTED " + Native.Junction(Directory.CreateDirectory(Path.Combine(args[1], "link")).FullName, args[2]));
                }
                catch (Exception error) { Console.WriteLine("DENIED " + error.GetType().Name + " " + error.Message); }
                return;
            case "hold":
                try
                {
                    using (new FileStream(args[1], FileMode.CreateNew, FileAccess.ReadWrite, FileShare.ReadWrite))
                    {
                        File.WriteAllText(args[2] + ".ready", "HELD");
                        for (var index = 0; index < 600 && !File.Exists(args[2] + ".release"); index++) Thread.Sleep(50);
                    }
                    Console.WriteLine("RELEASED");
                }
                catch (Exception error) { File.WriteAllText(args[2] + ".ready", "DENIED " + error.GetType().Name); }
                return;
        }
    }

    private static class Native
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DeviceIoControl(SafeFileHandle handle, uint code, byte[] input, int inputSize, byte[]? output, int outputSize, out int returned, IntPtr overlapped);

        [StructLayout(LayoutKind.Sequential)]
        private struct JobLimits
        {
            public long ProcessTime, JobTime;
            public uint Flags;
            public UIntPtr MinimumWorkingSet, MaximumWorkingSet;
            public uint ActiveProcesses;
            public UIntPtr Affinity;
            public uint PriorityClass, SchedulingClass;
            public ulong ReadOperations, WriteOperations, OtherOperations, ReadBytes, WriteBytes, OtherBytes;
            public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
        }
        [DllImport("kernel32.dll", EntryPoint = "CreateJobObjectW", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateJobObject(IntPtr attributes, string? name);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetInformationJobObject(IntPtr job, int kind, ref JobLimits value, uint size);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
        [DllImport("user32.dll", EntryPoint = "CreateDesktopW", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateDesktop(string name, IntPtr device, IntPtr mode, uint flags, uint access, IntPtr attributes);
        [DllImport("user32.dll", SetLastError = true)] private static extern bool SetThreadDesktop(IntPtr desktop);

        public static void EnterEndingJobWithoutShell()
        {
            var job = CreateJobObject(IntPtr.Zero, null);
            var limits = new JobLimits { Flags = 0x2000 };
            var limited = job != IntPtr.Zero && SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf<JobLimits>());
            if (!limited || !AssignProcessToJobObject(job, GetCurrentProcess()))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "The disposable job could not be entered.");
            var desktop = CreateDesktop("RooIndustriesNoShell-" + Environment.ProcessId, IntPtr.Zero, IntPtr.Zero, 0, 0x10000000, IntPtr.Zero);
            if (desktop == IntPtr.Zero || !SetThreadDesktop(desktop))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "The desktop without a shell could not be entered.");
            if (DataRootHarness.GetShellWindow() != IntPtr.Zero) throw new InvalidOperationException("The disposable desktop still has a shell window.");
        }

        public static string Junction(string directory, string target)
        {
            var substitute = Encoding.Unicode.GetBytes(@"\??\" + target); var print = Encoding.Unicode.GetBytes(target);
            var buffer = new byte[16 + substitute.Length + 2 + print.Length + 2];
            BitConverter.GetBytes(0xA0000003u).CopyTo(buffer, 0);
            BitConverter.GetBytes((ushort)(buffer.Length - 8)).CopyTo(buffer, 4);
            BitConverter.GetBytes((ushort)substitute.Length).CopyTo(buffer, 10);
            BitConverter.GetBytes((ushort)(substitute.Length + 2)).CopyTo(buffer, 12);
            BitConverter.GetBytes((ushort)print.Length).CopyTo(buffer, 14);
            substitute.CopyTo(buffer, 16); print.CopyTo(buffer, 16 + substitute.Length + 2);
            using var handle = CreateFileW(directory, 0x2, 7, IntPtr.Zero, 3, 0x02000000 | 0x00200000, IntPtr.Zero);
            if (handle.IsInvalid) return "OPEN-FAILED " + Marshal.GetLastWin32Error();
            return DeviceIoControl(handle, 0x000900A4, buffer, buffer.Length, null, 0, out _, IntPtr.Zero) ? "CONVERTED" : "SET-FAILED " + Marshal.GetLastWin32Error();
        }
    }
}
