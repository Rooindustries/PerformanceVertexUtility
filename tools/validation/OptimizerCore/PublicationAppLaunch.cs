using System.ComponentModel;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Threading;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

internal sealed record PublicationTokenFacts(string UserSid, bool IsElevated, uint IntegrityRid,
    int LogonHigh, uint LogonLow);

internal sealed record PublicationLaunchResult(int? ProcessId, bool Complete, int? ExitCode,
    string? ErrorCall, int? ErrorCode, uint? NativeStatus, string? ErrorText);

internal sealed class PublicationAppLaunch : IDisposable
{
    private readonly string runtime;
    private readonly string inputPath;
    private readonly string savePath;
    private readonly string readyPath;
    private readonly string goPath;
    private readonly string errorPath;
    private readonly string launchResultPath;
    private readonly string taskName = "RooIndustries-Publication-" + Guid.NewGuid().ToString("N");
    private object? scheduler;
    private object? folder;
    private object? registeredTask;
    private object? runningTask;
    private Process? process;
    private Stopwatch? started;
    private bool registered;
    private bool runRequested;

    internal PublicationAppLaunch(string runtime, string inputPath, string savePath, string readyPath,
        string goPath, string errorPath, string launchResultPath)
    {
        this.runtime = runtime;
        this.inputPath = inputPath;
        this.savePath = savePath;
        this.readyPath = readyPath;
        this.goPath = goPath;
        this.errorPath = errorPath;
        this.launchResultPath = launchResultPath;
    }

    internal Process Process => process ??
        throw new InvalidOperationException("The publication app child has not become ready.");

