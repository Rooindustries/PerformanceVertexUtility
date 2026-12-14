using System.ComponentModel;
using System.Diagnostics;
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
    private readonly string? probeResultPath;
    private readonly string taskName = "RooIndustries-Publication-" + Guid.NewGuid().ToString("N");
    private readonly List<object> parts = new();
    private object? scheduler;
    private object? folder;
    private object? registeredTask;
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
        probeResultPath = null;
    }

    internal PublicationAppLaunch(string runtime, string probeResultPath)
    {
        this.runtime = runtime;
        inputPath = "";
        savePath = "";
        readyPath = "";
        goPath = "";
        errorPath = "";
        launchResultPath = "";
        this.probeResultPath = probeResultPath;
    }

    internal Process Process => process ??
        throw new InvalidOperationException("The publication app child has not become ready.");

    internal void Start()
    {
        var account = CurrentAccount();
        var command = probeResultPath is null
            ? PublicationAccessChecks.ValidationCommand(runtime, "--publication-app-launcher", account.Domain,
                account.User, runtime, inputPath, savePath, readyPath, goPath, errorPath, launchResultPath)
            : PublicationAccessChecks.ValidationCommand(runtime, "--publication-app-desktop-probe-launcher",
                account.Domain, account.User, runtime, probeResultPath, ReadCurrentTokenFacts().UserSid);
        var type = Type.GetTypeFromProgID("Schedule.Service", true)!;
        scheduler = Own(Activator.CreateInstance(type) ??
            throw new InvalidOperationException("Task Scheduler could not be created."));
        RooIndustriesTaskSchedulerTypeInfo.Call(scheduler, "Connect");
        folder = Own(RooIndustriesTaskSchedulerTypeInfo.Call(scheduler, "GetFolder", @"\") ??
            throw new InvalidOperationException("Task Scheduler returned no root folder."));
        var definition = Own(RooIndustriesTaskSchedulerTypeInfo.Call(scheduler, "NewTask", 0) ??
            throw new InvalidOperationException("Task Scheduler returned no task definition."));
        var registrationInfo = Part(definition, "RegistrationInfo", "Description");
        RooIndustriesTaskSchedulerTypeInfo.Set(registrationInfo, "Description",
            "Publication access validation launcher");
        var principal = Part(definition, "Principal", "UserId");
        RooIndustriesTaskSchedulerTypeInfo.Set(principal, "UserId", "SYSTEM");
        RooIndustriesTaskSchedulerTypeInfo.Set(principal, "LogonType", 5);
        RooIndustriesTaskSchedulerTypeInfo.Set(principal, "RunLevel", 1);
        var settings = Part(definition, "Settings", "Enabled");
        RooIndustriesTaskSchedulerTypeInfo.Set(settings, "Enabled", true);
        RooIndustriesTaskSchedulerTypeInfo.Set(settings, "AllowDemandStart", true);
        RooIndustriesTaskSchedulerTypeInfo.Set(settings, "DisallowStartIfOnBatteries", false);
        RooIndustriesTaskSchedulerTypeInfo.Set(settings, "StopIfGoingOnBatteries", false);
        RooIndustriesTaskSchedulerTypeInfo.Set(settings, "ExecutionTimeLimit", "PT10M");
        RooIndustriesTaskSchedulerTypeInfo.Set(settings, "MultipleInstances", 2);
        var actions = Own(RooIndustriesTaskSchedulerTypeInfo.Get(definition, "Actions") ??
            throw new InvalidOperationException("Task Scheduler returned no actions."));
        var action = Own(RooIndustriesTaskSchedulerTypeInfo.Call(actions, "Create", 0) ??
            throw new InvalidOperationException("Task Scheduler returned no Path."));
        RooIndustriesTaskSchedulerTypeInfo.Set(action, "Path", command.Executable);
        RooIndustriesTaskSchedulerTypeInfo.Set(action, "Arguments", command.Arguments);
        RooIndustriesTaskSchedulerTypeInfo.Set(action, "WorkingDirectory", runtime);
        registeredTask = Own(RooIndustriesTaskSchedulerTypeInfo.Call(folder, "RegisterTaskDefinition", taskName,
            definition, 2, "SYSTEM", null, 5, null) ??
            throw new InvalidOperationException("Task Scheduler returned no registered task."));
        registered = true;
        started = Stopwatch.StartNew();
        runRequested = true;
        Own(RooIndustriesTaskSchedulerTypeInfo.Call(registeredTask, "Run", new object?[] { null }) ??
            throw new InvalidOperationException("Task Scheduler returned no running task."));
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

    internal string WaitForProbe(TimeSpan timeout)
    {
        var path = probeResultPath ?? throw new InvalidOperationException("This launcher is not a desktop probe.");
        var clock = Stopwatch.StartNew();
        while (!File.Exists(path))
        {
            if (clock.Elapsed >= timeout)
                throw new TimeoutException("The SYSTEM desktop probe did not finish within " +
                    timeout.TotalSeconds.ToString("0") + " seconds.");
            Thread.Sleep(50);
        }
        return File.ReadAllText(path);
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
            stage = "CreateProcessAsUserW";
            var command = PublicationAccessChecks.ValidationCommand(runtime,
                "--publication-app-save-child", inputPath, savePath, readyPath, goPath, errorPath);
            var commandLine = new StringBuilder(command.CommandLine);
            var desktopPath = Marshal.StringToHGlobalUni(stationName + "\\" + desktopName);
            SafeProcessHandle? process = null;
            SafeWaitHandle? thread = null;
            IDisposable? job = null;
            var jobAttempted = false;
            Exception? launchError = null;
            var result = 1;
            try
            {
                try
                {
                    var startup = new PublicationAccessChecks.StartupInfo
                    {
                        Size = (uint)Marshal.SizeOf<PublicationAccessChecks.StartupInfo>(),
                        Desktop = desktopPath
                    };
                    PublicationAccessChecks.ProcessInformation info;
                    uint processId = 0;
                    var privilege = new PrivilegeScope("Create a validation app child",
                        "SeAssignPrimaryTokenPrivilege", "SeIncreaseQuotaPrivilege");
                    Exception? privilegeError = null;
                    try
                    {
                        if (!CreateProcessAsUser(token, command.Executable, commandLine, IntPtr.Zero, IntPtr.Zero,
                            false, 0x08000004, IntPtr.Zero, runtime, ref startup, out info))
                            throw Failure("CreateProcessAsUserW", Marshal.GetLastWin32Error());
                        process = new SafeProcessHandle(info.Process, true);
                        thread = new SafeWaitHandle(info.Thread, true);
                        processId = info.ProcessId;
                        stage = "AssignProcessToJobObject";
                        jobAttempted = true;
                        job = OwnJob(process);
                    }
                    catch (Exception error) { privilegeError = error; }
                    if (privilegeError is null) stage = "PrivilegeScope.Dispose";
                    try { privilege.Dispose(); }
                    catch (Exception restoreError) { privilegeError = CombineFailure(privilegeError, restoreError); }
                    if (privilegeError is not null) throw privilegeError;

                    stage = "Write launcher process ID";
                    WriteResult(launchResultPath,
                        new PublicationLaunchResult((int)processId, false, null, null, null, null, null));
                    stage = "ResumeThread";
                    if (ResumeThread(thread!) == uint.MaxValue)
                        throw Failure("ResumeThread", Marshal.GetLastWin32Error());
                    stage = "WaitForSingleObject(app child)";
                    var wait = PublicationAccessChecks.WaitForSingleObject(
                        process!.DangerousGetHandle(), uint.MaxValue);
                    if (wait != 0) throw Failure("WaitForSingleObject(app child)", Marshal.GetLastWin32Error());
                    stage = "GetExitCodeProcess(app child)";
                    if (!PublicationAccessChecks.GetExitCodeProcess(process!.DangerousGetHandle(), out var exitCode))
                        throw Failure("GetExitCodeProcess(app child)", Marshal.GetLastWin32Error());
                    stage = "Write launcher exit result";
                    WriteResult(launchResultPath,
                        new PublicationLaunchResult((int)processId, true, unchecked((int)exitCode),
                            null, null, null, null));
                    result = exitCode == 0 ? 0 : 1;
                }
                catch (Exception error) { launchError = error; }
            }
            finally
            {
                if (process is not null && job is null && !jobAttempted)
                {
                    jobAttempted = true;
                    try { job = OwnJob(process); }
                    catch (Exception error) { launchError = CombineFailure(launchError, error); }
                }
                launchError = DisposeOwned(launchError, job);
                launchError = DisposeOwned(launchError, thread);
                launchError = DisposeOwned(launchError, process);
                Marshal.FreeHGlobal(desktopPath);
            }
            if (launchError is not null) throw launchError;
            return result;
        }
        catch (Exception error)
        {
            var original = error;
            while (original is AggregateException aggregate && aggregate.InnerExceptions.Count != 0)
                original = aggregate.InnerExceptions[0];
            var launcherError = original as LauncherException;
            var win32 = original as Win32Exception;
            var call = launcherError?.Call ?? stage;
            int? code = launcherError?.Code ?? win32?.NativeErrorCode;
            var nativeStatus = launcherError?.NativeStatus;
            WriteResult(launchResultPath, new PublicationLaunchResult(null, true, 1,
                call, code, nativeStatus, error.Message));
            return 1;
        }
    }

    internal static int RunDesktopProbe()
    {
        var lines = new List<string>();
        var failed = false;
        var cleanup = "cleanup ok";
        string? directory = null;
        PublicationAppLaunch? launcher = null;
        try
        {
            var executable = Environment.ProcessPath ??
                throw new InvalidOperationException("The validation executable is unknown.");
            var runtime = Path.GetDirectoryName(executable) ??
                throw new InvalidOperationException("The validation runtime directory is unknown.");
            directory = Path.Combine(Path.GetTempPath(), "RooIndustriesValidation-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(directory);
            var resultPath = Path.Combine(directory, "desktop-probe.result");
            launcher = new PublicationAppLaunch(runtime, resultPath);
            launcher.Start();
            lines.AddRange(launcher.WaitForProbe(TimeSpan.FromMinutes(8))
                .Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries));
            failed = lines.Any(line => line.StartsWith("probe failed:", StringComparison.OrdinalIgnoreCase));
        }
        catch (Exception error)
        {
            failed = true;
            lines.Add("probe failed: " + FormatProbeException(error));
        }
        try { launcher?.Dispose(); }
        catch (Exception error)
        {
            cleanup = "cleanup failed: " + FormatProbeException(error);
            failed = true;
        }
        try
        {
            if (directory is not null && Directory.Exists(directory)) Directory.Delete(directory, true);
            if (directory is not null && Directory.Exists(directory))
                throw new IOException("The desktop probe directory still exists.");
        }
        catch (Exception error)
        {
            cleanup = "cleanup failed: " + FormatProbeException(error);
            failed = true;
        }
        foreach (var line in lines) Console.WriteLine(line);
        Console.WriteLine(cleanup);
        return failed ? 1 : 0;
    }

    internal static int RunDesktopProbeLauncher(string domain, string user, string runtime,
        string resultPath, string runnerSidValue)
    {
        var lines = new List<string>();
        var result = 0;
        try
        {
            using (var identity = WindowsIdentity.GetCurrent(TokenAccessLevels.Query))
            {
                if (!identity.IsSystem)
                    throw new LauncherException("Task Scheduler SYSTEM principal", 0, null,
                        "The launcher is not running as SYSTEM.");
            }
            using var source = CreateS4UToken(domain, user);
            using var token = PublicationAccessChecks.StandardUser(source, true);
            var logonSid = GetLogonSid(token);
            var userSid = ReadTokenUserSid(token);
            var runnerSid = new SecurityIdentifier(runnerSidValue);
            var tokenSessionId = ReadTokenValue<int>(token, 12, "TokenSessionId");
            var integrityRid = ReadIntegrityRid(token);
            var logonAttributes = ReadTokenGroupAttributes(token, logonSid);
            var adminsSid = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
            var adminAttributes = ReadTokenGroupAttributes(token, adminsSid);
            var launcherSessionId = ReadCurrentSessionId();
            var sddlAceSid = logonSid.Value;
            var logonMatchesAce = StringComparer.OrdinalIgnoreCase.Equals(logonSid.Value, sddlAceSid);
            var userMatchesRunner = userSid == runnerSid;
            lines.Add("token session id: " + tokenSessionId.ToString(System.Globalization.CultureInfo.InvariantCulture));
            lines.Add("token integrity RID: 0x" + integrityRid.ToString("X8"));
            lines.Add("token logon SID group attributes: 0x" + logonAttributes.ToString("X8"));
            lines.Add("token Administrators group attributes: 0x" + adminAttributes.ToString("X8"));
            lines.Add("logon SID == SDDL ACE SID: " + logonMatchesAce.ToString().ToLowerInvariant());
            lines.Add("token user == runner user: " + userMatchesRunner.ToString().ToLowerInvariant());
            lines.Add("launcher process session id: " + launcherSessionId.ToString(System.Globalization.CultureInfo.InvariantCulture));
            lines.Add("station session id: " + launcherSessionId.ToString(System.Globalization.CultureInfo.InvariantCulture));
            if (!logonMatchesAce) lines.Add("MISMATCH logon SID does not match the SDDL ACE SID");
            if (!userMatchesRunner) lines.Add("MISMATCH token user does not match the runner user");
            if (tokenSessionId != launcherSessionId)
                lines.Add("MISMATCH token session id does not match the station session id");

            var rows = new[]
            {
                new DesktopProbeRow("a", false, false, false, 0x08000004, true),
                new DesktopProbeRow("b", true, false, false, 0x08000004, true),
                new DesktopProbeRow("c", false, true, false, 0x08000004, false),
                new DesktopProbeRow("d", false, false, true, 0x08000004, false),
                new DesktopProbeRow("e", false, false, false, 0x00000004, false)
            };
            foreach (var row in rows)
            {
                try
                {
                    RunDesktopProbeRow(row, token, runtime, logonSid, userSid, lines, domain, user,
                        runnerSidValue);
                }
                catch (Exception error)
                {
                    lines.Add(row.Name + ": " + FormatProbeException(error, domain, user, runnerSidValue));
                }
            }
        }
        catch (Exception error)
        {
            result = 1;
            lines.Add("probe failed: " + FormatProbeException(error, domain, user, runnerSidValue));
        }
        try { WriteProbeResult(resultPath, lines); }
        catch (Exception error)
        {
            Console.WriteLine("probe result write failed: " + FormatProbeException(error, domain, user,
                runnerSidValue));
            return 1;
        }
        return result;
    }

    private static void RunDesktopProbeRow(DesktopProbeRow row, SafeAccessTokenHandle token, string runtime,
        SecurityIdentifier logonSid, SecurityIdentifier userSid, List<string> lines,
        params string[] sensitive)
    {
        using var securityPrivilege = row.ReadLabels
            ? new PrivilegeScope("Inspect validation window object labels", "SeSecurityPrivilege")
            : null;
        var stationName = "RooIndustriesValidation-" + Guid.NewGuid().ToString("N");
        var desktopName = "Publication-" + Guid.NewGuid().ToString("N");
        using var station = CreateStation(stationName, logonSid,
            row.GrantUserDacl ? userSid : null, row.ReadLabels);
        using var desktop = CreateDesktopOnStation(station, desktopName, logonSid,
            row.GrantUserDacl ? userSid : null, row.ReadLabels);

        if (row.AddMediumLabel)
        {
            foreach (var item in new (string Name, SafeHandle Handle)[]
            {
                ("station", station), ("desktop", desktop)
            })
            {
                try { SetMediumMandatoryLabel(item.Handle); }
                catch (Exception error)
                {
                    lines.Add(row.Name + " " + item.Name + " mandatory label set failed: " +
                        FormatProbeException(error, sensitive));
                }
            }
        }

        if (row.ReadLabels)
        {
            foreach (var item in new (string Name, SafeHandle Handle)[]
            {
                ("station", station), ("desktop", desktop)
            })
            {
                try
                {
                    lines.Add(row.Name + " " + item.Name + " mandatory label: " +
                        ReadMandatoryLabel(item.Handle));
                }
                catch (Exception error)
                {
                    lines.Add(row.Name + " " + item.Name + " mandatory label: " +
                        FormatProbeException(error, sensitive));
                }
            }
        }

        var targetDesktop = row.UseServiceDesktop ? ServiceDesktopPath() : stationName + "\\" + desktopName;
        LaunchDesktopProbeChild(row, token, runtime, targetDesktop, lines);
    }

    private static void LaunchDesktopProbeChild(DesktopProbeRow row, SafeAccessTokenHandle token, string runtime,
        string desktopName, List<string> lines)
    {
        var command = PublicationAccessChecks.ValidationCommand(runtime, "--publication-app-desktop-noop");
        var commandLine = new StringBuilder(command.CommandLine);
        var desktopPath = Marshal.StringToHGlobalUni(desktopName);
        SafeProcessHandle? process = null;
        SafeWaitHandle? thread = null;
        Exception? cleanupError = null;
        try
        {
            var startup = new PublicationAccessChecks.StartupInfo
            {
                Size = (uint)Marshal.SizeOf<PublicationAccessChecks.StartupInfo>(),
                Desktop = desktopPath
            };
            PublicationAccessChecks.ProcessInformation info;
            var createError = 0;
            using (new PrivilegeScope("Create a validation app child",
                "SeAssignPrimaryTokenPrivilege", "SeIncreaseQuotaPrivilege"))
            {
                if (!CreateProcessAsUser(token, command.Executable, commandLine, IntPtr.Zero,
                    IntPtr.Zero, false, row.CreationFlags, IntPtr.Zero, runtime, ref startup, out info))
                    createError = Marshal.GetLastWin32Error();
                else
                {
                    process = new SafeProcessHandle(info.Process, true);
                    thread = new SafeWaitHandle(info.Thread, true);
                }
            }
            if (process is null && thread is null)
            {
                lines.Add(row.Name + ": CreateProcessAsUserW Win32 0x" + createError.ToString("X8") +
                    "; child exit code unavailable");
                return;
            }
            if (process is null || thread is null)
                throw new InvalidOperationException("CreateProcessAsUserW returned incomplete process handles.");
            if (ResumeThread(thread) == uint.MaxValue)
                throw Failure("ResumeThread", Marshal.GetLastWin32Error());
            var wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 60000);
            if (wait == 0x102)
            {
                if (!PublicationAccessChecks.TerminateProcess(process.DangerousGetHandle(), 1))
                    throw Failure("TerminateProcess(timed out app child)", Marshal.GetLastWin32Error());
                if (PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), uint.MaxValue) != 0)
                    throw Failure("WaitForSingleObject(terminated app child)", Marshal.GetLastWin32Error());
                lines.Add(row.Name + ": CreateProcessAsUserW ok; child exit code TIMEOUT");
                return;
            }
            if (wait != 0)
                throw Failure("WaitForSingleObject(app child)", Marshal.GetLastWin32Error());
            if (!PublicationAccessChecks.GetExitCodeProcess(process.DangerousGetHandle(), out var exitCode))
                throw Failure("GetExitCodeProcess(app child)", Marshal.GetLastWin32Error());
            lines.Add(row.Name + ": CreateProcessAsUserW ok; child exit code 0x" + exitCode.ToString("X8"));
        }
        finally
        {
            if (process is not null)
            {
                try
                {
                    var wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0);
                    if (wait == 0x102)
                    {
                        if (!PublicationAccessChecks.TerminateProcess(process.DangerousGetHandle(), 1))
                            throw Failure("TerminateProcess(app child cleanup)", Marshal.GetLastWin32Error());
                        if (PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), uint.MaxValue) != 0)
                            throw Failure("WaitForSingleObject(app child cleanup)", Marshal.GetLastWin32Error());
                    }
                    else if (wait != 0)
                        throw Failure("WaitForSingleObject(app child cleanup)", Marshal.GetLastWin32Error());
                }
                catch (Exception error) { cleanupError = CombineFailure(cleanupError, error); }
            }
            cleanupError = DisposeOwned(cleanupError, thread);
            cleanupError = DisposeOwned(cleanupError, process);
            Marshal.FreeHGlobal(desktopPath);
            if (cleanupError is not null)
                System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(cleanupError).Throw();
        }
    }

    private static string ServiceDesktopPath()
    {
        var station = GetProcessWindowStation();
        if (station == IntPtr.Zero) throw Failure("GetProcessWindowStation", Marshal.GetLastWin32Error());
        var desktop = GetThreadDesktop(GetCurrentThreadId());
        if (desktop == IntPtr.Zero) throw Failure("GetThreadDesktop", Marshal.GetLastWin32Error());
        return GetUserObjectName(station) + "\\" + GetUserObjectName(desktop);
    }

    private static string GetUserObjectName(IntPtr handle)
    {
        var value = new StringBuilder(256);
        if (!GetUserObjectInformation(handle, 2, value, value.Capacity * 2, out _))
            throw Failure("GetUserObjectInformation(UOI_NAME)", Marshal.GetLastWin32Error());
        return value.ToString();
    }

    private static uint ReadCurrentSessionId()
    {
        if (!ProcessIdToSessionId((uint)Environment.ProcessId, out var sessionId))
            throw Failure("ProcessIdToSessionId", Marshal.GetLastWin32Error());
        return sessionId;
    }

    private static SecurityIdentifier ReadTokenUserSid(SafeAccessTokenHandle token)
    {
        var size = GetTokenInfoSize(token, 1, "TokenUser");
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            if (!GetTokenInformation(token, 1, buffer, size, out _))
                throw Failure("GetTokenInformation(TokenUser)", Marshal.GetLastWin32Error());
            var user = Marshal.PtrToStructure<PublicationAccessChecks.GroupInfo>(buffer);
            return new SecurityIdentifier(user.Sid);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static uint ReadTokenGroupAttributes(SafeAccessTokenHandle token, SecurityIdentifier target)
    {
        var size = GetTokenInfoSize(token, 2, "TokenGroups");
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            if (!GetTokenInformation(token, 2, buffer, size, out _))
                throw Failure("GetTokenInformation(TokenGroups)", Marshal.GetLastWin32Error());
            var count = Marshal.ReadInt32(buffer);
            var offset = Marshal.OffsetOf<TokenGroupsHeader>(nameof(TokenGroupsHeader.First)).ToInt32();
            var entrySize = Marshal.SizeOf<PublicationAccessChecks.GroupInfo>();
            for (var index = 0; index < count; index++)
            {
                var entry = Marshal.PtrToStructure<PublicationAccessChecks.GroupInfo>(
                    IntPtr.Add(buffer, offset + index * entrySize));
                if (new SecurityIdentifier(entry.Sid) == target) return entry.Attributes;
            }
            throw new InvalidOperationException("A requested token group was not present.");
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static string ReadMandatoryLabel(SafeHandle handle)
    {
        var error = GetSecurityInfo(handle, 6, 0x10, out _, out _, out _, out var sacl,
            out var descriptor);
        if (error != 0)
            throw new Win32Exception((int)error, "GetSecurityInfo(LABEL_SECURITY_INFORMATION) failed.");
        try
        {
            if (sacl == IntPtr.Zero) return "none";
            var count = unchecked((ushort)Marshal.ReadInt16(sacl, 4));
            var offset = 8;
            for (var index = 0; index < count; index++)
            {
                var ace = IntPtr.Add(sacl, offset);
                var aceType = Marshal.ReadByte(ace);
                var aceSize = unchecked((ushort)Marshal.ReadInt16(ace, 2));
                if (aceSize < 8) throw new InvalidOperationException("A security ACE had an invalid size.");
                if (aceType == 17)
                {
                    var policy = unchecked((uint)Marshal.ReadInt32(ace, 4));
                    var rid = ReadSidIntegrityRid(IntPtr.Add(ace, 8));
                    return "RID=0x" + rid.ToString("X8") + " policy=0x" + policy.ToString("X8");
                }
                offset += aceSize;
            }
            return "none";
        }
        finally { LocalFreeNative(descriptor); }
    }

    private static uint ReadSidIntegrityRid(IntPtr sid)
    {
        var count = GetSidSubAuthorityCount(sid);
        if (count == IntPtr.Zero) throw Failure("GetSidSubAuthorityCount", Marshal.GetLastWin32Error());
        var subAuthorityCount = Marshal.ReadByte(count);
        if (subAuthorityCount == 0)
            throw new InvalidOperationException("The integrity SID has no subauthorities.");
        var last = GetSidSubAuthority(sid, (uint)(subAuthorityCount - 1));
        if (last == IntPtr.Zero) throw Failure("GetSidSubAuthority", Marshal.GetLastWin32Error());
        return unchecked((uint)Marshal.ReadInt32(last));
    }

    private static void SetMediumMandatoryLabel(SafeHandle handle)
    {
        var medium = new SecurityIdentifier("S-1-16-8192");
        var sidBytes = new byte[medium.BinaryLength];
        medium.GetBinaryForm(sidBytes, 0);
        var sid = Marshal.AllocHGlobal(sidBytes.Length);
        var acl = Marshal.AllocHGlobal(8 + 8 + sidBytes.Length);
        try
        {
            Marshal.Copy(sidBytes, 0, sid, sidBytes.Length);
            if (!InitializeAcl(acl, (uint)(8 + 8 + sidBytes.Length), 2))
                throw Failure("InitializeAcl(mandatory label)", Marshal.GetLastWin32Error());
            if (!AddMandatoryAce(acl, 2, 0, 1, sid))
                throw Failure("AddMandatoryAce", Marshal.GetLastWin32Error());
            var error = SetSecurityInfo(handle, 6, 0x10, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, acl);
            if (error != 0) throw new Win32Exception((int)error, "SetSecurityInfo(mandatory label) failed.");
        }
        finally
        {
            Marshal.FreeHGlobal(acl);
            Marshal.FreeHGlobal(sid);
        }
    }

    private static void WriteProbeResult(string path, IEnumerable<string> lines)
    {
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, string.Join(Environment.NewLine, lines));
        File.Move(temporary, path, true);
    }

    private static string FormatProbeException(Exception error, params string[] sensitive)
    {
        var message = error.Message;
        foreach (var value in sensitive.Concat(new[] { Environment.UserName, Environment.MachineName }))
        {
            if (!string.IsNullOrWhiteSpace(value))
                message = message.Replace(value, "<masked>", StringComparison.OrdinalIgnoreCase);
        }
        message = System.Text.RegularExpressions.Regex.Replace(message,
            @"(?i)S-\d-\d+(?:-\d+)+", "<masked>");
        message = System.Text.RegularExpressions.Regex.Replace(message,
            @"(?i)\b[A-Z0-9._-]+\\[A-Z0-9._$-]+\b", "<masked>");
        message = System.Text.RegularExpressions.Regex.Replace(message,
            @"(?i)([A-Z]:\\Users\\)[^\\]+", "$1<masked>");
        return error.GetType().Name + ": " + message;
    }

    private sealed record DesktopProbeRow(string Name, bool AddMediumLabel, bool GrantUserDacl,
        bool UseServiceDesktop, uint CreationFlags, bool ReadLabels);

    private static SafeAccessTokenHandle CreateS4UToken(string domain, string user)
    {
        using var origin = new NativeLsaString("RooIndustriesValidation");
        using var packageName = new NativeLsaString("MICROSOFT_AUTHENTICATION_PACKAGE_V1_0");
        var privilege = new PrivilegeScope("Create a validation logon", "SeTcbPrivilege");
        var status = LsaRegisterLogonProcess(ref origin.Value, out var lsa, out _);
        if (status != 0) throw DisposeOwned(LsaFailure("LsaRegisterLogonProcess", status), privilege)!;
        SafeAccessTokenHandle? token = null;
        SafeAccessTokenHandle? result = null;
        IntPtr profile = IntPtr.Zero;
        Exception? failure = null;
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
                source.SourceIdentifier = new PrivilegeChecks.PrivilegeLuid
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
        catch (Exception error) { failure = error; }
        finally
        {
            if (profile != IntPtr.Zero) LsaFreeReturnBuffer(profile);
            try
            {
                var deregistered = LsaDeregisterLogonProcess(lsa);
                if (deregistered != 0)
                    throw LsaFailure("LsaDeregisterLogonProcess", deregistered);
            }
            catch (Exception error) { failure = CombineFailure(failure, error); }
            failure = DisposeOwned(failure, token);
            token = null;
            failure = DisposeOwned(failure, privilege);
        }
        if (failure is not null)
        {
            failure = DisposeOwned(failure, result);
            result = null;
            System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure!).Throw();
        }
        return result ?? throw new InvalidOperationException("LsaLogonUser returned no primary token.");
    }

    private static SafeWindowStationHandle CreateStation(string name, SecurityIdentifier logonSid,
        SecurityIdentifier? probeUserSid = null, bool labelAccess = false)
    {
        var descriptor = CreateDescriptor(logonSid, 0x37f, probeUserSid);
        try
        {
            var attributes = new PublicationAccessChecks.NativeSecurityAttributes
            {
                Length = Marshal.SizeOf<PublicationAccessChecks.NativeSecurityAttributes>(),
                Descriptor = descriptor
            };
            var station = CreateWindowStationNative(name, 0,
                0x37f | (labelAccess ? 0x01000000u : 0u), ref attributes);
            if (station.IsInvalid) throw Failure("CreateWindowStationW", Marshal.GetLastWin32Error());
            return station;
        }
        finally { PublicationAccessChecks.LocalFree(descriptor); }
    }

    private static SafeDesktopHandle CreateDesktopOnStation(SafeWindowStationHandle station,
        string desktopName, SecurityIdentifier logonSid, SecurityIdentifier? probeUserSid = null,
        bool labelAccess = false)
    {
        var previous = GetProcessWindowStation();
        if (previous == IntPtr.Zero) throw Failure("GetProcessWindowStation", Marshal.GetLastWin32Error());
        if (!SetProcessWindowStation(station.DangerousGetHandle()))
            throw Failure("SetProcessWindowStation(private)", Marshal.GetLastWin32Error());
        SafeDesktopHandle? desktop = null;
        Exception? failure = null;
        try
        {
            var descriptor = CreateDescriptor(logonSid, 0x1ff, probeUserSid);
            try
            {
                var attributes = new PublicationAccessChecks.NativeSecurityAttributes
                {
                    Length = Marshal.SizeOf<PublicationAccessChecks.NativeSecurityAttributes>(),
                    Descriptor = descriptor
                };
                desktop = CreateDesktopNative(desktopName, IntPtr.Zero, IntPtr.Zero,
                    0, 0x1ff | (labelAccess ? 0x01000000u : 0u), ref attributes);
                if (desktop.IsInvalid)
                    throw Failure("CreateDesktopW", Marshal.GetLastWin32Error());
            }
            finally { PublicationAccessChecks.LocalFree(descriptor); }
        }
        catch (Exception error) { failure = error; }
        if (failure is not null) failure = DisposeOwned(failure, desktop);
        var restoreFailedWithoutOriginal = failure is null;
        try
        {
            if (!SetProcessWindowStation(previous))
                throw Failure("SetProcessWindowStation(restore)", Marshal.GetLastWin32Error());
        }
        catch (Exception error)
        {
            failure = CombineFailure(failure, error);
            if (restoreFailedWithoutOriginal) failure = DisposeOwned(failure, desktop);
        }
        if (failure is not null)
            System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
        return desktop!;
    }

    private static IntPtr CreateDescriptor(SecurityIdentifier logonSid, uint access,
        SecurityIdentifier? probeUserSid = null)
    {
        var sddl = "D:P(A;;0x" + access.ToString("X8") + ";;;" + logonSid.Value +
            ")(A;;0x" + access.ToString("X8") + ";;;SY)";
        if (probeUserSid is not null)
            sddl += "(A;;GA;;;" + probeUserSid.Value + ")(A;;GA;;;" + logonSid.Value + ")";
        if (!PublicationAccessChecks.ConvertStringSecurityDescriptorToSecurityDescriptor(
            sddl, 1, out var descriptor, IntPtr.Zero))
            throw Failure("ConvertStringSecurityDescriptorToSecurityDescriptorW",
                Marshal.GetLastWin32Error());
        return descriptor;
    }

    private static IDisposable OwnJob(SafeProcessHandle process)
    {
        try { return ProcessJob.OwnRead(process); }
        catch (Exception error)
        {
            var handle = process.DangerousGetHandle();
            if (!PublicationAccessChecks.TerminateProcess(handle, 1))
                throw new AggregateException(error,
                    Failure("TerminateProcess(app child)", Marshal.GetLastWin32Error()));
            if (PublicationAccessChecks.WaitForSingleObject(handle, uint.MaxValue) != 0)
                throw new AggregateException(error,
                    Failure("WaitForSingleObject(terminated app child)", Marshal.GetLastWin32Error()));
            throw;
        }
    }

    private static Exception CombineFailure(Exception? failure, Exception next) =>
        failure is null ? next : new AggregateException(failure, next);

    private static Exception? DisposeOwned(Exception? failure, IDisposable? owned)
    {
        if (owned is null) return failure;
        try { owned.Dispose(); }
        catch (Exception error) { return CombineFailure(failure, error); }
        return failure;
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
            var entrySize = Marshal.SizeOf<PublicationAccessChecks.GroupInfo>();
            for (var index = 0; index < count; index++)
            {
                var entry = Marshal.PtrToStructure<PublicationAccessChecks.GroupInfo>(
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
            var label = Marshal.PtrToStructure<PublicationAccessChecks.GroupInfo>(buffer);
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

    private object Own(object value)
    {
        if (!parts.Any(item => ReferenceEquals(item, value))) parts.Add(value);
        return value;
    }

    private object Part(object target, string member, string missing) =>
        Own(RooIndustriesTaskSchedulerTypeInfo.Get(target, member) ??
            throw new InvalidOperationException("Task Scheduler returned no " + missing + "."));

    public void Dispose()
    {
        var errors = new List<Exception>();
        try
        {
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
                finally
                {
                    try { process.Dispose(); }
                    catch (Exception error) { errors.Add(error); }
                    finally { process = null; }
                }
            }
            var task = registeredTask;
            if (task is not null && runRequested)
            {
                try
                {
                    var state = Convert.ToInt32(RooIndustriesTaskSchedulerTypeInfo.Get(task, "State"));
                    if (state is 2 or 4)
                    {
                        RooIndustriesTaskSchedulerTypeInfo.Call(task, "Stop", 0);
                        var stopped = Stopwatch.StartNew();
                        while (state is 2 or 4 && stopped.Elapsed < TimeSpan.FromSeconds(10))
                        {
                            Thread.Sleep(50);
                            state = Convert.ToInt32(RooIndustriesTaskSchedulerTypeInfo.Get(task, "State"));
                        }
                        if (state is 2 or 4)
                            throw new TimeoutException("The SYSTEM publication task did not stop.");
                    }
                }
                catch (Exception error) { errors.Add(error); }
            }
            if (registered && folder is not null)
            {
                try { RooIndustriesTaskSchedulerTypeInfo.Call(folder, "DeleteTask", taskName, 0); }
                catch (Exception error) { errors.Add(error); }
            }
        }
        finally
        {
            foreach (var part in parts.AsEnumerable().Reverse())
            {
                try { Marshal.FinalReleaseComObject(part); }
                catch (Exception error) { errors.Add(error); }
            }
            parts.Clear();
            registeredTask = null;
            folder = null;
            scheduler = null;
        }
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
    private struct TokenSource
    {
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 8)] internal byte[] SourceName;
        internal PrivilegeChecks.PrivilegeLuid SourceIdentifier;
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
        internal PrivilegeChecks.PrivilegeLuid TokenId;
        internal PrivilegeChecks.PrivilegeLuid AuthenticationId;
        internal long ExpirationTime;
        internal int TokenType;
        internal int ImpersonationLevel;
        internal uint DynamicCharged;
        internal uint DynamicAvailable;
        internal uint GroupCount;
        internal uint PrivilegeCount;
        internal PrivilegeChecks.PrivilegeLuid ModifiedId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenGroupsHeader { internal uint Count; internal PublicationAccessChecks.GroupInfo First; }

    [DllImport("secur32.dll", SetLastError = false)]
    private static extern uint LsaRegisterLogonProcess(ref LsaString name, out IntPtr handle,
        out uint securityMode);

    [DllImport("secur32.dll", SetLastError = false)]
    private static extern uint LsaLookupAuthenticationPackage(IntPtr handle, ref LsaString packageName,
        out uint package);

    [DllImport("secur32.dll", SetLastError = false)]
    private static extern uint LsaLogonUser(IntPtr handle, ref LsaString origin, int logonType,
        uint package, IntPtr information, uint informationLength, IntPtr localGroups,
        ref TokenSource source, out IntPtr profile, out uint profileLength, out PrivilegeChecks.PrivilegeLuid logonId,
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

    [DllImport("advapi32.dll", EntryPoint = "CreateProcessAsUserW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern bool CreateProcessAsUser(SafeAccessTokenHandle token, string application,
        StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles,
        uint creationFlags, IntPtr environment, string currentDirectory,
        ref PublicationAccessChecks.StartupInfo startup,
        out PublicationAccessChecks.ProcessInformation process);

    [DllImport("user32.dll", EntryPoint = "CreateWindowStationW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern SafeWindowStationHandle CreateWindowStationNative(string name, uint flags,
        uint desiredAccess, ref PublicationAccessChecks.NativeSecurityAttributes attributes);

    [DllImport("user32.dll", EntryPoint = "CreateDesktopW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern SafeDesktopHandle CreateDesktopNative(string name, IntPtr device,
        IntPtr mode, uint flags, uint desiredAccess,
        ref PublicationAccessChecks.NativeSecurityAttributes attributes);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr GetProcessWindowStation();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetProcessWindowStation(IntPtr station);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseWindowStation(IntPtr station);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseDesktop(IntPtr desktop);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint ResumeThread(SafeWaitHandle thread);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint index);

    [DllImport("advapi32.dll", SetLastError = false)]
    private static extern uint GetSecurityInfo(SafeHandle handle, uint objectType,
        uint securityInformation, out IntPtr owner, out IntPtr group, out IntPtr dacl,
        out IntPtr sacl, out IntPtr securityDescriptor);

    [DllImport("advapi32.dll", SetLastError = false)]
    private static extern uint SetSecurityInfo(SafeHandle handle, uint objectType,
        uint securityInformation, IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool InitializeAcl(IntPtr acl, uint length, uint revision);

    [DllImport("advapi32.dll", EntryPoint = "AddMandatoryAce", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AddMandatoryAce(IntPtr acl, uint revision, uint aceFlags,
        uint mandatoryPolicy, IntPtr sid);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ProcessIdToSessionId(uint processId, out uint sessionId);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr GetThreadDesktop(uint threadId);

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetUserObjectInformation(IntPtr handle, int index,
        StringBuilder value, int length, out int needed);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFreeNative(IntPtr memory);
}