    internal void Start()
    {
        var account = CurrentAccount();
        var command = PublicationAccessChecks.ValidationCommand(runtime,
            "--publication-app-launcher", account.Domain, account.User, runtime, inputPath, savePath,
            readyPath, goPath, errorPath, launchResultPath);
        object? definition = null;
        object? registrationInfo = null;
        object? principal = null;
        object? settings = null;
        object? actions = null;
        object? action = null;
        try
        {
            var type = Type.GetTypeFromProgID("Schedule.Service", true)!;
            scheduler = Activator.CreateInstance(type) ??
                throw new InvalidOperationException("Task Scheduler could not be created.");
            Call(scheduler, "Connect");
            folder = Call(scheduler, "GetFolder", @"\") ??
                throw new InvalidOperationException("Task Scheduler returned no root folder.");
            definition = Call(scheduler, "NewTask", 0) ??
                throw new InvalidOperationException("Task Scheduler returned no task definition.");
            registrationInfo = Get(definition, "RegistrationInfo");
            Set(registrationInfo, "Description", "Publication access validation launcher");
            principal = Get(definition, "Principal");
            Set(principal, "UserId", "SYSTEM");
            Set(principal, "LogonType", 5);
            Set(principal, "RunLevel", 1);
            settings = Get(definition, "Settings");
            Set(settings, "Enabled", true);
            Set(settings, "AllowDemandStart", true);
            Set(settings, "DisallowStartIfOnBatteries", false);
            Set(settings, "StopIfGoingOnBatteries", false);
            Set(settings, "ExecutionTimeLimit", "PT10M");
            Set(settings, "MultipleInstances", 2);
            actions = Get(definition, "Actions") ??
                throw new InvalidOperationException("Task Scheduler returned no actions.");
            action = Call(actions, "Create", 0);
            Set(action, "Path", command.Executable);
            Set(action, "Arguments", command.Arguments);
            Set(action, "WorkingDirectory", runtime);
            registeredTask = Call(folder, "RegisterTaskDefinition", taskName, definition, 2,
                "SYSTEM", null, 5, null) ??
                throw new InvalidOperationException("Task Scheduler returned no registered task.");
            registered = true;
            started = Stopwatch.StartNew();
            runRequested = true;
            runningTask = Call(registeredTask, "Run", new object?[] { null }) ??
                throw new InvalidOperationException("Task Scheduler returned no running task.");
        }
        finally
        {
            Release(action);
            Release(actions);
            Release(settings);
            Release(principal);
            Release(registrationInfo);
            Release(definition);
        }
    }

    internal PublicationTokenFacts WaitForReady(TimeSpan timeout)
    {
        var clock = started ?? throw new InvalidOperationException("The SYSTEM task has not started.");
        while (true)
        {
            if (File.Exists(readyPath))
            {
                var facts = JsonSerializer.Deserialize<PublicationTokenFacts>(File.ReadAllText(readyPath)) ??
                    throw new InvalidOperationException("The app save child returned no token facts.");
                var result = ReadResult();
                if (result?.ErrorCall is not null) throw LauncherFailure(result);
                if (result?.ProcessId is not int processId)
                {
                    if (clock.Elapsed >= timeout)
                        throw new TimeoutException("The Task Scheduler publication app child did not become " +
                            "ready within " + timeout.TotalSeconds.ToString("0") + " seconds.");
                    Thread.Sleep(50);
                    continue;
                }
                try { process = System.Diagnostics.Process.GetProcessById(processId); }
                catch (Exception error) when (error is ArgumentException or Win32Exception)
                {
                    var code = error is Win32Exception win32 ? win32.NativeErrorCode : error.HResult;
                    throw new InvalidOperationException(
                        "OpenProcess(child PID after ready) failed with code 0x" + code.ToString("X8") + ".",
                        error);
                }
                if (process.HasExited)
                {
                    var completed = ReadResult();
                    throw ChildStartFailure(completed);
                }
                return facts;
            }

            var launch = ReadResult();
            if (launch?.ErrorCall is not null) throw LauncherFailure(launch);
            if (launch is { Complete: true }) throw ChildStartFailure(launch);
            if (clock.Elapsed >= timeout)
                throw new TimeoutException("The Task Scheduler publication app child did not become ready " +
                    "within " + timeout.TotalSeconds.ToString("0") + " seconds.");
            Thread.Sleep(50);
        }
    }

    internal static PublicationTokenFacts ReadCurrentTokenFacts()
    {
        using var identity = WindowsIdentity.GetCurrent(TokenAccessLevels.Query);
        var sid = identity.User?.Value ??
            throw new InvalidOperationException("The current token has no user SID.");
        var token = identity.AccessToken;
        var elevation = ReadTokenValue<TokenElevation>(token, 20, "TokenElevation");
        var integrity = ReadIntegrityRid(token);
        var statistics = ReadTokenValue<TokenStatistics>(token, 10, "TokenStatistics");
        return new PublicationTokenFacts(sid, elevation.Value != 0, integrity,
            statistics.AuthenticationId.High, statistics.AuthenticationId.Low);
    }

    internal static int RunLauncher(string domain, string user, string runtime, string inputPath,
        string savePath, string readyPath, string goPath, string errorPath, string launchResultPath)
    {
        var stage = "Task Scheduler SYSTEM principal";
        try
        {
            WriteResult(launchResultPath,
                new PublicationLaunchResult(null, false, null, null, null, null, null));
            using (var identity = WindowsIdentity.GetCurrent(TokenAccessLevels.Query))
            {
                if (!identity.IsSystem)
                    throw new LauncherException(stage, 0, null, "The launcher is not running as SYSTEM.");
            }

            stage = "LsaLogonUser(MSV1_0 S4U)";
            using var source = CreateS4UToken(domain, user);
            stage = "CreateRestrictedToken";
            using var token = PublicationAccessChecks.StandardUser(source, true);
            var logonSid = GetLogonSid(token);
            var stationName = "RooIndustriesValidation-" + Guid.NewGuid().ToString("N");
            var desktopName = "Publication-" + Guid.NewGuid().ToString("N");

            stage = "CreateWindowStationW";
            using var station = CreateStation(stationName, logonSid);
            stage = "SetProcessWindowStation";
            using var desktop = CreateDesktopOnStation(station, desktopName, logonSid);
            stage = "CreateJobObjectW";
            using var job = CreateJob();
            var limits = new JobExtendedLimitInformation();
            limits.Basic.LimitFlags = 0x2000;
            if (!SetInformationJobObject(job, 9, ref limits,
                Marshal.SizeOf<JobExtendedLimitInformation>()))
                throw Failure("SetInformationJobObject", Marshal.GetLastWin32Error());

            stage = "CreateProcessAsUserW";
            var command = PublicationAccessChecks.ValidationCommand(runtime,
                "--publication-app-save-child", inputPath, savePath, readyPath, goPath, errorPath);
            var commandLine = new StringBuilder(command.CommandLine);
            var desktopPath = Marshal.StringToHGlobalUni(stationName + "\\" + desktopName);
            try
            {
                var startup = new StartupInfo
                {
                    Size = (uint)Marshal.SizeOf<StartupInfo>(),
                    Desktop = desktopPath
                };
                ProcessInformation info;
                using (new PrivilegeScope("Create a validation app child", "SeAssignPrimaryTokenPrivilege",
                    "SeIncreaseQuotaPrivilege"))
                {
                    if (!CreateProcessAsUser(token, command.Executable, commandLine, IntPtr.Zero, IntPtr.Zero,
                        false, 0x08000004, IntPtr.Zero, runtime, ref startup, out info))
                        throw Failure("CreateProcessAsUserW", Marshal.GetLastWin32Error());
                }
                using var process = new SafeKernelHandle(info.Process);
                using var thread = new SafeKernelHandle(info.Thread);
                stage = "AssignProcessToJobObject";
                if (!AssignProcessToJobObject(job, process))
                {
                    var error = Marshal.GetLastWin32Error();
                    if (!TerminateProcess(process, 1))
                        throw new AggregateException(Failure("AssignProcessToJobObject", error),
                            Failure("TerminateProcess(app child)", Marshal.GetLastWin32Error()));
                    var terminated = WaitForSingleObject(process, uint.MaxValue);
                    if (terminated != 0)
                        throw new AggregateException(Failure("AssignProcessToJobObject", error),
                            Failure("WaitForSingleObject(terminated app child)", Marshal.GetLastWin32Error()));
                    throw Failure("AssignProcessToJobObject", error);
                }
                stage = "Write launcher process ID";
                WriteResult(launchResultPath,
                    new PublicationLaunchResult((int)info.ProcessId, false, null, null, null, null, null));
                stage = "ResumeThread";
                if (ResumeThread(thread) == uint.MaxValue)
                    throw Failure("ResumeThread", Marshal.GetLastWin32Error());
                stage = "WaitForSingleObject(app child)";
                var wait = WaitForSingleObject(process, uint.MaxValue);
                if (wait != 0) throw Failure("WaitForSingleObject(app child)", Marshal.GetLastWin32Error());
                stage = "GetExitCodeProcess(app child)";
                if (!GetExitCodeProcess(process, out var exitCode))
                    throw Failure("GetExitCodeProcess(app child)", Marshal.GetLastWin32Error());
                stage = "Write launcher exit result";
                WriteResult(launchResultPath,
                    new PublicationLaunchResult((int)info.ProcessId, true, unchecked((int)exitCode),
                        null, null, null, null));
                return exitCode == 0 ? 0 : 1;
            }
            finally { Marshal.FreeHGlobal(desktopPath); }
        }
        catch (Exception error)
        {
            var launcherError = error as LauncherException;
            var win32 = error as Win32Exception;
            var call = launcherError?.Call ?? win32?.Message ?? stage;
            int? code = launcherError?.Code ?? win32?.NativeErrorCode;
            var nativeStatus = launcherError?.NativeStatus;
            WriteResult(launchResultPath, new PublicationLaunchResult(null, true, 1,
                call, code, nativeStatus, error.Message));
            return 1;
        }
    }

    private static SafeAccessTokenHandle CreateS4UToken(string domain, string user)
    {
        using var privilege = new PrivilegeScope("Create a validation logon", "SeTcbPrivilege");
        using var origin = new NativeLsaString("RooIndustriesValidation");
        using var packageName = new NativeLsaString("MICROSOFT_AUTHENTICATION_PACKAGE_V1_0");
        var status = LsaRegisterLogonProcess(ref origin.Value, out var lsa, out _);
        if (status != 0) throw LsaFailure("LsaRegisterLogonProcess", status);
        SafeAccessTokenHandle? token = null;
        SafeAccessTokenHandle? result = null;
        IntPtr profile = IntPtr.Zero;
        try
        {
            status = LsaLookupAuthenticationPackage(lsa, ref packageName.Value, out var package);
            if (status != 0) throw LsaFailure("LsaLookupAuthenticationPackage", status);
            var userBytes = Encoding.Unicode.GetBytes(user + '\0');
            var domainBytes = Encoding.Unicode.GetBytes(domain + '\0');
            if (userBytes.Length > ushort.MaxValue)
                throw new ArgumentOutOfRangeException(nameof(user));
            if (domainBytes.Length > ushort.MaxValue)
                throw new ArgumentOutOfRangeException(nameof(domain));
            var structureLength = Marshal.SizeOf<S4ULogon>();
            var informationLength = checked(structureLength + userBytes.Length + domainBytes.Length);
            var information = Marshal.AllocHGlobal(informationLength);
            try
            {
                var userBuffer = IntPtr.Add(information, structureLength);
                var domainBuffer = IntPtr.Add(userBuffer, userBytes.Length);
                Marshal.Copy(userBytes, 0, userBuffer, userBytes.Length);
                Marshal.Copy(domainBytes, 0, domainBuffer, domainBytes.Length);
                var logon = new S4ULogon
                {
                    MessageType = 12,
                    UserPrincipalName = new UnicodeString
                    {
                        Length = (ushort)(userBytes.Length - 2),
                        MaximumLength = (ushort)userBytes.Length,
                        Buffer = userBuffer
                    },
                    DomainName = new UnicodeString
                    {
                        Length = (ushort)(domainBytes.Length - 2),
                        MaximumLength = (ushort)domainBytes.Length,
                        Buffer = domainBuffer
                    }
                };
                Marshal.StructureToPtr(logon, information, false);
                var source = new TokenSource { SourceName = new byte[8] };
                Array.Copy(Encoding.ASCII.GetBytes("PVUVal"), source.SourceName, 6);
                source.SourceIdentifier = new Luid
                {
                    Low = unchecked((uint)Environment.ProcessId),
                    High = Environment.TickCount
                };
                status = LsaLogonUser(lsa, ref origin.Value, 4, package, information,
                    (uint)informationLength, IntPtr.Zero, ref source, out profile,
                    out _, out _, out token, out _, out var subStatus);
                if (profile != IntPtr.Zero)
                {
                    LsaFreeReturnBuffer(profile);
                    profile = IntPtr.Zero;
                }
                if (status != 0)
                    throw LsaFailure("LsaLogonUser(MSV1_0 S4U)", status, subStatus);
                if (token is null || token.IsInvalid)
                    throw new LauncherException("LsaLogonUser(MSV1_0 S4U)", 0, null,
                        "LsaLogonUser returned no token.");
                if (ReadTokenValue<int>(token, 8, "TokenType") != 1)
                    throw new LauncherException("LsaLogonUser(MSV1_0 S4U) primary token", 0, null,
                        "LsaLogonUser did not return a primary token.");
                result = token;
                token = null;
            }
            finally { Marshal.FreeHGlobal(information); }
        }
        catch
        {
            token?.Dispose();
            throw;
        }
        finally
        {
            if (profile != IntPtr.Zero) LsaFreeReturnBuffer(profile);
            var deregistered = LsaDeregisterLogonProcess(lsa);
            token?.Dispose();
            if (deregistered != 0)
            {
                result?.Dispose();
                throw LsaFailure("LsaDeregisterLogonProcess", deregistered);
            }
        }
        return result ?? throw new InvalidOperationException("LsaLogonUser returned no primary token.");
    }

    private static SafeWindowStationHandle CreateStation(string name, SecurityIdentifier logonSid)
    {
        var descriptor = CreateDescriptor(logonSid, 0x37f);
        try
        {
            var attributes = new SecurityAttributes
            {
                Length = Marshal.SizeOf<SecurityAttributes>(),
                Descriptor = descriptor
            };
            var station = CreateWindowStationNative(name, 0, 0x37f, ref attributes);
            if (station.IsInvalid) throw Failure("CreateWindowStationW", Marshal.GetLastWin32Error());
            return station;
        }
        finally { LocalFree(descriptor); }
    }

    private static SafeDesktopHandle CreateDesktopOnStation(SafeWindowStationHandle station,
        string desktopName, SecurityIdentifier logonSid)
    {
        var previous = GetProcessWindowStation();
        if (previous == IntPtr.Zero) throw Failure("GetProcessWindowStation", Marshal.GetLastWin32Error());
        if (!SetProcessWindowStation(station))
            throw Failure("SetProcessWindowStation(private)", Marshal.GetLastWin32Error());
        SafeDesktopHandle? desktop = null;
        try
        {
            var descriptor = CreateDescriptor(logonSid, 0x1ff);
            try
            {
                var attributes = new SecurityAttributes
                {
                    Length = Marshal.SizeOf<SecurityAttributes>(),
                    Descriptor = descriptor
                };
                desktop = CreateDesktopNative(desktopName, IntPtr.Zero, IntPtr.Zero,
                    0, 0x1ff, ref attributes);
                if (desktop.IsInvalid)
                    throw Failure("CreateDesktopW", Marshal.GetLastWin32Error());
            }
            finally { LocalFree(descriptor); }
        }
        catch
        {
            desktop?.Dispose();
            throw;
        }
        finally
        {
            if (!SetProcessWindowStation(previous))
            {
                var error = Marshal.GetLastWin32Error();
                desktop?.Dispose();
                throw Failure("SetProcessWindowStation(restore)", error);
            }
        }
        return desktop!;
    }

    private static IntPtr CreateDescriptor(SecurityIdentifier logonSid, uint access)
    {
        var sddl = "D:P(A;;0x" + access.ToString("X8") + ";;;" + logonSid.Value +
            ")(A;;0x" + access.ToString("X8") + ";;;SY)";
        if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out var descriptor, out _))
            throw Failure("ConvertStringSecurityDescriptorToSecurityDescriptorW",
                Marshal.GetLastWin32Error());
        return descriptor;
    }

    private static SafeJobHandle CreateJob()
    {
        var job = CreateJobObject(IntPtr.Zero, null);
        if (job.IsInvalid) throw Failure("CreateJobObjectW", Marshal.GetLastWin32Error());
        return job;
    }

    private static SecurityIdentifier GetLogonSid(SafeAccessTokenHandle token)
    {
        var size = GetTokenInfoSize(token, 2, "TokenGroups");
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            if (!GetTokenInformation(token, 2, buffer, size, out _))
                throw Failure("GetTokenInformation(TokenGroups)", Marshal.GetLastWin32Error());
            var count = Marshal.ReadInt32(buffer);
            var offset = Marshal.OffsetOf<TokenGroupsHeader>(nameof(TokenGroupsHeader.First)).ToInt32();
            var entrySize = Marshal.SizeOf<SidAndAttributes>();
            for (var index = 0; index < count; index++)
            {
                var entry = Marshal.PtrToStructure<SidAndAttributes>(
                    IntPtr.Add(buffer, offset + index * entrySize));
                if ((entry.Attributes & 0xc0000000) == 0xc0000000)
                    return new SecurityIdentifier(entry.Sid);
            }
            throw new InvalidOperationException("The S4U token has no logon SID.");
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static uint ReadIntegrityRid(SafeAccessTokenHandle token)
    {
        var size = GetTokenInfoSize(token, 25, "TokenIntegrityLevel");
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            if (!GetTokenInformation(token, 25, buffer, size, out _))
                throw Failure("GetTokenInformation(TokenIntegrityLevel)", Marshal.GetLastWin32Error());
            var label = Marshal.PtrToStructure<SidAndAttributes>(buffer);
            var count = GetSidSubAuthorityCount(label.Sid);
            if (count == IntPtr.Zero) throw Failure("GetSidSubAuthorityCount", Marshal.GetLastWin32Error());
            var subAuthorityCount = Marshal.ReadByte(count);
            if (subAuthorityCount == 0)
                throw new InvalidOperationException("The token integrity SID has no subauthorities.");
            var last = GetSidSubAuthority(label.Sid, (uint)(subAuthorityCount - 1));
            if (last == IntPtr.Zero) throw Failure("GetSidSubAuthority", Marshal.GetLastWin32Error());
            return unchecked((uint)Marshal.ReadInt32(last));
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static T ReadTokenValue<T>(SafeAccessTokenHandle token, int informationClass, string name)
        where T : struct
    {
        var size = Marshal.SizeOf<T>();
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            if (!GetTokenInformation(token, informationClass, buffer, size, out var returned))
                throw Failure("GetTokenInformation(" + name + ")", Marshal.GetLastWin32Error());
            if (returned != size)
                throw new InvalidOperationException("GetTokenInformation(" + name +
                    ") returned an unexpected structure length.");
            return Marshal.PtrToStructure<T>(buffer);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static int GetTokenInfoSize(SafeAccessTokenHandle token, int informationClass, string name)
    {
        if (GetTokenInformation(token, informationClass, IntPtr.Zero, 0, out var size))
            throw new InvalidOperationException("GetTokenInformation(" + name +
                ") unexpectedly succeeded without a buffer.");
        var error = Marshal.GetLastWin32Error();
        if (error != 122 || size <= 0)
            throw Failure("GetTokenInformation(" + name + " size)", error);
        return size;
    }

    private static (string Domain, string User) CurrentAccount()
    {
        using var identity = WindowsIdentity.GetCurrent();
        var value = identity.Name ?? throw new InvalidOperationException("The runner account is unknown.");
        var separator = value.LastIndexOf('\\');
        if (separator <= 0 || separator == value.Length - 1)
            throw new InvalidOperationException("The runner account name is not domain-qualified.");
        return (value[..separator], value[(separator + 1)..]);
    }

    private PublicationLaunchResult? ReadResult()
    {
        if (!File.Exists(launchResultPath)) return null;
        return JsonSerializer.Deserialize<PublicationLaunchResult>(File.ReadAllText(launchResultPath));
    }

    private static InvalidOperationException LauncherFailure(PublicationLaunchResult? result)
    {
        if (result is null) return new InvalidOperationException("The SYSTEM launcher returned no result.");
        var code = result.ErrorCode.HasValue ? " with code 0x" + result.ErrorCode.Value.ToString("X8") : "";
        var status = result.NativeStatus.HasValue
            ? " (NTSTATUS 0x" + result.NativeStatus.Value.ToString("X8") + ")" : "";
        return new InvalidOperationException("The SYSTEM launcher failed at " + result.ErrorCall +
            code + status + ": " + result.ErrorText);
    }

    private InvalidOperationException ChildStartFailure(PublicationLaunchResult? result)
    {
        var code = result?.ExitCode ?? 1;
        var detail = File.Exists(errorPath) ? " " + File.ReadAllText(errorPath) : "";
        return new InvalidOperationException("CreateProcessAsUserW app child startup exited with 0x" +
            code.ToString("X8") + "." + detail);
    }

    private static LauncherException LsaFailure(string call, uint status, int subStatus = 0)
    {
        var error = unchecked((int)LsaNtStatusToWinError(status));
        var detail = "NTSTATUS 0x" + status.ToString("X8");
        if (subStatus != 0) detail += ", substatus 0x" + subStatus.ToString("X8");
        return new LauncherException(call, error, status, detail);
    }

    private static LauncherException Failure(string call, int code) =>
        new(call, code, null, call + " failed with Win32 " + code + ".");

    private static void WriteResult(string path, PublicationLaunchResult result)
    {
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(result));
        File.Move(temporary, path, true);
    }

    private static object? Call(object target, string name, params object?[] arguments)
    {
        try
        {
            return target.GetType().InvokeMember(name, BindingFlags.InvokeMethod, null, target, arguments);
        }
        catch (Exception error) { throw SchedulerFailure(name, error); }
    }

    private static object? Get(object target, string name)
    {
        try { return target.GetType().InvokeMember(name, BindingFlags.GetProperty, null, target, null); }
        catch (Exception error) { throw SchedulerFailure(name, error); }
    }

    private static void Set(object? target, string name, object? value)
    {
        if (target is null) throw new InvalidOperationException("Task Scheduler returned no " + name + ".");
        try
        {
            target.GetType().InvokeMember(name, BindingFlags.SetProperty, null, target, [value]);
        }
        catch (Exception error) { throw SchedulerFailure(name, error); }
    }

    private static InvalidOperationException SchedulerFailure(string operation, Exception error)
    {
        var inner = error is TargetInvocationException { InnerException: Exception cause }
            ? cause : error;
        return new InvalidOperationException("Task Scheduler " + operation +
            " failed with HRESULT 0x" + inner.HResult.ToString("X8") + ".", inner);
    }

    private static void Release(object? value)
    {
        if (value is not null && Marshal.IsComObject(value)) Marshal.FinalReleaseComObject(value);
    }

    public void Dispose()
    {
        var errors = new List<Exception>();
        if (process is not null)
        {
            try
            {
                if (!process.HasExited)
                {
                    process.Kill(true);
                    if (!process.WaitForExit(10000))
                        throw new TimeoutException("The publication app child did not stop.");
                }
            }
            catch (Exception error) { errors.Add(error); }
            finally { process.Dispose(); process = null; }
        }
        var task = runningTask ?? registeredTask;
        if (task is not null && runRequested)
        {
            try
            {
                var state = Convert.ToInt32(Get(task, "State"));
                if (state is 2 or 4)
                {
                    Call(task, "Stop", 0);
                    var stopped = Stopwatch.StartNew();
                    while (state is 2 or 4 && stopped.Elapsed < TimeSpan.FromSeconds(10))
                    {
                        Thread.Sleep(50);
                        state = Convert.ToInt32(Get(task, "State"));
                    }
                    if (state is 2 or 4)
                        throw new TimeoutException("The SYSTEM publication task did not stop.");
                }
            }
            catch (Exception error) { errors.Add(error); }
        }
        if (registered && folder is not null)
        {
            try { Call(folder, "DeleteTask", taskName, 0); }
            catch (Exception error) { errors.Add(error); }
        }
        Release(runningTask);
        Release(registeredTask);
        Release(folder);
        Release(scheduler);
        runningTask = null;
        registeredTask = null;
        folder = null;
        scheduler = null;
        if (errors.Count != 0)
            throw new AggregateException("The publication app launcher cleanup failed.", errors);
    }

    private sealed class LauncherException(string call, int code, uint? nativeStatus, string detail)
        : Exception(detail)
    {
        internal string Call { get; } = call;
        internal int Code { get; } = code;
        internal uint? NativeStatus { get; } = nativeStatus;
    }

    private sealed class NativeLsaString : IDisposable
    {
        private readonly IntPtr buffer;
        internal LsaString Value;

        internal NativeLsaString(string value)
        {
            var bytes = Encoding.ASCII.GetBytes(value);
            buffer = Marshal.AllocHGlobal(bytes.Length + 1);
            Marshal.Copy(bytes, 0, buffer, bytes.Length);
            Marshal.WriteByte(buffer, bytes.Length, 0);
            Value = new LsaString
            {
                Length = (ushort)bytes.Length,
                MaximumLength = (ushort)(bytes.Length + 1),
                Buffer = buffer
            };
        }

        public void Dispose() => Marshal.FreeHGlobal(buffer);
    }

    private sealed class SafeKernelHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        internal SafeKernelHandle(IntPtr handle) : base(true) => SetHandle(handle);
        protected override bool ReleaseHandle() => CloseHandle(handle);
    }

    private sealed class SafeJobHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        internal SafeJobHandle() : base(true) { }
        protected override bool ReleaseHandle() => CloseHandle(handle);
    }

    private sealed class SafeWindowStationHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        internal SafeWindowStationHandle() : base(true) { }
        protected override bool ReleaseHandle() => CloseWindowStation(handle);
    }

    private sealed class SafeDesktopHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        internal SafeDesktopHandle() : base(true) { }
        protected override bool ReleaseHandle() => CloseDesktop(handle);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct LsaString { internal ushort Length; internal ushort MaximumLength; internal IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    private struct UnicodeString { internal ushort Length; internal ushort MaximumLength; internal IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    private struct S4ULogon
    {
        internal int MessageType;
        internal uint Flags;
        internal UnicodeString UserPrincipalName;
        internal UnicodeString DomainName;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Luid { internal uint Low; internal int High; }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenSource
    {
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 8)] internal byte[] SourceName;
        internal Luid SourceIdentifier;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct QuotaLimits
    {
        internal UIntPtr PagedPoolLimit;
        internal UIntPtr NonPagedPoolLimit;
        internal UIntPtr MinimumWorkingSetSize;
        internal UIntPtr MaximumWorkingSetSize;
        internal UIntPtr PagefileLimit;
        internal long TimeLimit;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenElevation { internal uint Value; }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenStatistics
    {
        internal Luid TokenId;
        internal Luid AuthenticationId;
        internal long ExpirationTime;
        internal int TokenType;
        internal int ImpersonationLevel;
        internal uint DynamicCharged;
        internal uint DynamicAvailable;
        internal uint GroupCount;
        internal uint PrivilegeCount;
        internal Luid ModifiedId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SidAndAttributes { internal IntPtr Sid; internal uint Attributes; }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenGroupsHeader { internal uint Count; internal SidAndAttributes First; }

    [StructLayout(LayoutKind.Sequential)]
    private struct SecurityAttributes
    {
        internal int Length;
        internal IntPtr Descriptor;
        internal int Inherit;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct StartupInfo
    {
        internal uint Size;
        internal IntPtr Reserved;
        internal IntPtr Desktop;
        internal IntPtr Title;
        internal uint X;
        internal uint Y;
        internal uint XSize;
        internal uint YSize;
        internal uint XCountChars;
        internal uint YCountChars;
        internal uint FillAttribute;
        internal uint Flags;
        internal ushort ShowWindow;
        internal ushort Reserved2;
        internal IntPtr Reserved2Pointer;
        internal IntPtr StandardInput;
        internal IntPtr StandardOutput;
        internal IntPtr StandardError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        internal IntPtr Process;
        internal IntPtr Thread;
        internal uint ProcessId;
        internal uint ThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JobBasicLimitInformation
    {
        internal long PerProcessUserTimeLimit;
        internal long PerJobUserTimeLimit;
        internal uint LimitFlags;
        internal UIntPtr MinimumWorkingSetSize;
        internal UIntPtr MaximumWorkingSetSize;
        internal uint ActiveProcessLimit;
        internal UIntPtr Affinity;
        internal uint PriorityClass;
        internal uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JobIoCounters
    {
        internal ulong ReadOperationCount;
        internal ulong WriteOperationCount;
        internal ulong OtherOperationCount;
        internal ulong ReadTransferCount;
        internal ulong WriteTransferCount;
        internal ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JobExtendedLimitInformation
    {
        internal JobBasicLimitInformation Basic;
        internal JobIoCounters Io;
        internal UIntPtr ProcessMemoryLimit;
        internal UIntPtr JobMemoryLimit;
        internal UIntPtr PeakProcessMemoryUsed;
        internal UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("secur32.dll", SetLastError = false)]
    private static extern uint LsaRegisterLogonProcess(ref LsaString name, out IntPtr handle,
        out uint securityMode);

    [DllImport("secur32.dll", SetLastError = false)]
    private static extern uint LsaLookupAuthenticationPackage(IntPtr handle, ref LsaString packageName,
        out uint package);

    [DllImport("secur32.dll", SetLastError = false)]
    private static extern uint LsaLogonUser(IntPtr handle, ref LsaString origin, int logonType,
        uint package, IntPtr information, uint informationLength, IntPtr localGroups,
        ref TokenSource source, out IntPtr profile, out uint profileLength, out Luid logonId,
        out SafeAccessTokenHandle token, out QuotaLimits quotas, out int subStatus);

    [DllImport("secur32.dll", SetLastError = false)]
    private static extern uint LsaDeregisterLogonProcess(IntPtr handle);

    [DllImport("secur32.dll", SetLastError = false)]
    private static extern uint LsaFreeReturnBuffer(IntPtr buffer);

    [DllImport("advapi32.dll", SetLastError = false)]
    private static extern uint LsaNtStatusToWinError(uint status);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(SafeAccessTokenHandle token, int informationClass,
        IntPtr information, int informationLength, out int returnedLength);

    [DllImport("advapi32.dll", EntryPoint = "ConvertStringSecurityDescriptorToSecurityDescriptorW",
        CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string sddl,
        uint revision, out IntPtr descriptor, out uint size);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr LocalFree(IntPtr memory);

    [DllImport("advapi32.dll", EntryPoint = "CreateProcessAsUserW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern bool CreateProcessAsUser(SafeAccessTokenHandle token, string application,
        StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles,
        uint creationFlags, IntPtr environment, string currentDirectory, ref StartupInfo startup,
        out ProcessInformation process);

    [DllImport("advapi32.dll", EntryPoint = "CreateWindowStationW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern SafeWindowStationHandle CreateWindowStationNative(string name, uint flags,
        uint desiredAccess, ref SecurityAttributes attributes);

    [DllImport("user32.dll", EntryPoint = "CreateDesktopW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern SafeDesktopHandle CreateDesktopNative(string name, IntPtr device,
        IntPtr mode, uint flags, uint desiredAccess, ref SecurityAttributes attributes);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr GetProcessWindowStation();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetProcessWindowStation(SafeWindowStationHandle station);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetProcessWindowStation(IntPtr station);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseWindowStation(IntPtr station);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseDesktop(IntPtr desktop);

    [DllImport("kernel32.dll", EntryPoint = "CreateJobObjectW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern SafeJobHandle CreateJobObject(IntPtr attributes, string? name);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(SafeJobHandle job, int informationClass,
        ref JobExtendedLimitInformation information, int informationLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(SafeJobHandle job, SafeKernelHandle process);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(SafeKernelHandle process, uint exitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint ResumeThread(SafeKernelHandle thread);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(SafeKernelHandle handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(SafeKernelHandle process, out uint exitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint index);
}
