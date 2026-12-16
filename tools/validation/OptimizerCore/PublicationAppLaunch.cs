using System.ComponentModel;
using System.Diagnostics;
using System.Reflection.PortableExecutable;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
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
        DesktopWindowObjectProbe? windowProbe = null;
        try
        {
            var executable = Environment.ProcessPath ??
                throw new InvalidOperationException("The validation executable is unknown.");
            var runtime = Path.GetDirectoryName(executable) ??
                throw new InvalidOperationException("The validation runtime directory is unknown.");
            directory = Path.Combine(Path.GetTempPath(), "RooIndustriesValidation-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(directory);
            var resultPath = Path.Combine(directory, "desktop-probe.result");
            var appSaveDirectory = Path.Combine(directory, "x1a");
            Directory.CreateDirectory(appSaveDirectory);
            File.WriteAllText(Path.Combine(appSaveDirectory, "state.json"), "old");
            File.WriteAllBytes(Path.Combine(appSaveDirectory, "app-save.bytes"), Encoding.UTF8.GetBytes("app-new"));
            File.WriteAllText(Path.Combine(appSaveDirectory, "runner-facts.json"),
                JsonSerializer.Serialize(ReadCurrentTokenFacts()));
            launcher = new PublicationAppLaunch(runtime, resultPath);
            windowProbe = PrepareDesktopWindowObjectProbe(resultPath, lines, out var windowProbeBlocked);
            if (windowProbeBlocked)
                failed = true;
            if (windowProbe is not null)
            {
                if (RunDesktopWindowObjectThrowProbe(windowProbe, lines))
                {
                    windowProbe.P4Started = true;
                    if (!AddDesktopWindowObjectProbeAces(windowProbe, lines))
                        failed = true;
                }
                else
                {
                    failed = true;
                }
            }
            try
            {
                launcher.Start();
                lines.AddRange(launcher.WaitForProbe(TimeSpan.FromMinutes(8))
                    .Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries));
            }
            finally
            {
                if (windowProbe?.P4Started == true)
                {
                    if (!RestoreDesktopWindowObjectProbe(windowProbe, lines, true))
                        failed = true;
                }
                else if (windowProbe?.MayHaveModifiedDacls == true &&
                    !RestoreDesktopWindowObjectProbe(windowProbe, lines, false))
                {
                    failed = true;
                }
            }
            Directory.Delete(appSaveDirectory, true);
            failed |= lines.Any(line => line.StartsWith("probe failed:", StringComparison.OrdinalIgnoreCase) ||
                line.StartsWith("BLOCKED:", StringComparison.OrdinalIgnoreCase));
            var expectedRows = new[] { "a", "P", "T", "R1", "UAC", "ULIM", "UFULL", "PWAU", "PWAN", "WDR", "NS" };
            var missingRows = expectedRows.Where(row => !lines.Any(line => row switch
            {
                "T" => line.StartsWith("T ", StringComparison.OrdinalIgnoreCase),
                "PW" => line.StartsWith("PW ", StringComparison.OrdinalIgnoreCase),
                "WDR" => line.StartsWith("WDR:", StringComparison.OrdinalIgnoreCase) ||
                    line.StartsWith("WDR ", StringComparison.OrdinalIgnoreCase),
                _ => line.StartsWith(row + ":", StringComparison.OrdinalIgnoreCase)
            })).ToArray();
            foreach (var row in missingRows)
            {
                failed = true;
                lines.Add("probe failed: missing row " + row);
            }
            var reportedCleanupFailure = lines.FirstOrDefault(line =>
                line.StartsWith("cleanup failed:", StringComparison.OrdinalIgnoreCase));
            if (reportedCleanupFailure is not null)
            {
                failed = true;
                cleanup = reportedCleanupFailure;
            }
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
        try { windowProbe?.Dispose(); }
        catch (Exception error)
        {
            cleanup = "cleanup failed: WDR " + FormatDesktopWindowObjectProbeFailure(error);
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

    private static DesktopWindowObjectProbe? PrepareDesktopWindowObjectProbe(string resultPath,
        List<string> lines, out bool blocked)
    {
        blocked = false;
        var session = uint.MaxValue;
        var sessionKnown = ProcessIdToSessionId(checked((uint)Environment.ProcessId), out session);
        var sessionError = sessionKnown ? 0 : Marshal.GetLastWin32Error();
        var console = WTSGetActiveConsoleSessionId();
        string? stationName = null;
        WindowObjectProbeException? stationNameError = null;
        try { stationName = ReadCurrentWindowStationName(); }
        catch (WindowObjectProbeException error) { stationNameError = error; }
        var isWinSta0 = string.Equals(stationName, "WinSta0", StringComparison.OrdinalIgnoreCase);
        lines.Add("WDR parent: session " + session.ToString(System.Globalization.CultureInfo.InvariantCulture) +
            " console " + console.ToString(System.Globalization.CultureInfo.InvariantCulture) +
            " winsta0 " + isWinSta0.ToString().ToLowerInvariant());

        if (!sessionKnown)
        {
            blocked = true;
            lines.Add("WDR: BLOCKED ProcessIdToSessionId Win32 0x" + sessionError.ToString("X8"));
            return null;
        }
        if (stationNameError is not null)
        {
            blocked = true;
            lines.Add("WDR: BLOCKED " + FormatDesktopWindowObjectProbeFailure(stationNameError));
            return null;
        }
        if (session != console || !isWinSta0)
        {
            blocked = true;
            lines.Add("WDR: BLOCKED parent not on console WinSta0");
            return null;
        }

        SafeWindowStationHandle? station = null;
        SafeDesktopHandle? desktop = null;
        WindowObjectDaclSnapshot? stationPre = null;
        WindowObjectDaclSnapshot? desktopPre = null;
        try
        {
            station = OpenWindowStationW("WinSta0", false, 0x00060000);
            if (station.IsInvalid)
                throw new WindowObjectProbeException("OpenWindowStationW", Marshal.GetLastWin32Error());
            desktop = OpenDesktopW("Default", 0, false, 0x00060000);
            if (desktop.IsInvalid)
                throw new WindowObjectProbeException("OpenDesktopW", Marshal.GetLastWin32Error());
            stationPre = ReadWindowObjectDacl(station, "WinSta0");
            desktopPre = ReadWindowObjectDacl(desktop, "Default");
            var probeDirectory = Path.GetDirectoryName(resultPath) ??
                throw new InvalidOperationException("The desktop probe result directory is unknown.");
            return new DesktopWindowObjectProbe(station, desktop, stationPre, desktopPre,
                Path.Combine(probeDirectory, "wd-logon-sids.txt"));
        }
        catch (Exception error)
        {
            desktopPre?.Dispose();
            stationPre?.Dispose();
            desktop?.Dispose();
            station?.Dispose();
            blocked = true;
            lines.Add("WDR: BLOCKED " + FormatDesktopWindowObjectProbeFailure(error));
            return null;
        }
    }

    private static string ReadCurrentWindowStationName()
    {
        var station = GetProcessWindowStation();
        if (station == IntPtr.Zero)
            throw new WindowObjectProbeException("GetProcessWindowStation", Marshal.GetLastWin32Error());
        return ReadUserObjectName(station, "GetUserObjectInformationW(UOI_NAME)");
    }

    private static string ReadUserObjectName(IntPtr handle, string call)
    {
        if (!GetUserObjectInformationW(handle, 2, IntPtr.Zero, 0, out var required))
        {
            var error = Marshal.GetLastWin32Error();
            if (error != 122) throw new WindowObjectProbeException(call + "(size)", error);
        }
        if (required < sizeof(char) || required > 65536)
            throw new WindowObjectProbeException(call + "(size)", 122);
        var buffer = Marshal.AllocHGlobal(checked((int)required));
        try
        {
            if (!GetUserObjectInformationW(handle, 2, buffer, required, out _))
                throw new WindowObjectProbeException(call, Marshal.GetLastWin32Error());
            return Marshal.PtrToStringUni(buffer) ??
                throw new WindowObjectProbeException(call, 0);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static WindowObjectDaclSnapshot ReadWindowObjectDacl(SafeHandle handle, string objectName)
    {
        var error = GetSecurityInfo(handle, 7, 0x4, out _, out _, out var dacl, out _, out var descriptor);
        if (error != 0)
        {
            if (descriptor != IntPtr.Zero) LocalFreeNative(descriptor);
            throw new WindowObjectProbeException("GetSecurityInfo(" + objectName + " DACL)",
                unchecked((int)error));
        }
        if (descriptor == IntPtr.Zero)
            throw new WindowObjectProbeException("GetSecurityInfo(" + objectName + " DACL)", 0);
        try
        {
            var length = GetSecurityDescriptorLength(descriptor);
            if (length == 0)
                throw new WindowObjectProbeException("GetSecurityDescriptorLength(" + objectName + ")",
                    Marshal.GetLastWin32Error());
            var binary = new byte[checked((int)length)];
            Marshal.Copy(descriptor, binary, 0, binary.Length);
            var securityDescriptor = new RawSecurityDescriptor(binary, 0);
            return new WindowObjectDaclSnapshot(descriptor, dacl,
                securityDescriptor.GetSddlForm(AccessControlSections.Access),
                securityDescriptor.DiscretionaryAcl?.Count ?? 0);
        }
        catch
        {
            LocalFreeNative(descriptor);
            throw;
        }
    }

    private static bool RunDesktopWindowObjectThrowProbe(DesktopWindowObjectProbe probe,
        List<string> lines)
    {
        var injectedThrowCaught = false;
        Exception? operationFailure = null;
        var restoreResult = new DesktopWindowObjectRestoreResult(false, "winsta0", -1, -1);
        try
        {
            var sid = AllocateDesktopProbeLogonSid();
            probe.MayHaveModifiedDacls = true;
            SetWindowObjectDaclWithAces(probe.Station, "WinSta0", probe.StationPre, 0x0002037F,
                new[] { sid });
            SetWindowObjectDaclWithAces(probe.Desktop, "Default", probe.DesktopPre, 0x000201FF,
                new[] { sid });
            throw new InvalidOperationException("WDR injected throw");
        }
        catch (InvalidOperationException error) when (error.Message == "WDR injected throw")
        {
            injectedThrowCaught = true;
        }
        catch (Exception error)
        {
            operationFailure = error;
        }
        finally
        {
            restoreResult = RestoreDesktopWindowObjectDacls(probe);
        }

        if (!restoreResult.Clean)
        {
            lines.Add("WDR throw: FAIL dirty " + restoreResult.DirtyObject +
                FormatDesktopWindowObjectRestoreDetail(restoreResult));
            return false;
        }
        if (operationFailure is not null)
        {
            lines.Add("WDR throw: FAIL " + FormatDesktopWindowObjectProbeFailure(operationFailure));
            return false;
        }
        if (!injectedThrowCaught)
        {
            lines.Add("WDR throw: FAIL missing injected throw");
            return false;
        }
        lines.Add("WDR throw: clean");
        return true;
    }

    private static bool AddDesktopWindowObjectProbeAces(DesktopWindowObjectProbe probe,
        List<string> lines)
    {
        try
        {
            var wdSid = AllocateDesktopProbeLogonSid();
            var wdaSid = AllocateDesktopProbeLogonSid();
            File.WriteAllText(probe.SidPath,
                wdSid.Value + Environment.NewLine + wdaSid.Value + Environment.NewLine, Encoding.ASCII);
            probe.MayHaveModifiedDacls = true;
            var sids = new[] { wdSid, wdaSid };
            SetWindowObjectDaclWithAces(probe.Station, "WinSta0", probe.StationPre, 0x0002037F, sids);
            probe.AddedStationAces = sids.Length;
            SetWindowObjectDaclWithAces(probe.Desktop, "Default", probe.DesktopPre, 0x000201FF, sids);
            probe.AddedDesktopAces = sids.Length;
            lines.Add("WDR add: ok");
            return true;
        }
        catch (Exception error)
        {
            try
            {
                if (File.Exists(probe.SidPath)) File.Delete(probe.SidPath);
            }
            catch (Exception deleteError)
            {
                lines.Add("WDR add cleanup: " + FormatDesktopWindowObjectProbeFailure(deleteError));
            }
            lines.Add("WDR add: FAIL " + FormatDesktopWindowObjectProbeFailure(error));
            return false;
        }
    }

    private static void SetWindowObjectDaclWithAces(SafeHandle handle, string objectName,
        WindowObjectDaclSnapshot pre, uint accessMask, IReadOnlyList<SecurityIdentifier> sids)
    {
        var securityDescriptor = new RawSecurityDescriptor(pre.Sddl);
        var original = securityDescriptor.DiscretionaryAcl;
        var acl = new RawAcl(original?.Revision ?? GenericAcl.AclRevision,
            checked((original?.Count ?? 0) + sids.Count));
        if (original is not null)
        {
            for (var index = 0; index < original.Count; index++)
                acl.InsertAce(acl.Count, original[index].Copy());
        }
        foreach (var sid in sids)
            acl.InsertAce(acl.Count, new CommonAce(AceFlags.None, AceQualifier.AccessAllowed,
                unchecked((int)accessMask), sid, false, null));
        securityDescriptor.DiscretionaryAcl = acl;
        var binary = new byte[acl.BinaryLength];
        acl.GetBinaryForm(binary, 0);
        var buffer = Marshal.AllocHGlobal(binary.Length);
        try
        {
            Marshal.Copy(binary, 0, buffer, binary.Length);
            var error = SetSecurityInfo(handle, 7, 0x4, IntPtr.Zero, IntPtr.Zero, buffer, IntPtr.Zero);
            if (error != 0)
                throw new WindowObjectProbeException("SetSecurityInfo(" + objectName + " DACL)",
                    unchecked((int)error));
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static DesktopWindowObjectRestoreResult RestoreDesktopWindowObjectDacls(
        DesktopWindowObjectProbe probe)
    {
        string? stationRestoreError = null;
        string? desktopRestoreError = null;
        string? stationReadError = null;
        string? desktopReadError = null;
        try { SetWindowObjectDacl(probe.Station, "WinSta0", probe.StationPre.Dacl); }
        catch (Exception error) { stationRestoreError = FormatDesktopWindowObjectProbeFailure(error); }
        try { SetWindowObjectDacl(probe.Desktop, "Default", probe.DesktopPre.Dacl); }
        catch (Exception error) { desktopRestoreError = FormatDesktopWindowObjectProbeFailure(error); }

        var stationCount = -1;
        var desktopCount = -1;
        var stationClean = false;
        var desktopClean = false;
        try
        {
            using var post = ReadWindowObjectDacl(probe.Station, "WinSta0");
            stationCount = post.AceCount;
            stationClean = post.Sddl == probe.StationPre.Sddl;
        }
        catch (Exception error) { stationReadError = FormatDesktopWindowObjectProbeFailure(error); }
        try
        {
            using var post = ReadWindowObjectDacl(probe.Desktop, "Default");
            desktopCount = post.AceCount;
            desktopClean = post.Sddl == probe.DesktopPre.Sddl;
        }
        catch (Exception error) { desktopReadError = FormatDesktopWindowObjectProbeFailure(error); }
        var clean = stationClean && desktopClean;
        probe.MayHaveModifiedDacls = !clean;
        var dirtyObject = stationClean ? (desktopClean ? null : "Default") : "winsta0";
        var failureDetail = string.Join("; ", new[]
        {
            stationRestoreError is null ? null : "WinSta0 restore " + stationRestoreError,
            desktopRestoreError is null ? null : "Default restore " + desktopRestoreError,
            stationReadError is null ? null : "WinSta0 readback " + stationReadError,
            desktopReadError is null ? null : "Default readback " + desktopReadError
        }.Where(detail => detail is not null));
        return new DesktopWindowObjectRestoreResult(clean, dirtyObject, stationCount, desktopCount,
            failureDetail.Length == 0 ? null : failureDetail);
    }

    private static string FormatDesktopWindowObjectRestoreDetail(
        DesktopWindowObjectRestoreResult result) =>
        result.FailureDetail is null ? string.Empty : " (" + result.FailureDetail + ")";

    private static void SetWindowObjectDacl(SafeHandle handle, string objectName, IntPtr dacl)
    {
        var error = SetSecurityInfo(handle, 7, 0x4, IntPtr.Zero, IntPtr.Zero, dacl, IntPtr.Zero);
        if (error != 0)
            throw new WindowObjectProbeException("SetSecurityInfo(" + objectName + " restore)",
                unchecked((int)error));
    }

    private static bool RestoreDesktopWindowObjectProbe(DesktopWindowObjectProbe probe,
        List<string> lines, bool p5)
    {
        var result = RestoreDesktopWindowObjectDacls(probe);
        if (p5)
        {
            lines.Add("WDR counts pre w" + probe.StationPre.AceCount.ToString(
                    System.Globalization.CultureInfo.InvariantCulture) + " d" +
                probe.DesktopPre.AceCount.ToString(System.Globalization.CultureInfo.InvariantCulture) +
                " added w" + probe.AddedStationAces.ToString(System.Globalization.CultureInfo.InvariantCulture) +
                " d" + probe.AddedDesktopAces.ToString(System.Globalization.CultureInfo.InvariantCulture) +
                " post w" + result.StationPostCount.ToString(System.Globalization.CultureInfo.InvariantCulture) +
                " d" + result.DesktopPostCount.ToString(System.Globalization.CultureInfo.InvariantCulture));
            lines.Add(result.Clean ? "WDR: clean" : "WDR: FAIL dirty " + result.DirtyObject +
                FormatDesktopWindowObjectRestoreDetail(result));
        }
        else if (!result.Clean)
        {
            lines.Add("WDR: FAIL dirty " + result.DirtyObject);
        }
        else
        {
            lines.Add("WDR restore retry: clean");
        }
        return result.Clean;
    }

    private static string FormatDesktopWindowObjectProbeFailure(Exception error)
    {
        if (error is WindowObjectProbeException probeError)
            return probeError.Call + " Win32 0x" + unchecked((uint)probeError.Win32Code).ToString("X8");
        var code = unchecked((uint)Marshal.GetHRForException(error)) & 0xFFFF;
        return error.GetType().Name + " Win32 0x" + code.ToString("X8");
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
            if (!new SecurityIdentifier(runnerSidValue).Equals(userSid))
                throw new ProbeAbortException("The runner and S4U token account do not match.");
            AppendTokenFacts("S4U filtered", token, lines, domain, user, runnerSidValue);
            try
            {
                var local = TokenContainsGroup(token, new SecurityIdentifier(WellKnownSidType.LocalSid, null));
                lines.Add("a LOCAL: " + (local ? "present" : "absent"));
            }
            catch (Exception error)
            {
                lines.Add("a LOCAL: " + FormatProbeException(error, domain, user, runnerSidValue));
            }
            AppendLauncherJobFacts(lines);
            var rows = new[]
            {
                new DesktopProbeRow("a", DesktopProbeToken.FilteredS4u, false, false),
                new DesktopProbeRow("P", DesktopProbeToken.System, false, false)
            };
            foreach (var row in rows)
            {
                try
                {
                    RunDesktopProbeRow(row, token, runtime, logonSid, userSid, lines,
                        domain, user, runnerSidValue);
                }
                catch (ProbeAbortException)
                {
                    throw;
                }
                catch (Exception error)
                {
                    lines.Add(row.Name + ": " + FormatProbeException(error, domain, user, runnerSidValue));
                }
            }
            try
            {
                RunDesktopProbeInteractiveSplitRows(runtime, resultPath, userSid, lines,
                    domain, user, runnerSidValue);
            }
            catch (Exception error)
            {
                var detail = FormatInteractiveProbeException(error, domain, user, runnerSidValue);
                lines.Add("R1: " + detail);
                lines.Add("UAC: " + detail);
                lines.Add("ULIM: " + detail);
                lines.Add("UFULL: " + detail);
                AppendDesktopProbeWdaFailure(lines, "PWAU", detail);
                AppendDesktopProbeWdaFailure(lines, "PWAN", detail);
            }
            try { RunDesktopProbeNoActiveSessionRow(ReadWtsSessions(), lines); }
            catch (Exception error) { lines.Add("NS: " + FormatProbeException(error)); }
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

    private static void RunDesktopProbeWindowStationDirectory(List<string> lines)
    {
        using var securityPrivilege = new PrivilegeScope("Inspect validation window object labels",
            "SeSecurityPrivilege");
        const string firstPath = @"\Windows\WindowStations";
        const string secondPath = @"\Sessions\0\Windows\WindowStations";
        var path = firstPath;
        var status = OpenProbeDirectory(path, out var directory);
        if (status == 0xC0000034)
        {
            path = secondPath;
            status = OpenProbeDirectory(path, out directory);
        }
        if (status != 0)
            throw new ProbeNtStatusException("NtOpenDirectoryObject", status);

        using var directoryHandle = new SafeWaitHandle(directory, false);
        try
        {
            lines.Add("W directory: " + path);
            AppendProbeDirectoryDacl(directoryHandle, lines);
            lines.Add("W label: " + ReadMandatoryLabel(directoryHandle));
        }
        finally
        {
            var closeStatus = NtClose(directory);
            if (closeStatus != 0)
                lines.Add("cleanup failed: W NtClose NTSTATUS=0x" + closeStatus.ToString("X8"));
        }
    }

    private static uint OpenProbeDirectory(string path, out IntPtr directory)
    {
        directory = IntPtr.Zero;
        var nameBytes = checked((ushort)(path.Length * sizeof(char)));
        var nameBuffer = Marshal.StringToHGlobalUni(path);
        var unicodeBuffer = Marshal.AllocHGlobal(Marshal.SizeOf<UnicodeString>());
        try
        {
            Marshal.StructureToPtr(new UnicodeString
            {
                Length = nameBytes,
                MaximumLength = checked((ushort)(nameBytes + sizeof(char))),
                Buffer = nameBuffer
            }, unicodeBuffer, false);
            var attributes = new ObjectAttributes
            {
                Length = Marshal.SizeOf<ObjectAttributes>(),
                ObjectName = unicodeBuffer,
                Attributes = 0x40
            };
            return NtOpenDirectoryObject(out directory, 0x01020000, ref attributes);
        }
        finally
        {
            Marshal.FreeHGlobal(unicodeBuffer);
            Marshal.FreeHGlobal(nameBuffer);
        }
    }

    private static void AppendProbeDirectoryDacl(SafeHandle directory, List<string> lines,
        string prefix = "W ACE:", Func<SecurityIdentifier, string>? aliasFunction = null,
        string? countPrefix = null)
    {
        var error = GetSecurityInfo(directory, 6, 0x4,
            out _, out _, out _, out _, out var descriptor);
        if (error != 0)
        {
            if (descriptor != IntPtr.Zero) LocalFreeNative(descriptor);
            throw ProbeWin32Failure("GetSecurityInfo(DACL)", unchecked((int)error),
                "GetSecurityInfo(DACL) failed.");
        }
        if (descriptor == IntPtr.Zero)
            throw new InvalidOperationException("GetSecurityInfo(DACL) returned no descriptor.");
        try
        {
            var length = GetSecurityDescriptorLength(descriptor);
            if (length == 0)
                throw Failure("GetSecurityDescriptorLength", Marshal.GetLastWin32Error());
            var binary = new byte[checked((int)length)];
            Marshal.Copy(descriptor, binary, 0, binary.Length);
            var securityDescriptor = new RawSecurityDescriptor(binary, 0);
            var dacl = securityDescriptor.DiscretionaryAcl;
            if (countPrefix is not null)
                lines.Add(countPrefix + (dacl?.Count ?? 0).ToString(System.Globalization.CultureInfo.InvariantCulture));
            if (dacl is null) return;
            foreach (GenericAce ace in dacl)
            {
                var kind = "other";
                var alias = "<masked>";
                uint accessMask = 0;
                if (ace is KnownAce known)
                {
                    accessMask = unchecked((uint)known.AccessMask);
                    alias = (aliasFunction ?? ProbeSidAlias)(known.SecurityIdentifier);
                }
                if (ace is QualifiedAce qualified)
                {
                    kind = qualified.AceQualifier switch
                    {
                        AceQualifier.AccessAllowed => "allow",
                        AceQualifier.AccessDenied => "deny",
                        _ => "other"
                    };
                }
                lines.Add(prefix + " " + kind + " " + alias + " 0x" + accessMask.ToString("X8"));
            }
        }
        finally { LocalFreeNative(descriptor); }
    }

    private static string ProbeSidAlias(SecurityIdentifier sid)
    {
        if (sid.Value.StartsWith("S-1-5-5-", StringComparison.OrdinalIgnoreCase)) return "logon";
        var explicitAlias = sid.Value switch
        {
            "S-1-3-4" => "OW",
            "S-1-15-2-1" => "AC",
            "S-1-5-33" => "WR",
            _ => null
        };
        if (explicitAlias is not null) return explicitAlias;
        foreach (var (type, alias) in new[]
        {
            (WellKnownSidType.LocalSystemSid, "SY"),
            (WellKnownSidType.BuiltinAdministratorsSid, "BA"),
            (WellKnownSidType.BuiltinUsersSid, "BU"),
            (WellKnownSidType.WorldSid, "WD"),
            (WellKnownSidType.AuthenticatedUserSid, "AU"),
            (WellKnownSidType.InteractiveSid, "IU"),
            (WellKnownSidType.BatchSid, "BT"),
            (WellKnownSidType.ServiceSid, "SU"),
            (WellKnownSidType.LocalServiceSid, "LS"),
            (WellKnownSidType.NetworkServiceSid, "NS"),
            (WellKnownSidType.RestrictedCodeSid, "RC"),
        })
        {
            if (sid.IsWellKnown(type)) return alias;
        }
        return "<masked>";
    }

    private static string GetProbeLogonSessionStationName(SafeAccessTokenHandle token)
    {
        var authenticationId = ReadTokenValue<TokenStatistics>(token, 10, "TokenStatistics").AuthenticationId;
        return "Service-0x" + authenticationId.High.ToString("x",
            System.Globalization.CultureInfo.InvariantCulture) + "-" +
            authenticationId.Low.ToString("x", System.Globalization.CultureInfo.InvariantCulture) + "$";
    }

    private static void RunDesktopProbeRow(DesktopProbeRow row, SafeAccessTokenHandle filteredToken,
        string runtime, SecurityIdentifier logonSid, SecurityIdentifier userSid, List<string> lines,
        params string[] sensitive)
    {
        if ((row.Name is "LSg" or "S5g" or "LSc" or "LScP" or "U" or "UP" or "X1U") &&
            !Environment.Is64BitProcess)
        {
            lines.Add(row.Name + ": SKIP not x64");
            return;
        }

        SafeAccessTokenHandle? ownedToken = null;
        try
        {
            var token = filteredToken;
            if (row.Token == DesktopProbeToken.System)
            {
                ownedToken = CreateSystemPrimaryToken();
                token = ownedToken;
                AppendTokenFacts(row.Name, token, lines, sensitive);
            }

            var stationName = "RooIndustriesValidation-" + Guid.NewGuid().ToString("N");
            var desktopName = "Publication-" + Guid.NewGuid().ToString("N");
            using var station = row.NoPrivateStation ? null : CreateStation(stationName, logonSid);
            using var desktop = station is null ? null : CreateDesktopOnStation(station, desktopName, logonSid);
            if (row.Name == "CW")
            {
                LaunchDesktopProbeChildWithToken(row.Name, token, runtime, stationName, desktopName,
                    station!, logonSid, userSid, lines, sensitive);
                return;
            }

            var desktopPath = row.RunnerDefaultDesktop ? "winsta0\\default" :
                row.NoPrivateStation ? string.Empty : stationName + "\\" + desktopName;
            string? imagePath = null;
            string? commandLineText = null;
            if (row.CommandPrompt)
            {
                imagePath = Path.Combine(Environment.SystemDirectory, "cmd.exe");
                commandLineText = "\"" + imagePath + "\" /d /c for /l %i in (0,0,1) do @rem";
            }
            if (row.Name is "LSg" or "S5g" or "LSc" or "LScP")
                LaunchDesktopProbeChildWithLoaderSnaps(row.Name, token, runtime, desktopPath, lines,
                    row.CreationFlags, sensitive);
            else if (row.Name is "U" or "UP" or "X1U")
                LaunchDesktopProbeChildWithRemoteUser32Probe(row.Name, token, runtime, desktopPath,
                    imagePath!, commandLineText!, lines, row.CreationFlags, sensitive);
            else
                LaunchDesktopProbeChild(row.Name, token, runtime, desktopPath, lines,
                    row.CreationFlags, imagePath: imagePath, commandLineText: commandLineText,
                    sensitive: sensitive);
        }
        finally { ownedToken?.Dispose(); }
    }

    private static void AppendDesktopProbeHeap(SecurityIdentifier logonSid, List<string> lines,
        params string[] sensitive)
    {
        Exception? failure = null;
        SafeWindowStationHandle? station = null;
        SafeDesktopHandle? desktop = null;
        var sharedSection = "SharedSection missing";
        uint? heapSize = null;
        try
        {
            using var key = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(
                @"SYSTEM\CurrentControlSet\Control\Session Manager\SubSystems", false);
            var windows = key?.GetValue("Windows", null,
                Microsoft.Win32.RegistryValueOptions.DoNotExpandEnvironmentNames) as string;
            var match = System.Text.RegularExpressions.Regex.Match(windows ?? string.Empty,
                @"SharedSection=[0-9,]+");
            if (match.Success) sharedSection = match.Value;

            var stationName = "RooIndustriesValidation-" + Guid.NewGuid().ToString("N");
            station = CreateStation(stationName, logonSid);
            desktop = CreateDesktopOnStation(station, "Publication-" + Guid.NewGuid().ToString("N"),
                logonSid);
            var value = Marshal.AllocHGlobal(sizeof(uint));
            try
            {
                if (!GetUserObjectInformationW(desktop.DangerousGetHandle(), 5, value, sizeof(uint), out _))
                    throw Failure("GetUserObjectInformationW(UOI_HEAPSIZE)", Marshal.GetLastWin32Error());
                heapSize = unchecked((uint)Marshal.ReadInt32(value));
            }
            finally { Marshal.FreeHGlobal(value); }
        }
        catch (Exception error) { failure = error; }
        finally
        {
            failure = DisposeOwned(failure, desktop);
            failure = DisposeOwned(failure, station);
        }

        if (failure is not null)
            lines.Add("HEAP: " + FormatProbeException(failure, sensitive));
        else
            lines.Add("HEAP: " + sharedSection + "; private desktop heap " +
                heapSize.GetValueOrDefault().ToString(System.Globalization.CultureInfo.InvariantCulture) + " KB");
    }

    private static void RunDesktopProbeServiceLogonRows(string domain, string user, string runtime,
        string runnerSidValue, List<string> lines, params string[] sensitive)
    {
        SafeAccessTokenHandle? source5 = null;
        SafeAccessTokenHandle? token5 = null;
        IntPtr policy = IntPtr.Zero;
        var addedRight = false;
        try
        {
            try
            {
                source5 = CreateS4UToken(domain, user, 5);
                lines.Add("S5 LsaLogonUser type 5: ok");
            }
            catch (Exception error)
            {
                lines.Add("S5 LsaLogonUser type 5: " + FormatProbeException(error, sensitive));
                if (error is LauncherException
                    { Call: "LsaLogonUser(MSV1_0 S4U)", NativeStatus: 0xC000015B })
                {
                    var rightsChecked = false;
                    var rightPresent = false;
                    try
                    {
                        policy = OpenLocalLsaPolicy();
                        rightPresent = LsaAccountHasRight(policy,
                            new SecurityIdentifier(runnerSidValue), "SeServiceLogonRight");
                        rightsChecked = true;
                        lines.Add("S5 SeServiceLogonRight before: " + (rightPresent ? "present" : "absent"));
                    }
                    catch (Exception rightsError)
                    {
                        lines.Add("S5 SeServiceLogonRight before: " +
                            FormatProbeException(rightsError, sensitive));
                    }

                    if (rightsChecked)
                    {
                        if (!rightPresent)
                        {
                            try
                            {
                                var status = LsaAddAccountRight(policy,
                                    new SecurityIdentifier(runnerSidValue), "SeServiceLogonRight");
                                if (status == 0)
                                {
                                    addedRight = true;
                                    lines.Add("S5 SeServiceLogonRight grant: ok");
                                }
                                else
                                    lines.Add("S5 SeServiceLogonRight grant: NTSTATUS 0x" +
                                        status.ToString("X8"));
                            }
                            catch (Exception grantError)
                            {
                                lines.Add("S5 SeServiceLogonRight grant: " +
                                    FormatProbeException(grantError, sensitive));
                            }
                        }

                        try
                        {
                            source5 = CreateS4UToken(domain, user, 5);
                            lines.Add("S5 LsaLogonUser type 5 retry: ok");
                        }
                        catch (Exception retryError)
                        {
                            lines.Add("S5 LsaLogonUser type 5 retry: " +
                                FormatProbeException(retryError, sensitive));
                        }
                    }
                }
            }

            if (source5 is null)
            {
                lines.Add("S5: SKIP no type 5 token");
                lines.Add("S5g: SKIP no type 5 token");
                return;
            }

            SecurityIdentifier? logonSid5 = null;
            SecurityIdentifier? userSid5 = null;
            try
            {
                if (!new SecurityIdentifier(runnerSidValue).Equals(ReadTokenUserSid(source5)))
                    throw new ProbeAbortException("The type 5 token account does not match the runner account.");
                token5 = PublicationAccessChecks.StandardUser(source5, true);
                logonSid5 = GetLogonSid(token5);
                userSid5 = ReadTokenUserSid(token5);
            }
            catch (ProbeAbortException) { throw; }
            catch (Exception error)
            {
                lines.Add("S5: " + FormatProbeException(error, sensitive));
                lines.Add("S5g: " + FormatProbeException(error, sensitive));
            }

            if (token5 is not null && logonSid5 is not null && userSid5 is not null)
            {
                var row = new DesktopProbeRow("S5", DesktopProbeToken.FilteredS4u, false, false);
                try
                {
                    RunDesktopProbeRow(row, token5, runtime, logonSid5, userSid5, lines, sensitive);
                }
                catch (ProbeAbortException) { throw; }
                catch (Exception error) { lines.Add("S5: " + FormatProbeException(error, sensitive)); }

                var loaderRow = new DesktopProbeRow("S5g", DesktopProbeToken.FilteredS4u, false, false,
                    CreationFlags: 0x0000000E);
                try
                {
                    RunDesktopProbeRow(loaderRow, token5, runtime, logonSid5, userSid5, lines, sensitive);
                }
                catch (ProbeAbortException) { throw; }
                catch (Exception error) { lines.Add("S5g: " + FormatProbeException(error, sensitive)); }
            }
        }
        finally
        {
            Exception? cleanupError = null;
            cleanupError = DisposeOwned(cleanupError, token5);
            cleanupError = DisposeOwned(cleanupError, source5);
            string? blocked = null;
            if (addedRight)
            {
                if (policy == IntPtr.Zero)
                    blocked = "policy handle missing";
                else
                {
                    Exception? revokeError = null;
                    try
                    {
                        var status = LsaRemoveAccountRight(policy,
                            new SecurityIdentifier(runnerSidValue), "SeServiceLogonRight");
                        if (status != 0)
                            revokeError = new ProbeNtStatusException("LsaRemoveAccountRights", status);
                    }
                    catch (Exception removeError) { revokeError = removeError; }
                    try
                    {
                        var present = LsaAccountHasRight(policy,
                            new SecurityIdentifier(runnerSidValue), "SeServiceLogonRight");
                        if (present && revokeError is null)
                            blocked = "present";
                        else if (!present && revokeError is null)
                            lines.Add("S5 SeServiceLogonRight revoke readback: absent");
                    }
                    catch (Exception readbackError)
                    {
                        revokeError = CombineFailure(revokeError, readbackError);
                    }
                    if (revokeError is not null)
                        blocked = ProbeStatusDetail(revokeError, sensitive);
                }
            }
            else
            {
                lines.Add("S5 SeServiceLogonRight revoke: n/a");
            }

            if (policy != IntPtr.Zero)
            {
                try
                {
                    var status = LsaClose(policy);
                    if (status != 0)
                        cleanupError = CombineFailure(cleanupError,
                            new ProbeNtStatusException("LsaClose", status));
                }
                catch (Exception closeError) { cleanupError = CombineFailure(cleanupError, closeError); }
            }
            if (cleanupError is not null)
                lines.Add("cleanup failed: S5 " + FormatProbeException(cleanupError, sensitive));
            if (blocked is not null)
            {
                lines.Add("BLOCKED: SeServiceLogonRight revoke readback failed: " + blocked);
                throw new ProbeAbortException("The service logon right could not be confirmed revoked.");
            }
            if (cleanupError is not null)
                throw new ProbeAbortException("S5 cleanup failed.");
        }
    }

    private static void RunDesktopProbeInteractiveSplitRows(string runtime, string probeResultPath,
        SecurityIdentifier userSid, List<string> lines, params string[] sensitive)
    {
        var probeDirectory = Path.GetDirectoryName(probeResultPath) ??
            throw new InvalidOperationException("The desktop probe result directory is unknown.");
        var sidPath = Path.Combine(probeDirectory, "wd-logon-sids.txt");
        var fileSensitive = sensitive.Append(sidPath).Append(Environment.MachineName).ToArray();
        var accountSensitive = fileSensitive;
        var pwauDirectory = Path.Combine(probeDirectory, "pwau");
        var pwauDirReported = false;
        var pwauDirRemoved = true;
        var targetSession = -1;
        Exception? sessionFailure = null;
        RunnerTokenSource? live = null;
        SecurityIdentifier? liveSid = null;
        PrivilegeChecks.PrivilegeLuid? liveLuid = null;
        string? uAccountName = null;
        string? nAccountName = null;
        var uAccountCreated = false;
        var nAccountCreated = false;
        var uGroupAdded = false;
        SecurityIdentifier? uSid = null;
        SafeAccessTokenHandle? uRaw = null;
        SafeAccessTokenHandle? uLinked = null;
        SafeAccessTokenHandle? pwauRaw = null;
        SafeAccessTokenHandle? nRaw = null;
        try
        {
            try { targetSession = SelectInteractiveSession(WTSGetActiveConsoleSessionId(), ReadWtsSessions()); }
            catch (Exception error) { sessionFailure = error; }

            if (sessionFailure is not null)
            {
                lines.Add("R1: " + FormatInteractiveProbeException(sessionFailure, fileSensitive));
            }
            else
            {
                try { live = FindRunnerToken(userSid, targetSession); }
                catch (Exception error)
                {
                    lines.Add("R1: " + FormatInteractiveProbeException(error, fileSensitive));
                }

                if (live is null)
                {
                    if (!lines.Any(line => line.StartsWith("R1:", StringComparison.Ordinal)))
                        lines.Add("R1: no live process in console session");
                }
                else
                {
                    lines.Add("R1 source: " + live.ImageName);
                    lines.Add("R1 session: " + targetSession.ToString(
                        System.Globalization.CultureInfo.InvariantCulture));
                    try
                    {
                        liveLuid = ReadTokenValue<TokenStatistics>(live.Token, 10,
                            "TokenStatistics").AuthenticationId;
                        liveSid = GetLogonSid(live.Token);
                        var raw = DuplicateProbePrimaryToken(live.Token, "live runner token", 0x0000018B);
                        RunInteractiveProbeDesktopRow("R1", raw, liveSid, targetSession, runtime, lines,
                            filter: false, liveLuid: liveLuid, sensitive: fileSensitive);
                    }
                    catch (Exception error)
                    {
                        lines.Add("R1: " + FormatInteractiveProbeException(error, fileSensitive));
                    }
                }
            }

            int? enableLua;
            int? filterAdministratorToken;
            int? consentPromptBehaviorAdmin;
            try
            {
                using var registry = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(
                    @"SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System");
                var enableLuaValue = registry?.GetValue("EnableLUA");
                var filterValue = registry?.GetValue("FilterAdministratorToken");
                var consentValue = registry?.GetValue("ConsentPromptBehaviorAdmin");
                enableLua = enableLuaValue is null ? null : Convert.ToInt32(enableLuaValue,
                    System.Globalization.CultureInfo.InvariantCulture);
                filterAdministratorToken = filterValue is null ? null : Convert.ToInt32(filterValue,
                    System.Globalization.CultureInfo.InvariantCulture);
                consentPromptBehaviorAdmin = consentValue is null ? null : Convert.ToInt32(consentValue,
                    System.Globalization.CultureInfo.InvariantCulture);
            }
            catch (Exception error)
            {
                var detail = FormatInteractiveProbeException(error, fileSensitive);
                lines.Add("UAC: " + detail);
                lines.Add("ULIM: BLOCKED registry read failed");
                lines.Add("UFULL: BLOCKED registry read failed");
                AppendDesktopProbeWdaFailure(lines, "PWAU", "registry read failed");
                AppendDesktopProbeWdaFailure(lines, "PWAN", "registry read failed");
                return;
            }

            var ridText = userSid.Value[(userSid.Value.LastIndexOf('-') + 1)..];
            var runnerRid = uint.Parse(ridText, System.Globalization.CultureInfo.InvariantCulture);
            lines.Add("UAC: EnableLUA " + (enableLua?.ToString(
                    System.Globalization.CultureInfo.InvariantCulture) ?? "absent") +
                "; FilterAdministratorToken " + (filterAdministratorToken?.ToString(
                    System.Globalization.CultureInfo.InvariantCulture) ?? "absent") +
                "; ConsentPromptBehaviorAdmin " + (consentPromptBehaviorAdmin?.ToString(
                    System.Globalization.CultureInfo.InvariantCulture) ?? "absent") +
                "; runner RID " + runnerRid.ToString(System.Globalization.CultureInfo.InvariantCulture));

            if (enableLua == 0)
            {
                lines.Add("ULIM: SKIP EnableLUA 0");
                lines.Add("UFULL: SKIP EnableLUA 0");
                AppendDesktopProbeWdaFailure(lines, "PWAU", "not run, EnableLUA 0");
                AppendDesktopProbeWdaFailure(lines, "PWAN", "not run, EnableLUA 0");
                return;
            }
            if (sessionFailure is not null)
            {
                lines.Add("ULIM: BLOCKED no active interactive session");
                lines.Add("UFULL: BLOCKED no active interactive session");
                AppendDesktopProbeWdaFailure(lines, "PWAU", "no active interactive session");
                AppendDesktopProbeWdaFailure(lines, "PWAN", "no active interactive session");
                return;
            }

            SecurityIdentifier uLogonSid;
            SecurityIdentifier nLogonSid;
            try
            {
                if (!File.Exists(sidPath)) throw new FileNotFoundException();
                var sidValues = File.ReadAllLines(sidPath);
                fileSensitive = fileSensitive.Concat(sidValues).ToArray();
                if (sidValues.Length != 2)
                    throw new InvalidOperationException("The desktop probe SID file has an invalid line count.");
                uLogonSid = new SecurityIdentifier(sidValues[0]);
                nLogonSid = new SecurityIdentifier(sidValues[1]);
                fileSensitive = fileSensitive.Concat(new[] { uLogonSid.Value, nLogonSid.Value }).ToArray();
                accountSensitive = fileSensitive;
            }
            catch
            {
                lines.Add("ULIM: SKIP no logon SID file");
                lines.Add("UFULL: SKIP no logon SID file");
                AppendDesktopProbeWdaFailure(lines, "PWAU", "SKIP no logon SID file");
                AppendDesktopProbeWdaFailure(lines, "PWAN", "SKIP no logon SID file");
                return;
            }

            uAccountName = "pvu" + RandomNumberGenerator.GetHexString(12, true);
            accountSensitive = fileSensitive.Append(uAccountName).ToArray();
            IntPtr uPasswordBuffer = IntPtr.Zero;
            var uZeroed = false;
            string? uLogonFailure = null;
            try
            {
                try
                {
                    uPasswordBuffer = Marshal.AllocHGlobal(66);
                    FillPasswordBuffer(uPasswordBuffer, uAccountName);
                    var information = new UserInfo1
                    {
                        usri1_name = uAccountName,
                        usri1_password = uPasswordBuffer,
                        usri1_priv = 1,
                        usri1_flags = 0x00010201
                    };
                    var status = NetUserAdd(null, 1, ref information, out var parameterError);
                    if (status == 0)
                    {
                        uAccountCreated = true;
                        lines.Add("U account: created");
                    }
                    else
                    {
                        lines.Add("U account: NERR " + status.ToString(
                            System.Globalization.CultureInfo.InvariantCulture) + " parm " + parameterError.ToString(
                            System.Globalization.CultureInfo.InvariantCulture));
                    }
                }
                catch (Exception error)
                {
                    var code = error is Win32Exception win32 ? win32.NativeErrorCode : Marshal.GetLastWin32Error();
                    lines.Add("U account: NERR " + code.ToString(
                        System.Globalization.CultureInfo.InvariantCulture) + " parm 0");
                }

                if (uAccountCreated)
                {
                    try
                    {
                        uSid = new NTAccount(uAccountName).Translate(typeof(SecurityIdentifier)) as
                            SecurityIdentifier ?? throw new InvalidOperationException(
                                "The validation account SID could not be read.");
                        accountSensitive = fileSensitive.Concat(new[] { uAccountName, uSid.Value }).ToArray();
                        var administrators = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
                        var groupAccount = ((NTAccount)administrators.Translate(typeof(NTAccount))).Value;
                        var groupName = groupAccount[(groupAccount.LastIndexOf('\\') + 1)..];
                        var sidBytes = new byte[uSid.BinaryLength];
                        uSid.GetBinaryForm(sidBytes, 0);
                        var sidPointer = Marshal.AllocHGlobal(sidBytes.Length);
                        try
                        {
                            Marshal.Copy(sidBytes, 0, sidPointer, sidBytes.Length);
                            var member = new LocalGroupMembersInfo0 { Sid = sidPointer };
                            var groupStatus = NetLocalGroupAddMembers(null, groupName, 0, ref member, 1);
                            uGroupAdded = groupStatus == 0 || groupStatus == 1378;
                            lines.Add(uGroupAdded ? "U group: added" : "U group: NERR " + groupStatus.ToString(
                                System.Globalization.CultureInfo.InvariantCulture));
                        }
                        finally { Marshal.FreeHGlobal(sidPointer); }
                    }
                    catch (Exception error)
                    {
                        var code = error is Win32Exception win32 ? win32.NativeErrorCode : Marshal.GetLastWin32Error();
                        lines.Add("U group: NERR " + code.ToString(
                            System.Globalization.CultureInfo.InvariantCulture));
                    }

                    uRaw = TryCreateInteractiveToken("U", Environment.MachineName, uAccountName,
                        uLogonSid, uPasswordBuffer, lines, out uLogonFailure, accountSensitive);
                }
                else
                {
                    lines.Add("U group: NERR 2221");
                    lines.Add("U logon: SKIP account not created");
                }
            }
            finally
            {
                if (uPasswordBuffer != IntPtr.Zero)
                {
                    try
                    {
                        for (var index = 0; index < 66; index++) Marshal.WriteByte(uPasswordBuffer, index, 0);
                        uZeroed = true;
                        for (var index = 0; index < 66; index++)
                        {
                            if (Marshal.ReadByte(uPasswordBuffer, index) == 0) continue;
                            uZeroed = false;
                            break;
                        }
                    }
                    catch { uZeroed = false; }
                    finally { Marshal.FreeHGlobal(uPasswordBuffer); }
                }
                lines.Add("U zeroed: " + uZeroed.ToString().ToLowerInvariant());
                lines.Add("U password: CSPRNG per run, memory only, zeroed after logon, never printed or passed in args, env or files");
            }

            var uAdmin = false;
            if (uRaw is not null)
            {
                try
                {
                    uAdmin = TokenContainsGroup(uRaw,
                        new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
                }
                catch (Exception error)
                {
                    lines.Add("U admin check: " + FormatInteractiveProbeException(error, accountSensitive));
                }
            }
            lines.Add("U admin: " + uAdmin.ToString().ToLowerInvariant());

            if (!uAccountCreated || !uGroupAdded || uRaw is null || !uAdmin)
            {
                var detail = !uAccountCreated ? "U account not created" :
                    !uGroupAdded ? "Administrators group membership failed" :
                    uRaw is null ? (uLogonFailure ?? "U logon failed") : "U token is not an admin";
                lines.Add("ULIM: BLOCKED " + detail);
                lines.Add("UFULL: BLOCKED " + detail);
                AppendDesktopProbeWdaFailure(lines, "PWAU", detail);
            }
            else
            {
                var elevation = -1;
                var splitFailure = (string?)null;
                try { elevation = ReadTokenValue<int>(uRaw, 18, "TokenElevationType"); }
                catch (Exception error) { splitFailure = FormatInteractiveProbeException(error, accountSensitive); }

                var linkedKind = "none";
                if (elevation >= 0)
                {
                    IntPtr linkedBuffer = Marshal.AllocHGlobal(IntPtr.Size);
                    try
                    {
                        using (new PrivilegeScope("Read the linked validation token", "SeTcbPrivilege"))
                        {
                            if (!GetTokenInformation(uRaw, 19, linkedBuffer, IntPtr.Size, out _))
                                throw Failure("GetTokenInformation(TokenLinkedToken)", Marshal.GetLastWin32Error());
                            var linkedHandle = Marshal.ReadIntPtr(linkedBuffer);
                            if (linkedHandle == IntPtr.Zero)
                                throw new InvalidOperationException("The linked validation token is missing.");
                            uLinked = new SafeAccessTokenHandle(linkedHandle);
                        }
                        var linkedType = ReadTokenValue<int>(uLinked, 8, "TokenType");
                        linkedKind = linkedType == 1 ? "primary" : linkedType == 2 ? "impersonation" : "none";
                    }
                    catch (Exception error)
                    {
                        splitFailure = FormatInteractiveProbeException(error, accountSensitive);
                    }
                    finally { Marshal.FreeHGlobal(linkedBuffer); }
                }
                lines.Add("U split: elevation " + elevation.ToString(
                    System.Globalization.CultureInfo.InvariantCulture) + "; linked " + linkedKind);
                if (splitFailure is not null) lines.Add("U split failure: " + splitFailure);

                if (elevation != 3)
                {
                    lines.Add("ULIM: BLOCKED not a Windows limited token (elevation " + elevation.ToString(
                        System.Globalization.CultureInfo.InvariantCulture) + ")");
                    lines.Add("UFULL: BLOCKED not a Windows limited token (elevation " + elevation.ToString(
                        System.Globalization.CultureInfo.InvariantCulture) + ")");
                    AppendDesktopProbeWdaFailure(lines, "PWAU",
                        "not run, not a Windows limited token (elevation " + elevation.ToString(
                            System.Globalization.CultureInfo.InvariantCulture) + ")");
                }
                else
                {
                    string? pwauDuplicateFailure = null;
                    try { pwauRaw = DuplicateProbePrimaryToken(uRaw, "U limited token", 0x0000018B); }
                    catch (Exception error)
                    {
                        pwauDuplicateFailure = FormatInteractiveProbeException(error, accountSensitive);
                    }

                    var limited = uRaw;
                    uRaw = null;
                    RunInteractiveProbeDesktopRow("ULIM", limited, uLogonSid, targetSession, runtime, lines,
                        filter: false, liveLuid: null, sensitive: accountSensitive);

                    if (linkedKind == "primary" && uLinked is not null)
                    {
                        var full = uLinked;
                        uLinked = null;
                        RunInteractiveProbeDesktopRow("UFULL", full, uLogonSid, targetSession, runtime, lines,
                            filter: false, liveLuid: null, sensitive: accountSensitive);
                    }
                    else
                    {
                        lines.Add("UFULL: BLOCKED linked token not primary");
                    }

                    if (pwauRaw is null)
                    {
                        AppendDesktopProbeWdaFailure(lines, "PWAU",
                            pwauDuplicateFailure ?? "limited token duplication failed");
                    }
                    else
                    {
                        accountSensitive = accountSensitive.Append(pwauDirectory).ToArray();
                        try
                        {
                            var security = new DirectorySecurity();
                            security.SetAccessRuleProtection(true, false);
                            const InheritanceFlags inheritance = InheritanceFlags.ContainerInherit |
                                InheritanceFlags.ObjectInherit;
                            security.AddAccessRule(new FileSystemAccessRule(
                                new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
                                FileSystemRights.FullControl, inheritance, PropagationFlags.None,
                                AccessControlType.Allow));
                            security.AddAccessRule(new FileSystemAccessRule(
                                new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null),
                                FileSystemRights.FullControl, inheritance, PropagationFlags.None,
                                AccessControlType.Allow));
                            security.AddAccessRule(new FileSystemAccessRule(uSid!, FileSystemRights.Modify,
                                inheritance, PropagationFlags.None, AccessControlType.Allow));
                            FileSystemAclExtensions.Create(new DirectoryInfo(pwauDirectory), security);
                            var appSaveDirectory = Path.Combine(pwauDirectory, "x1a");
                            Directory.CreateDirectory(appSaveDirectory);
                            File.WriteAllText(Path.Combine(appSaveDirectory, "state.json"), "old");
                            File.Copy(Path.Combine(probeDirectory, "x1a", "app-save.bytes"),
                                Path.Combine(appSaveDirectory, "app-save.bytes"));
                            File.WriteAllText(Path.Combine(appSaveDirectory, "runner-facts.json"),
                                JsonSerializer.Serialize(ReadCurrentTokenFacts() with { UserSid = uSid!.Value }));
                            var readBack = FileSystemAclExtensions.GetAccessControl(new DirectoryInfo(pwauDirectory),
                                AccessControlSections.Access);
                            var aces = readBack.GetAccessRules(true, true, typeof(SecurityIdentifier))
                                .OfType<FileSystemAccessRule>()
                                .Select(rule => ProbeSidAlias((SecurityIdentifier)rule.IdentityReference) + ":" +
                                    rule.FileSystemRights.ToString());
                            lines.Add("PWAU dir: protected " + readBack.AreAccessRulesProtected.ToString()
                                .ToLowerInvariant() + "; aces " + string.Join(",", aces));
                            lines.Add("PWAU note: parent facts = U SID + runner LUID (after the move the parent runs as U)");
                            var raw = pwauRaw;
                            pwauRaw = null;
                            RunInteractiveProbeAppSaveNamedRow("PWAU", raw, uLogonSid, targetSession, runtime,
                                Path.Combine(pwauDirectory, "desktop-probe.result"), lines, accountSensitive);
                        }
                        catch (Exception error)
                        {
                            AppendDesktopProbeWdaFailure(lines, "PWAU",
                                FormatInteractiveProbeException(error, accountSensitive));
                        }
                        finally
                        {
                            try
                            {
                                if (Directory.Exists(pwauDirectory)) Directory.Delete(pwauDirectory, true);
                                pwauDirRemoved = !Directory.Exists(pwauDirectory);
                            }
                            catch { pwauDirRemoved = false; }
                            lines.Add("PWAU dir removed: " + pwauDirRemoved.ToString().ToLowerInvariant());
                            pwauDirReported = true;
                            if (!pwauDirRemoved) lines.Add("cleanup failed: PWAU dir");
                        }
                    }
                }
            }

            nAccountName = "pvu" + RandomNumberGenerator.GetHexString(12, true);
            accountSensitive = accountSensitive.Append(nAccountName).ToArray();
            IntPtr nPasswordBuffer = IntPtr.Zero;
            var nZeroed = false;
            string? nLogonFailure = null;
            try
            {
                try
                {
                    nPasswordBuffer = Marshal.AllocHGlobal(66);
                    FillPasswordBuffer(nPasswordBuffer, nAccountName);
                    var information = new UserInfo1
                    {
                        usri1_name = nAccountName,
                        usri1_password = nPasswordBuffer,
                        usri1_priv = 1,
                        usri1_flags = 0x00010201
                    };
                    var status = NetUserAdd(null, 1, ref information, out var parameterError);
                    if (status == 0)
                    {
                        nAccountCreated = true;
                        lines.Add("N account: created");
                    }
                    else
                    {
                        lines.Add("N account: NERR " + status.ToString(
                            System.Globalization.CultureInfo.InvariantCulture) + " parm " + parameterError.ToString(
                            System.Globalization.CultureInfo.InvariantCulture));
                    }
                }
                catch (Exception error)
                {
                    var code = error is Win32Exception win32 ? win32.NativeErrorCode : Marshal.GetLastWin32Error();
                    lines.Add("N account: NERR " + code.ToString(
                        System.Globalization.CultureInfo.InvariantCulture) + " parm 0");
                }

                if (nAccountCreated)
                    nRaw = TryCreateInteractiveToken("N", Environment.MachineName, nAccountName,
                        nLogonSid, nPasswordBuffer, lines, out nLogonFailure, accountSensitive);
                else
                    lines.Add("N: SKIP account not created");
            }
            finally
            {
                if (nPasswordBuffer != IntPtr.Zero)
                {
                    try
                    {
                        for (var index = 0; index < 66; index++) Marshal.WriteByte(nPasswordBuffer, index, 0);
                        nZeroed = true;
                        for (var index = 0; index < 66; index++)
                        {
                            if (Marshal.ReadByte(nPasswordBuffer, index) == 0) continue;
                            nZeroed = false;
                            break;
                        }
                    }
                    catch { nZeroed = false; }
                    finally { Marshal.FreeHGlobal(nPasswordBuffer); }
                }
                lines.Add("N zeroed: " + nZeroed.ToString().ToLowerInvariant());
                lines.Add("N password: CSPRNG per run, memory only, zeroed after logon, never printed or passed in args, env or files");
            }

            var nAdmin = false;
            if (nRaw is not null)
            {
                try
                {
                    var tokenUserSid = ReadTokenUserSid(nRaw);
                    accountSensitive = accountSensitive.Append(tokenUserSid.Value).ToArray();
                    nAdmin = TokenContainsGroup(nRaw,
                        new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
                }
                catch (Exception error)
                {
                    lines.Add("N admin check: " + FormatInteractiveProbeException(error, accountSensitive));
                }
            }
            lines.Add("N admin: " + nAdmin.ToString().ToLowerInvariant());

            if (nAdmin)
            {
                lines.Add("N: BLOCKED account is admin");
                AppendDesktopProbeWdaFailure(lines, "PWAN", "BLOCKED account is admin");
            }
            else if (!nAccountCreated || nRaw is null)
            {
                AppendDesktopProbeWdaFailure(lines, "PWAN",
                    nLogonFailure ?? (nAccountCreated ? "N logon failed" : "account not created"));
            }
            else
            {
                lines.Add("PWAN note: probe 12 setup unchanged (parent x1a, no grant); SID==runner false by construction");
                var raw = nRaw;
                nRaw = null;
                RunInteractiveProbeAppSaveNamedRow("PWAN", raw, nLogonSid, targetSession, runtime,
                    probeResultPath, lines, accountSensitive);
            }
        }
        catch (Exception error)
        {
            var detail = FormatInteractiveProbeException(error, accountSensitive);
            if (!lines.Any(line => line.StartsWith("R1:", StringComparison.Ordinal))) lines.Add("R1: " + detail);
            if (!lines.Any(line => line.StartsWith("UAC:", StringComparison.Ordinal))) lines.Add("UAC: " + detail);
            if (!lines.Any(line => line.StartsWith("ULIM:", StringComparison.Ordinal))) lines.Add("ULIM: " + detail);
            if (!lines.Any(line => line.StartsWith("UFULL:", StringComparison.Ordinal))) lines.Add("UFULL: " + detail);
            if (!lines.Any(line => line.StartsWith("PWAU:", StringComparison.Ordinal)))
                AppendDesktopProbeWdaFailure(lines, "PWAU", detail);
            if (!lines.Any(line => line.StartsWith("PWAN:", StringComparison.Ordinal)))
                AppendDesktopProbeWdaFailure(lines, "PWAN", detail);
        }
        finally
        {
            if (!pwauDirReported)
            {
                try
                {
                    if (Directory.Exists(pwauDirectory)) Directory.Delete(pwauDirectory, true);
                    pwauDirRemoved = !Directory.Exists(pwauDirectory);
                }
                catch { pwauDirRemoved = false; }
                lines.Add("PWAU dir removed: " + pwauDirRemoved.ToString().ToLowerInvariant());
                if (!pwauDirRemoved) lines.Add("cleanup failed: PWAU dir");
            }

            Exception? cleanupError = null;
            cleanupError = DisposeOwned(cleanupError, pwauRaw);
            cleanupError = DisposeOwned(cleanupError, nRaw);
            cleanupError = DisposeOwned(cleanupError, uLinked);
            cleanupError = DisposeOwned(cleanupError, uRaw);
            cleanupError = DisposeOwned(cleanupError, live?.Token);
            if (cleanupError is not null)
                lines.Add("cleanup failed: interactive split " + FormatProbeException(cleanupError, accountSensitive));

            CleanupInteractiveProbeAccount("U", uAccountName, uAccountCreated, lines);
            CleanupInteractiveProbeAccount("N", nAccountName, nAccountCreated, lines);
            SweepInteractiveProbeAccounts(lines);
            lines.Add("runner password: not touched");
        }
    }
    private static void RunInteractiveProbeAppSaveSplitRow(SafeAccessTokenHandle raw,
        SecurityIdentifier parentLogonSid, int targetSession, PrivilegeChecks.PrivilegeLuid? liveLuid,
        string runtime, string probeResultPath, List<string> lines, bool filter, params string[] sensitive)
    {
        SafeAccessTokenHandle? primary = null;
        try
        {
            primary = CreateInteractiveProbePrimary("PWA", raw, parentLogonSid, targetSession, lines,
                filter, liveLuid);
            RunDesktopProbeAppSaveChild(primary, runtime, probeResultPath,
                "winsta0\\default", "PWA", lines, sensitive);
        }
        catch (Exception error)
        {
            AppendDesktopProbeWdaFailure(lines, "PWA", FormatInteractiveProbeException(error, sensitive));
        }
        finally
        {
            Exception? cleanupError = null;
            cleanupError = DisposeOwned(cleanupError, primary);
            if (cleanupError is not null)
                lines.Add("cleanup failed: PWA " + FormatProbeException(cleanupError, sensitive));
        }
    }

    private static void RunInteractiveProbeAppSaveNamedRow(string rowName, SafeAccessTokenHandle raw,
        SecurityIdentifier parentLogonSid, int targetSession, string runtime, string probeResultPath,
        List<string> lines, params string[] sensitive)
    {
        SafeAccessTokenHandle? primary = null;
        try
        {
            primary = CreateInteractiveProbePrimary(rowName, raw, parentLogonSid, targetSession, lines,
                filter: false, liveLuid: null);
            RunDesktopProbeAppSaveChild(primary, runtime, probeResultPath,
                "winsta0\\default", rowName, lines, sensitive);
        }
        catch (Exception error)
        {
            AppendDesktopProbeWdaFailure(lines, rowName, FormatInteractiveProbeException(error, sensitive));
        }
        finally
        {
            Exception? cleanupError = null;
            cleanupError = DisposeOwned(cleanupError, primary);
            if (cleanupError is not null)
                lines.Add("cleanup failed: " + rowName + " " + FormatProbeException(cleanupError, sensitive));
        }
    }

    private static void CleanupInteractiveProbeAccount(string rowName, string? accountName,
        bool accountCreated, List<string> lines)
    {
        if (!accountCreated || accountName is null)
        {
            lines.Add(rowName + " account deleted: none");
            lines.Add(rowName + " account gone: none");
            return;
        }

        uint deleteStatus;
        try { deleteStatus = NetUserDel(null, accountName); }
        catch { deleteStatus = uint.MaxValue; }
        var deleted = deleteStatus == 0;
        lines.Add(rowName + " account deleted: " + (deleted ? "ok" : "NERR " + deleteStatus.ToString(
            System.Globalization.CultureInfo.InvariantCulture)));
        IntPtr accountBuffer = IntPtr.Zero;
        uint getStatus;
        try { getStatus = NetUserGetInfo(null, accountName, 0, out accountBuffer); }
        catch { getStatus = uint.MaxValue; }
        var gone = getStatus == 2221;
        if (accountBuffer != IntPtr.Zero && NetApiBufferFree(accountBuffer) != 0) gone = false;
        lines.Add(rowName + " account gone: " + gone.ToString().ToLowerInvariant());
        if (!deleted || !gone) lines.Add("cleanup failed: " + rowName + " account");
    }

    private static void SweepInteractiveProbeAccounts(List<string> lines)
    {
        uint matched = 0;
        uint deleted = 0;
        uint gone = 0;
        var failed = false;
        uint resume = 0;
        uint status = 0;
        try
        {
            do
            {
                IntPtr buffer = IntPtr.Zero;
                status = NetUserEnum(null, 0, 2, out buffer, 0xFFFFFFFF, out var entriesRead,
                    out _, ref resume);
                try
                {
                    if (status != 0 && status != 234)
                    {
                        failed = true;
                        break;
                    }
                    for (uint index = 0; index < entriesRead; index++)
                    {
                        var namePointer = Marshal.ReadIntPtr(buffer, checked((int)index * IntPtr.Size));
                        var name = Marshal.PtrToStringUni(namePointer);
                        if (name is null || !IsInteractiveProbeAccountName(name)) continue;
                        matched++;
                        if (NetUserDel(null, name) == 0) deleted++;
                        IntPtr accountBuffer = IntPtr.Zero;
                        var getStatus = NetUserGetInfo(null, name, 0, out accountBuffer);
                        try
                        {
                            if (getStatus == 2221) gone++;
                            else failed = true;
                        }
                        finally
                        {
                            if (accountBuffer != IntPtr.Zero && NetApiBufferFree(accountBuffer) != 0)
                                failed = true;
                        }
                    }
                }
                finally
                {
                    if (buffer != IntPtr.Zero && NetApiBufferFree(buffer) != 0) failed = true;
                }
            }
            while (status == 234);
        }
        catch { failed = true; }

        lines.Add("sweep: matched " + matched.ToString(System.Globalization.CultureInfo.InvariantCulture) +
            " deleted " + deleted.ToString(System.Globalization.CultureInfo.InvariantCulture) +
            " gone " + gone.ToString(System.Globalization.CultureInfo.InvariantCulture));
        if (failed || matched != gone) lines.Add("cleanup failed: stale account");
    }

    private static bool IsInteractiveProbeAccountName(string name)
    {
        if (name.Length != 15 || !name.StartsWith("pvu", StringComparison.Ordinal)) return false;
        for (var index = 3; index < name.Length; index++)
        {
            var value = name[index];
            if (!(value >= '0' && value <= '9') && !(value >= 'a' && value <= 'f')) return false;
        }
        return true;
    }

    private static void RunDesktopProbeInteractiveRows(string domain, string user, string runtime,
        string probeResultPath, List<string> lines, params string[] sensitive)
    {
        int targetSession;
        try
        {
            targetSession = SelectInteractiveSession(WTSGetActiveConsoleSessionId(), ReadWtsSessions());
        }
        catch (Exception error)
        {
            var detail = FormatProbeException(error, sensitive);
            lines.Add("PW set: BLOCKED no active interactive session");
            lines.Add("PWp: " + detail);
            lines.Add("PWd: " + detail);
            AppendDesktopProbeWdaFailure(lines, "PWA", detail);
            return;
        }

        var probeDirectory = Path.GetDirectoryName(probeResultPath) ??
            throw new InvalidOperationException("The desktop probe result directory is unknown.");
        var sidPath = Path.Combine(probeDirectory, "wd-logon-sids.txt");
        var fileSensitive = sensitive.Append(sidPath).ToArray();
        SecurityIdentifier? defaultSid = null;
        SecurityIdentifier? pwaSid = null;
        string? sidFileFailure = null;
        try
        {
            if (!File.Exists(sidPath))
            {
                sidFileFailure = "SKIP no logon SID file";
                lines.Add("PWd: " + sidFileFailure);
            }
            else
            {
                var sidValues = File.ReadAllLines(sidPath);
                fileSensitive = fileSensitive.Concat(sidValues).ToArray();
                if (sidValues.Length != 2)
                    throw new InvalidOperationException("The desktop probe SID file has an invalid line count.");
                defaultSid = new SecurityIdentifier(sidValues[0]);
                pwaSid = new SecurityIdentifier(sidValues[1]);
                fileSensitive = fileSensitive.Concat(new[] { defaultSid.Value, pwaSid.Value }).ToArray();
            }
        }
        catch (Exception error)
        {
            sidFileFailure = FormatProbeException(error, fileSensitive);
            lines.Add("PWd: " + sidFileFailure);
        }

        SecurityIdentifier? pwpSid = null;
        string? pwpSidFailure = null;
        try { pwpSid = AllocateDesktopProbeLogonSid(); }
        catch (Exception error) { pwpSidFailure = FormatProbeException(error, sensitive); }

        SafeAccessTokenHandle? pwpRaw = null;
        SafeAccessTokenHandle? defaultRaw = null;
        SafeAccessTokenHandle? pwaRaw = null;
        string? pwpLogonFailure = null;
        string? defaultLogonFailure = null;
        string? pwaLogonFailure = null;
        string? setFailure = null;
        var setSucceeded = false;
        var setReported = false;
        var zeroed = false;
        var passwordBuffer = IntPtr.Zero;
        try
        {
            passwordBuffer = Marshal.AllocHGlobal(66);
            FillPasswordBuffer(passwordBuffer, user);
            if (!string.Equals(domain, Environment.MachineName, StringComparison.OrdinalIgnoreCase))
            {
                setFailure = "BLOCKED runner account not local";
                lines.Add("PW set: " + setFailure);
                setReported = true;
            }
            else
            {
                var information = new UserInfo1003 { usri1003_password = passwordBuffer };
                var status = NetUserSetInfo(null, user, 1003, ref information, out var parameterError);
                if (status != 0)
                {
                    setFailure = "NERR " + status.ToString(
                        System.Globalization.CultureInfo.InvariantCulture) + " parm " + parameterError.ToString(
                        System.Globalization.CultureInfo.InvariantCulture);
                    lines.Add("PW set: " + setFailure);
                    setReported = true;
                }
                else
                {
                    lines.Add("PW set: ok");
                    setReported = true;
                    setSucceeded = true;
                    if (pwpSid is not null)
                        pwpRaw = TryCreateInteractiveToken("PWp", domain, user, pwpSid, passwordBuffer, lines,
                            out pwpLogonFailure, fileSensitive);
                    if (defaultSid is not null)
                        defaultRaw = TryCreateInteractiveToken("PWd", domain, user, defaultSid,
                            passwordBuffer, lines, out defaultLogonFailure, fileSensitive);
                    if (pwaSid is not null)
                        pwaRaw = TryCreateInteractiveToken("PWA", domain, user, pwaSid, passwordBuffer, lines,
                            out pwaLogonFailure, fileSensitive);
                }
            }
        }
        catch (Exception error)
        {
            setFailure = FormatProbeException(error, fileSensitive);
            if (!setReported) lines.Add("PW set: " + setFailure);
        }
        finally
        {
            if (passwordBuffer != IntPtr.Zero)
            {
                try
                {
                    for (var index = 0; index < 66; index++) Marshal.WriteByte(passwordBuffer, index, 0);
                    zeroed = true;
                    for (var index = 0; index < 66; index++)
                    {
                        if (Marshal.ReadByte(passwordBuffer, index) == 0) continue;
                        zeroed = false;
                        break;
                    }
                }
                catch { zeroed = false; }
                finally { Marshal.FreeHGlobal(passwordBuffer); }
            }
            lines.Add("PW zeroed: " + zeroed.ToString().ToLowerInvariant());
        }
        lines.Add("PW password: CSPRNG per run, memory only, zeroed after logon, never printed or passed in args, env or files; VM discarded, no restore");

        try
        {
            if (pwpRaw is not null)
            {
                var raw = pwpRaw;
                pwpRaw = null;
                RunInteractiveProbeDesktopRow("PWp", raw, pwpSid!, targetSession, runtime, lines,
                    fileSensitive);
            }
            else if (pwpSidFailure is not null)
                lines.Add("PWp: " + pwpSidFailure);
            else if (pwpLogonFailure is not null)
                lines.Add("PWp: " + pwpLogonFailure);
            else if (!setSucceeded)
                lines.Add("PWp: " + (setFailure ?? "SKIP set did not succeed"));

            if (sidFileFailure is null)
            {
                if (defaultRaw is not null)
                {
                    var raw = defaultRaw;
                    defaultRaw = null;
                    RunInteractiveProbeDesktopRow("PWd", raw, defaultSid!, targetSession, runtime, lines,
                        fileSensitive);
                }
                else if (defaultLogonFailure is not null)
                    lines.Add("PWd: " + defaultLogonFailure);
                else if (!setSucceeded)
                    lines.Add("PWd: " + (setFailure ?? "SKIP set did not succeed"));
            }

            if (sidFileFailure is not null)
                AppendDesktopProbeWdaFailure(lines, "PWA", sidFileFailure);
            else if (pwaRaw is not null)
            {
                var raw = pwaRaw;
                pwaRaw = null;
                RunInteractiveProbeAppSaveRow(raw, pwaSid!, targetSession, runtime, probeResultPath,
                    lines, fileSensitive);
            }
            else if (pwaLogonFailure is not null)
                AppendDesktopProbeWdaFailure(lines, "PWA", pwaLogonFailure);
            else
                AppendDesktopProbeWdaFailure(lines, "PWA",
                    setFailure ?? "SKIP set did not succeed");
        }
        finally
        {
            Exception? cleanupError = null;
            cleanupError = DisposeOwned(cleanupError, pwpRaw);
            cleanupError = DisposeOwned(cleanupError, defaultRaw);
            cleanupError = DisposeOwned(cleanupError, pwaRaw);
            if (cleanupError is not null)
                lines.Add("cleanup failed: PW " + FormatProbeException(cleanupError, fileSensitive));
        }
    }

    private static SafeAccessTokenHandle? TryCreateInteractiveToken(string row, string domain, string user,
        SecurityIdentifier logonSid, IntPtr passwordPtr, List<string> lines, out string? failure,
        params string[] sensitive)
    {
        failure = null;
        try
        {
            var token = CreatePasswordToken(domain, user, logonSid, passwordPtr);
            var prefix = row is "U" or "N" or "PWA" ? row + " logon" : "PW logon " + row;
            lines.Add(prefix + ": ok");
            return token;
        }
        catch (Exception error)
        {
            failure = FormatInteractiveProbeException(error, sensitive);
            var prefix = row is "U" or "N" or "PWA" ? row + " logon" : "PW logon " + row;
            var code = error switch
            {
                LauncherException launcherError => (int?)launcherError.Code,
                Win32Exception win32Error => win32Error.NativeErrorCode,
                _ => null
            };
            lines.Add(code.HasValue
                ? prefix + ": Win32 " + code.Value.ToString(
                    System.Globalization.CultureInfo.InvariantCulture)
                : prefix + ": " + failure);
            return null;
        }
    }

    private static void RunInteractiveProbeDesktopRow(string rowName, SafeAccessTokenHandle raw,
        SecurityIdentifier parentLogonSid, int targetSession, string runtime, List<string> lines,
        params string[] sensitive)
    {
        RunInteractiveProbeDesktopRow(rowName, raw, parentLogonSid, targetSession, runtime, lines,
            filter: true, liveLuid: null, sensitive: sensitive);
    }

    private static void RunInteractiveProbeDesktopRow(string rowName, SafeAccessTokenHandle raw,
        SecurityIdentifier parentLogonSid, int targetSession, string runtime, List<string> lines,
        bool filter, PrivilegeChecks.PrivilegeLuid? liveLuid, uint? probeFlags = null,
        params string[] sensitive)
    {
        SafeAccessTokenHandle? primary = null;
        try
        {
            primary = CreateInteractiveProbePrimary(rowName, raw, parentLogonSid, targetSession, lines,
                filter, liveLuid, probeFlags);
            var row = new DesktopProbeRow(rowName, DesktopProbeToken.FilteredS4u, false, false,
                NoPrivateStation: true, RunnerDefaultDesktop: true);
            RunDesktopProbeRow(row, primary, runtime, GetLogonSid(primary), ReadTokenUserSid(primary),
                lines, sensitive);
        }
        catch (Exception error)
        {
            lines.Add(rowName + ": " + FormatInteractiveProbeException(error, sensitive));
        }
        finally
        {
            Exception? cleanupError = null;
            cleanupError = DisposeOwned(cleanupError, primary);
            if (cleanupError is not null)
                lines.Add("cleanup failed: " + rowName + " " + FormatProbeException(cleanupError, sensitive));
        }
    }

    private static void RunInteractiveProbeAppSaveRow(SafeAccessTokenHandle raw,
        SecurityIdentifier parentLogonSid, int targetSession, string runtime, string probeResultPath,
        List<string> lines, params string[] sensitive)
    {
        SafeAccessTokenHandle? primary = null;
        try
        {
            var pwpSucceeded = lines.Any(line => string.Equals(line,
                "PWp: CreateProcessAsUserW ok; child exit code 0x00000000", StringComparison.Ordinal));
            var shape = pwpSucceeded ? "PWp" : "PWd";
            lines.Add("PWA shape: " + shape);
            primary = CreateInteractiveProbePrimary("PWA", raw, parentLogonSid, targetSession, lines,
                filter: true, liveLuid: null);
            RunDesktopProbeAppSaveChild(primary, runtime, probeResultPath,
                pwpSucceeded ? string.Empty : "winsta0\\default", "PWA", lines, sensitive);
        }
        catch (Exception error)
        {
            AppendDesktopProbeWdaFailure(lines, "PWA", FormatInteractiveProbeException(error, sensitive));
        }
        finally
        {
            Exception? cleanupError = null;
            cleanupError = DisposeOwned(cleanupError, primary);
            if (cleanupError is not null)
                lines.Add("cleanup failed: PWA " + FormatProbeException(cleanupError, sensitive));
        }
    }

    private static SafeAccessTokenHandle FilterProbeToken(SafeAccessTokenHandle raw, uint flags)
    {
        var administrators = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        var sidBytes = new byte[administrators.BinaryLength];
        administrators.GetBinaryForm(sidBytes, 0);
        var sid = Marshal.AllocHGlobal(sidBytes.Length);
        try
        {
            Marshal.Copy(sidBytes, 0, sid, sidBytes.Length);
            var ba = new PublicationAccessChecks.GroupInfo { Sid = sid, Attributes = 0 };
            if (!CreateRestrictedTokenProbe(raw, flags, 1, [ba], 0, IntPtr.Zero, 0, IntPtr.Zero,
                out var token))
            {
                var error = Marshal.GetLastWin32Error();
                token.Dispose();
                throw Failure("CreateRestrictedToken", error);
            }

            try
            {
                SetTokenIntegrityLevel(token, new SecurityIdentifier("S-1-16-8192"));
                return token;
            }
            catch
            {
                token.Dispose();
                throw;
            }
        }
        finally { Marshal.FreeHGlobal(sid); }
    }

    private static SafeAccessTokenHandle CreateInteractiveProbePrimary(string rowName,
        SafeAccessTokenHandle raw, SecurityIdentifier parentLogonSid, int targetSession,
        List<string> lines, bool filter, PrivilegeChecks.PrivilegeLuid? liveLuid,
        uint? probeFlags = null)
    {
        SafeAccessTokenHandle? filtered = null;
        SafeAccessTokenHandle? primary = null;
        try
        {
            var rawElevation = ReadTokenValue<int>(raw, 18, "TokenElevationType");
            var source = raw;
            if (filter)
            {
                filtered = probeFlags.HasValue
                    ? FilterProbeToken(raw, probeFlags.Value)
                    : PublicationAccessChecks.StandardUser(raw, true);
                source = filtered;
            }
            primary = DuplicateProbePrimaryToken(source, "interactive probe token", 0x0000018B);
            using (new PrivilegeScope("Set validation token session", "SeTcbPrivilege"))
            {
                if (!SetTokenInformation(primary, 12, ref targetSession, 4))
                    throw Failure("SetTokenInformation(TokenSessionId)", Marshal.GetLastWin32Error());
            }
            var finalElevation = ReadTokenValue<int>(primary, 18, "TokenElevationType");
            var elevated = ReadTokenValue<int>(primary, 20, "TokenElevation") != 0;
            var appliedFlags = filter ? probeFlags ?? 5u : (uint?)null;
            var authenticationId = ReadTokenValue<TokenStatistics>(primary, 10, "TokenStatistics").AuthenticationId;
            var session = liveLuid is null ? "unknown" :
                authenticationId.High == liveLuid.Value.High && authenticationId.Low == liveLuid.Value.Low
                    ? "existing" : "new";
            var integrity = ReadIntegrityRid(primary);
            var interactive = TokenContainsGroup(primary,
                new SecurityIdentifier(WellKnownSidType.InteractiveSid, null));
            var local = TokenContainsGroup(primary, new SecurityIdentifier(WellKnownSidType.LocalSid, null));
            var parentSidMatches = GetLogonSid(primary).Equals(parentLogonSid);
            lines.Add(rowName + " facts: elevation raw " + rawElevation.ToString(
                System.Globalization.CultureInfo.InvariantCulture) + " final " + finalElevation.ToString(
                System.Globalization.CultureInfo.InvariantCulture) + "; filtered " + (filter ? "y" : "n") +
                "; flags " + (appliedFlags.HasValue ? "0x" + appliedFlags.Value.ToString("X8",
                    System.Globalization.CultureInfo.InvariantCulture) : "none") + "; elevated " +
                elevated.ToString().ToLowerInvariant() +
                "; session " + session + "; IL 0x" + integrity.ToString("X8") + "; IU " +
                (interactive ? "present" : "absent") + "; LOCAL " + (local ? "present" : "absent") +
                "; logon SID is parent SID " + parentSidMatches.ToString().ToLowerInvariant());
            var result = primary;
            primary = null;
            return result;
        }
        catch
        {
            primary?.Dispose();
            throw;
        }
        finally
        {
            filtered?.Dispose();
            raw.Dispose();
        }
    }

    private static bool TokenContainsGroup(SafeAccessTokenHandle token, SecurityIdentifier target)
    {
        var size = GetTokenInfoSize(token, 2, "TokenGroups");
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            if (!GetTokenInformation(token, 2, buffer, size, out _))
                throw Failure("GetTokenInformation(TokenGroups)", Marshal.GetLastWin32Error());
            var count = Marshal.ReadInt32(buffer);
            if (count < 0) throw new InvalidOperationException("TokenGroups returned a negative count.");
            var offset = Marshal.OffsetOf<TokenGroupsHeader>(nameof(TokenGroupsHeader.First)).ToInt32();
            var entrySize = Marshal.SizeOf<PublicationAccessChecks.GroupInfo>();
            for (var index = 0; index < count; index++)
            {
                var entry = Marshal.PtrToStructure<PublicationAccessChecks.GroupInfo>(
                    IntPtr.Add(buffer, offset + index * entrySize));
                if (new SecurityIdentifier(entry.Sid) == target) return true;
            }
            return false;
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static void FillPasswordBuffer(IntPtr buffer, string user)
    {
        while (true)
        {
            for (var index = 0; index < 66; index++) Marshal.WriteByte(buffer, index, 0);
            var hasUpper = false;
            var hasLower = false;
            var hasDigit = false;
            var hasSymbol = false;
            for (var index = 0; index < 32; index++)
            {
                var value = RandomNumberGenerator.GetInt32(0x21, 0x7F);
                Marshal.WriteInt16(buffer, index * 2, (short)value);
                hasUpper |= value >= 'A' && value <= 'Z';
                hasLower |= value >= 'a' && value <= 'z';
                hasDigit |= value >= '0' && value <= '9';
                hasSymbol |= !(value >= 'A' && value <= 'Z') && !(value >= 'a' && value <= 'z') &&
                    !(value >= '0' && value <= '9');
            }
            Marshal.WriteInt16(buffer, 64, 0);
            var hasNameRun = false;
            for (var nameIndex = 0; nameIndex + 2 < user.Length && !hasNameRun; nameIndex++)
            {
                for (var passwordIndex = 0; passwordIndex < 30; passwordIndex++)
                {
                    var matches = true;
                    for (var offset = 0; offset < 3; offset++)
                    {
                        var passwordValue = (char)Marshal.ReadInt16(buffer, (passwordIndex + offset) * 2);
                        if (char.ToUpperInvariant(passwordValue) == char.ToUpperInvariant(user[nameIndex + offset]))
                            continue;
                        matches = false;
                        break;
                    }
                    if (!matches) continue;
                    hasNameRun = true;
                    break;
                }
            }
            if (hasUpper && hasLower && hasDigit && hasSymbol && !hasNameRun) return;
        }
    }

    private static void RunDesktopProbeLogonSidRows(string domain, string user, string runtime,
        string probeResultPath, List<string> lines, params string[] sensitive)
    {
        var probeDirectory = Path.GetDirectoryName(probeResultPath) ??
            throw new InvalidOperationException("The desktop probe result directory is unknown.");
        var sidPath = Path.Combine(probeDirectory, "wd-logon-sids.txt");
        if (!File.Exists(sidPath))
        {
            lines.Add("WD: SKIP no logon SID file");
            lines.Add("WDA: SKIP no logon SID file");
            return;
        }

        string[] sidValues;
        SecurityIdentifier sid1;
        SecurityIdentifier sid2;
        var fileSensitive = sensitive.Append(sidPath).ToArray();
        try
        {
            sidValues = File.ReadAllLines(sidPath);
            fileSensitive = fileSensitive.Concat(sidValues).ToArray();
            if (sidValues.Length != 2)
                throw new InvalidOperationException("The desktop probe SID file has an invalid line count.");
            sid1 = new SecurityIdentifier(sidValues[0]);
            sid2 = new SecurityIdentifier(sidValues[1]);
        }
        catch (Exception error)
        {
            var detail = FormatProbeException(error, fileSensitive);
            lines.Add("WD logon SID is parent SID: false");
            lines.Add("WD: " + detail);
            AppendDesktopProbeWdaFailure(lines, "WDA", detail);
            return;
        }

        var wdSensitive = fileSensitive.Append(sid1.Value).ToArray();
        var wdaSensitive = wdSensitive.Append(sid2.Value).ToArray();
        int targetSession;
        try
        {
            targetSession = SelectInteractiveSession(WTSGetActiveConsoleSessionId(), ReadWtsSessions());
        }
        catch (Exception error)
        {
            var detail = FormatProbeException(error, wdaSensitive);
            lines.Add("WD logon SID is parent SID: false");
            lines.Add("WD: " + detail);
            AppendDesktopProbeWdaFailure(lines, "WDA", detail);
            return;
        }

        RunDesktopProbeWindowDesktopRow(domain, user, runtime, sid1, targetSession, lines, wdSensitive);
        RunDesktopProbeWindowAppSaveRow(domain, user, runtime, probeResultPath, sid2,
            targetSession, lines, wdaSensitive);
    }

    private static void RunDesktopProbeWindowDesktopRow(string domain, string user, string runtime,
        SecurityIdentifier parentLogonSid, int targetSession, List<string> lines,
        params string[] sensitive)
    {
        var logonSidChecked = false;
        try
        {
            using var source = CreateS4UToken(domain, user, logonSid: parentLogonSid);
            using var token = PublicationAccessChecks.StandardUser(source, true);
            var parentSidMatches = GetLogonSid(token).Equals(parentLogonSid);
            lines.Add("WD logon SID is parent SID: " + parentSidMatches.ToString().ToLowerInvariant());
            logonSidChecked = true;
            using var primary = DuplicateProbePrimaryToken(token, "S4U token", 0x0000018B);
            using (new PrivilegeScope("Set validation token session", "SeTcbPrivilege"))
            {
                if (!SetTokenInformation(primary, 12, ref targetSession, 4))
                    throw Failure("SetTokenInformation(TokenSessionId)", Marshal.GetLastWin32Error());
            }
            var row = new DesktopProbeRow("WD", DesktopProbeToken.FilteredS4u, false, false,
                NoPrivateStation: true, RunnerDefaultDesktop: true);
            RunDesktopProbeRow(row, primary, runtime, GetLogonSid(primary), ReadTokenUserSid(primary),
                lines, sensitive);
        }
        catch (Exception error)
        {
            if (!logonSidChecked) lines.Add("WD logon SID is parent SID: false");
            lines.Add("WD: " + FormatProbeException(error, sensitive));
        }
    }

    private static void RunDesktopProbeWindowAppSaveRow(string domain, string user, string runtime,
        string probeResultPath, SecurityIdentifier parentLogonSid, int targetSession,
        List<string> lines, params string[] sensitive)
    {
        try
        {
            using var source = CreateS4UToken(domain, user, logonSid: parentLogonSid);
            using var token = PublicationAccessChecks.StandardUser(source, true);
            using var primary = DuplicateProbePrimaryToken(token, "S4U token", 0x0000018B);
            using (new PrivilegeScope("Set validation token session", "SeTcbPrivilege"))
            {
                if (!SetTokenInformation(primary, 12, ref targetSession, 4))
                    throw Failure("SetTokenInformation(TokenSessionId)", Marshal.GetLastWin32Error());
            }
            RunDesktopProbeAppSaveChild(primary, runtime, probeResultPath, "winsta0\\default", "WDA",
                lines, sensitive);
        }
        catch (Exception error)
        {
            AppendDesktopProbeWdaFailure(lines, "WDA", FormatProbeException(error, sensitive));
        }
    }

    private static void AppendDesktopProbeWdaFailure(List<string> lines, string rowName, string detail)
    {
        lines.Add(rowName + " check SID==runner false");
        lines.Add(rowName + " check not elevated false");
        lines.Add(rowName + " check medium false");
        lines.Add(rowName + " check LUID!=runner false");
        lines.Add(rowName + ": " + detail);
        lines.Add(rowName + ": ready false save false exit 0xFFFFFFFF");
    }

    private static int SelectInteractiveSession(uint console, IReadOnlyList<WtsSessionState> sessions)
    {
        var selected = sessions.FirstOrDefault(session => session.SessionId == console);
        var state = selected is null ? "missing" :
            selected.State.ToString(System.Globalization.CultureInfo.InvariantCulture);
        if (console == uint.MaxValue || console == 0 || selected is null || selected.State != 0)
            throw new NoActiveInteractiveSessionException(console, state);
        return checked((int)console);
    }

    private static IReadOnlyList<WtsSessionState> ReadWtsSessions()
    {
        IntPtr sessions = IntPtr.Zero;
        try
        {
            if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out sessions, out var count))
                throw Failure("WTSEnumerateSessionsW", Marshal.GetLastWin32Error());
            if (count < 0 || count > 65536)
                throw new InvalidOperationException("WTSEnumerateSessionsW returned an invalid count.");
            var rows = new List<WtsSessionState>(count);
            var size = Marshal.SizeOf<WtsSessionInfo>();
            for (var index = 0; index < count; index++)
            {
                var session = Marshal.PtrToStructure<WtsSessionInfo>(IntPtr.Add(sessions, checked(index * size)));
                rows.Add(new WtsSessionState(session.SessionId, session.State));
            }
            return rows;
        }
        finally
        {
            if (sessions != IntPtr.Zero) WTSFreeMemory(sessions);
        }
    }

    private static void RunDesktopProbeServiceGroupRow(string domain, string user, string runtime,
        List<string> lines, params string[] sensitive)
    {
        SafeAccessTokenHandle? source = null;
        SafeAccessTokenHandle? token = null;
        SecurityIdentifier? requestedLogonSid = null;
        var rowSensitive = sensitive;
        try
        {
            try
            {
                requestedLogonSid = AllocateDesktopProbeLogonSid();
                rowSensitive = sensitive.Append(requestedLogonSid.Value).ToArray();
                source = CreateS4UToken(domain, user, addServiceGroup: true,
                    logonSid: requestedLogonSid);
                lines.Add("S4S LsaLogonUser: ok");
            }
            catch (Exception error)
            {
                var detail = FormatProbeException(error, rowSensitive);
                lines.Add("S4S LsaLogonUser: " + detail);
                lines.Add("S4S SERVICE group: absent");
                lines.Add("S4S logon SID: absent");
                lines.Add("S4S: " + detail);
                return;
            }

            try { token = PublicationAccessChecks.StandardUser(source, true); }
            catch (Exception error)
            {
                var detail = FormatProbeException(error, rowSensitive);
                lines.Add("S4S SERVICE group: absent");
                lines.Add("S4S logon SID: absent");
                lines.Add("S4S: " + detail);
                return;
            }

            try
            {
                var attributes = ReadTokenGroupAttributes(token,
                    new SecurityIdentifier(WellKnownSidType.ServiceSid, null));
                lines.Add("S4S SERVICE group: present 0x" + attributes.ToString("X8"));
            }
            catch (InvalidOperationException error) when
                (error.Message == "A requested token group was not present.")
            {
                lines.Add("S4S SERVICE group: absent");
            }
            catch (Exception error)
            {
                lines.Add("S4S SERVICE group: absent");
                lines.Add("S4S SERVICE group check: " + FormatProbeException(error, rowSensitive));
            }

            try
            {
                var actualLogonSid = TryGetProbeLogonSid(token);
                lines.Add("S4S logon SID: " +
                    (actualLogonSid is not null && actualLogonSid.Equals(requestedLogonSid)
                        ? "present" : "absent"));
            }
            catch (Exception error)
            {
                lines.Add("S4S logon SID: absent");
                lines.Add("S4S logon SID check: " + FormatProbeException(error, rowSensitive));
            }

            try
            {
                var row = new DesktopProbeRow("S4S", DesktopProbeToken.FilteredS4u, false, false);
                RunDesktopProbeRow(row, token!, runtime, GetLogonSid(token!), ReadTokenUserSid(token!), lines,
                    rowSensitive);
            }
            catch (Exception error) { lines.Add("S4S: " + FormatProbeException(error, rowSensitive)); }
        }
        finally
        {
            Exception? cleanupError = null;
            cleanupError = DisposeOwned(cleanupError, token);
            cleanupError = DisposeOwned(cleanupError, source);
            if (cleanupError is not null)
                lines.Add("cleanup failed: S4S " + FormatProbeException(cleanupError, rowSensitive));
        }
    }

    private static void RunDesktopProbeNoActiveSessionRow(IReadOnlyList<WtsSessionState> sessions,
        List<string> lines)
    {
        try
        {
            var selected = SelectInteractiveSession(uint.MaxValue, sessions);
            lines.Add("NS: BUG returned " + selected.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }
        catch (NoActiveInteractiveSessionException error) { lines.Add("NS: " + error.Message); }
        catch (Exception error) { lines.Add("NS: " + FormatProbeException(error)); }
    }

    private static void RunDesktopProbeAppSaveChild(SafeAccessTokenHandle token, string runtime,
        string probeResultPath, string desktopName, string rowName, List<string> lines,
        params string[] sensitive)
    {
        SafeProcessHandle? process = null;
        SafeWaitHandle? thread = null;
        IDisposable? job = null;
        IntPtr desktopPath = IntPtr.Zero;
        Exception? cleanupError = null;
        Exception? saveError = null;
        string? readyError = null;
        string? runError = null;
        var ready = false;
        var stateMatches = false;
        var sidMatches = false;
        var notElevated = false;
        var mediumIntegrity = false;
        var separateLogon = false;
        uint childExitCode = uint.MaxValue;
        string[] rowSensitive = sensitive.Append(runtime).Append(probeResultPath).ToArray();
        string? errorPath = null;
        string? stderrPath = null;
        try
        {
            var probeDirectory = Path.GetDirectoryName(probeResultPath) ??
                throw new InvalidOperationException("The desktop probe result directory is unknown.");
            var appSaveDirectory = Path.Combine(probeDirectory, "x1a");
            var inputPath = Path.Combine(appSaveDirectory, "app-save.bytes");
            var statePath = Path.Combine(appSaveDirectory, "state.json");
            var readyPath = Path.Combine(appSaveDirectory, "app-save.ready");
            var goPath = Path.Combine(appSaveDirectory, "app-save.go");
            errorPath = Path.Combine(appSaveDirectory, "app-save.error");
            stderrPath = Path.Combine(probeDirectory, rowName + "-stderr.txt");
            var runnerFactsPath = Path.Combine(appSaveDirectory, "runner-facts.json");
            rowSensitive = rowSensitive.Concat(new[]
            {
                appSaveDirectory, inputPath, statePath, readyPath, goPath, errorPath, runnerFactsPath, stderrPath
            }).ToArray();
            var runnerFacts = JsonSerializer.Deserialize<PublicationTokenFacts>(File.ReadAllText(runnerFactsPath)) ??
                throw new InvalidOperationException("The runner returned no app-save token facts.");
            rowSensitive = rowSensitive.Append(runnerFacts.UserSid).ToArray();
            var command = PublicationAccessChecks.ValidationCommand(runtime, "--publication-app-save-child",
                inputPath, statePath, readyPath, goPath, errorPath);
            var commandLine = new StringBuilder(command.CommandLine);
            desktopPath = Marshal.StringToHGlobalUni(desktopName);
            PublicationAccessChecks.ProcessInformation info;
            var attributeList = IntPtr.Zero;
            var handleList = IntPtr.Zero;
            var attributesInitialized = false;
            using (var stderrHandle = File.OpenHandle(stderrPath, FileMode.CreateNew,
                FileAccess.Write, FileShare.ReadWrite))
            {
                try
                {
                    var stderrHandleValue = stderrHandle.DangerousGetHandle();
                    if (!SetHandleInformation(stderrHandleValue, 1, 1))
                        throw Failure("SetHandleInformation(stderr)", Marshal.GetLastWin32Error());
                    var attributeSize = IntPtr.Zero;
                    InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref attributeSize);
                    if (attributeSize == IntPtr.Zero)
                        throw Failure("InitializeProcThreadAttributeList(size)", Marshal.GetLastWin32Error());
                    attributeList = Marshal.AllocHGlobal(attributeSize);
                    if (!InitializeProcThreadAttributeList(attributeList, 1, 0, ref attributeSize))
                        throw Failure("InitializeProcThreadAttributeList", Marshal.GetLastWin32Error());
                    attributesInitialized = true;
                    handleList = Marshal.AllocHGlobal(IntPtr.Size);
                    Marshal.WriteIntPtr(handleList, stderrHandleValue);
                    if (!UpdateProcThreadAttribute(attributeList, 0, new IntPtr(0x20002), handleList,
                        new IntPtr(IntPtr.Size), IntPtr.Zero, IntPtr.Zero))
                        throw Failure("UpdateProcThreadAttribute(handle list)", Marshal.GetLastWin32Error());

                    var startup = new StartupInfoEx
                    {
                        Startup = new PublicationAccessChecks.StartupInfo
                        {
                            Size = (uint)Marshal.SizeOf<StartupInfoEx>(),
                            Desktop = desktopPath,
                            Flags = 0x100,
                            StdInput = IntPtr.Zero,
                            StdOutput = stderrHandleValue,
                            StdError = stderrHandleValue
                        },
                        AttributeList = attributeList
                    };
                    bool created;
                    int createError;
                    using (new PrivilegeScope("Create a validation app child",
                        "SeAssignPrimaryTokenPrivilege", "SeIncreaseQuotaPrivilege"))
                    {
                        try
                        {
                            created = CreateProcessAsUserEx(token, command.Executable, commandLine,
                                IntPtr.Zero, IntPtr.Zero, true, 0x08000004 | 0x00080000,
                                IntPtr.Zero, runtime, ref startup, out info);
                            createError = created ? 0 : Marshal.GetLastWin32Error();
                        }
                        finally { stderrHandle.Dispose(); }
                        if (!created) throw Failure("CreateProcessAsUserW", createError);
                        process = new SafeProcessHandle(info.Process, true);
                        thread = new SafeWaitHandle(info.Thread, true);
                        job = OwnJob(process);
                    }
                }
                finally
                {
                    if (attributesInitialized) DeleteProcThreadAttributeList(attributeList);
                    if (attributeList != IntPtr.Zero) Marshal.FreeHGlobal(attributeList);
                    if (handleList != IntPtr.Zero) Marshal.FreeHGlobal(handleList);
                }
            }

            if (process is null || thread is null)
                throw new InvalidOperationException("CreateProcessAsUserW returned incomplete app save handles.");
            AppendChildJobFacts(rowName, process, lines);
            AppendChildTokenFacts(rowName, process, info.ProcessId, lines, rowSensitive);
            if (ResumeThread(thread) == uint.MaxValue)
                throw Failure("ResumeThread", Marshal.GetLastWin32Error());

            PublicationTokenFacts childFacts;
            try
            {
                childFacts = WaitForDesktopProbeAppReady(process, readyPath, errorPath,
                    TimeSpan.FromSeconds(120));
                ready = true;
            }
            catch (ProbeAppReadyException error)
            {
                readyError = error.Reason;
                if (!string.IsNullOrWhiteSpace(error.ErrorText))
                    readyError += ": " + MaskProbeText(error.ErrorText, rowSensitive);
                if (PublicationAccessChecks.GetExitCodeProcess(process.DangerousGetHandle(), out var earlyCode))
                    childExitCode = earlyCode;
                childFacts = null!;
            }

            if (ready)
            {
                sidMatches = childFacts.UserSid == runnerFacts.UserSid;
                notElevated = !childFacts.IsElevated;
                mediumIntegrity = childFacts.IntegrityRid == 0x00002000;
                separateLogon = childFacts.LogonHigh != runnerFacts.LogonHigh ||
                    childFacts.LogonLow != runnerFacts.LogonLow;
            }

            if (ready)
            {
                try
                {
                    File.WriteAllText(goPath, "go");
                    var wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 5000);
                    if (wait == 0x102)
                    {
                        if (PublicationAccessChecks.GetExitCodeProcess(process.DangerousGetHandle(), out var activeCode))
                            childExitCode = activeCode;
                        throw new TimeoutException("The app save child did not exit within 5 seconds.");
                    }
                    if (wait != 0)
                        throw Failure("WaitForSingleObject(app save child)", Marshal.GetLastWin32Error());
                    if (!PublicationAccessChecks.GetExitCodeProcess(process.DangerousGetHandle(), out var exitCode))
                        throw Failure("GetExitCodeProcess(app save child)", Marshal.GetLastWin32Error());
                    childExitCode = exitCode;
                    stateMatches = File.ReadAllBytes(statePath).SequenceEqual(File.ReadAllBytes(inputPath));
                }
                catch (Exception error) { saveError = error; }
            }
        }
        catch (Exception error)
        {
            runError = FormatProbeException(error, rowSensitive);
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
                            throw Failure("TerminateProcess(app save child cleanup)", Marshal.GetLastWin32Error());
                        wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 10000);
                        if (wait == 0x102)
                            throw Failure("WaitForSingleObject(app save child cleanup)", 258);
                    }
                    if (wait != 0)
                        throw Failure("WaitForSingleObject(app save child cleanup)", Marshal.GetLastWin32Error());
                    if (PublicationAccessChecks.GetExitCodeProcess(process.DangerousGetHandle(), out var finalCode))
                        childExitCode = finalCode;
                }
                catch (Exception error) { cleanupError = CombineFailure(cleanupError, error); }
            }
            cleanupError = DisposeOwned(cleanupError, job);
            cleanupError = DisposeOwned(cleanupError, thread);
            cleanupError = DisposeOwned(cleanupError, process);
            if (desktopPath != IntPtr.Zero) Marshal.FreeHGlobal(desktopPath);
            if (cleanupError is not null)
                lines.Add("cleanup failed: " + rowName + " " + FormatProbeException(cleanupError, rowSensitive));
        }

        AppendDesktopProbeCapturedFile(errorPath, rowName, "error file", true, lines, rowSensitive);
        AppendDesktopProbeCapturedFile(stderrPath, rowName, "stderr", false, lines, rowSensitive);
        if (stderrPath is not null)
        {
            try { if (File.Exists(stderrPath)) File.Delete(stderrPath); }
            catch { lines.Add("cleanup failed: " + rowName + " stderr file"); }
        }

        lines.Add(rowName + " check SID==runner " + sidMatches.ToString().ToLowerInvariant());
        lines.Add(rowName + " check not elevated " + notElevated.ToString().ToLowerInvariant());
        lines.Add(rowName + " check medium " + mediumIntegrity.ToString().ToLowerInvariant());
        lines.Add(rowName + " check LUID!=runner " + separateLogon.ToString().ToLowerInvariant());
        if (readyError is not null) lines.Add(rowName + " ready error: " + readyError);
        if (runError is not null) lines.Add(rowName + ": " + runError);
        if (saveError is not null) lines.Add(rowName + " save failure: " + FormatProbeException(saveError, rowSensitive));
        var save = ready && saveError is null && stateMatches && childExitCode == 0;
        lines.Add(rowName + ": ready " + ready.ToString().ToLowerInvariant() + " save " +
            save.ToString().ToLowerInvariant() + " exit 0x" + childExitCode.ToString("X8"));
    }

    private static void AppendDesktopProbeCapturedFile(string? path, string rowName, string label,
        bool missingText, List<string> lines, params string[] sensitive)
    {
        if (path is null || !File.Exists(path))
        {
            lines.Add(rowName + " " + label + ": " + (missingText ? "absent" : "empty"));
            return;
        }
        try
        {
            var content = File.ReadAllLines(path).Where(line => !string.IsNullOrWhiteSpace(line)).Take(20).ToArray();
            if (content.Length == 0)
            {
                lines.Add(rowName + " " + label + ": " + (missingText ? "empty" : "empty"));
                return;
            }
            foreach (var line in content)
            {
                var masked = MaskProbeText(line, sensitive);
                lines.Add(rowName + " " + label + ": " + (masked.Length > 300 ? masked[..300] : masked));
            }
        }
        catch (Exception error)
        {
            var masked = MaskProbeText(error.Message, sensitive);
            lines.Add(rowName + " " + label + ": " + (masked.Length > 300 ? masked[..300] : masked));
        }
    }

    private static PublicationTokenFacts WaitForDesktopProbeAppReady(SafeProcessHandle process,
        string readyPath, string errorPath, TimeSpan timeout)
    {
        var clock = Stopwatch.StartNew();
        while (true)
        {
            if (File.Exists(readyPath))
            {
                try
                {
                    var facts = JsonSerializer.Deserialize<PublicationTokenFacts>(File.ReadAllText(readyPath)) ??
                        throw new InvalidOperationException("The app save child returned no token facts.");
                    var readyWait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0);
                    if (readyWait == 0)
                        throw new ProbeAppReadyException("ChildExitedAfterReady", ReadProbeAppSaveError(errorPath));
                    if (readyWait != 0x102)
                        throw Failure("WaitForSingleObject(app save child after ready)", Marshal.GetLastWin32Error());
                    return facts;
                }
                catch (ProbeAppReadyException) { throw; }
                catch (Exception error)
                {
                    throw new ProbeAppReadyException("InvalidReadyFacts",
                        ReadProbeAppSaveError(errorPath) ?? error.Message);
                }
            }
            var errorText = ReadProbeAppSaveError(errorPath);
            if (errorText is not null)
                throw new ProbeAppReadyException("ChildReportedError", errorText);
            var wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0);
            if (wait == 0)
                throw new ProbeAppReadyException("ChildExitedBeforeReady", null);
            if (wait != 0x102)
                throw Failure("WaitForSingleObject(app save child before ready)", Marshal.GetLastWin32Error());
            if (clock.Elapsed >= timeout)
                throw new ProbeAppReadyException("Timeout", ReadProbeAppSaveError(errorPath));
            Thread.Sleep(50);
        }
    }

    private static string? ReadProbeAppSaveError(string errorPath) =>
        File.Exists(errorPath) ? File.ReadAllText(errorPath) : null;

    private static IntPtr OpenLocalLsaPolicy()
    {
        var attributes = new ObjectAttributes { Length = Marshal.SizeOf<ObjectAttributes>() };
        var status = LsaOpenPolicy(IntPtr.Zero, ref attributes, 0x00000001 | 0x00000010 | 0x00000800,
            out var policy);
        if (status != 0)
        {
            Exception failure = new ProbeNtStatusException("LsaOpenPolicy", status);
            if (policy != IntPtr.Zero)
            {
                    try
                    {
                        var closeStatus = LsaClose(policy);
                        if (closeStatus != 0)
                            failure = new ProbeNtStatusException("LsaOpenPolicy/LsaClose", closeStatus);
                    }
                    catch (Exception closeError) { failure = CombineFailure(failure, closeError); }
            }
            throw failure;
        }
        if (policy == IntPtr.Zero)
            throw new InvalidOperationException("LsaOpenPolicy returned no policy handle.");
        return policy;
    }

    private static bool LsaAccountHasRight(IntPtr policy, SecurityIdentifier accountSid, string rightName)
    {
        var sid = AllocateSidBuffer(accountSid);
        IntPtr rights = IntPtr.Zero;
        try
        {
            var status = LsaEnumerateAccountRights(policy, sid, out rights, out var count);
            if (status == 0xC0000034) return false;
            if (status != 0) throw new ProbeNtStatusException("LsaEnumerateAccountRights", status);
            if (count != 0 && rights == IntPtr.Zero)
                throw new InvalidOperationException("LsaEnumerateAccountRights returned no buffer.");
            var structureSize = Marshal.SizeOf<LsaUnicodeString>();
            for (uint index = 0; index < count; index++)
            {
                var value = Marshal.PtrToStructure<LsaUnicodeString>(
                    IntPtr.Add(rights, checked((int)index * structureSize)));
                var name = Marshal.PtrToStringUni(value.Buffer, value.Length / sizeof(char));
                if (string.Equals(name, rightName, StringComparison.OrdinalIgnoreCase)) return true;
            }
            return false;
        }
        finally
        {
            try
            {
                if (rights != IntPtr.Zero)
                {
                    var freeStatus = LsaFreeMemory(rights);
                    if (freeStatus != 0) throw new ProbeNtStatusException("LsaFreeMemory", freeStatus);
                }
            }
            finally { Marshal.FreeHGlobal(sid); }
        }
    }

    private static uint LsaAddAccountRight(IntPtr policy, SecurityIdentifier accountSid, string rightName)
    {
        var sid = AllocateSidBuffer(accountSid);
        IntPtr nameBuffer = IntPtr.Zero;
        try
        {
            var right = AllocateLsaUnicodeString(rightName, out nameBuffer);
            return LsaAddAccountRights(policy, sid, ref right, 1);
        }
        finally
        {
            if (nameBuffer != IntPtr.Zero) Marshal.FreeHGlobal(nameBuffer);
            Marshal.FreeHGlobal(sid);
        }
    }

    private static uint LsaRemoveAccountRight(IntPtr policy, SecurityIdentifier accountSid, string rightName)
    {
        var sid = AllocateSidBuffer(accountSid);
        IntPtr nameBuffer = IntPtr.Zero;
        try
        {
            var right = AllocateLsaUnicodeString(rightName, out nameBuffer);
            return LsaRemoveAccountRights(policy, sid, false, ref right, 1);
        }
        finally
        {
            if (nameBuffer != IntPtr.Zero) Marshal.FreeHGlobal(nameBuffer);
            Marshal.FreeHGlobal(sid);
        }
    }

    private static IntPtr AllocateSidBuffer(SecurityIdentifier sid)
    {
        var bytes = new byte[sid.BinaryLength];
        sid.GetBinaryForm(bytes, 0);
        var buffer = Marshal.AllocHGlobal(bytes.Length);
        try
        {
            Marshal.Copy(bytes, 0, buffer, bytes.Length);
            return buffer;
        }
        catch
        {
            Marshal.FreeHGlobal(buffer);
            throw;
        }
    }

    private static LsaUnicodeString AllocateLsaUnicodeString(string value, out IntPtr buffer)
    {
        var bytes = Encoding.Unicode.GetBytes(value + '\0');
        var length = checked((ushort)(bytes.Length - sizeof(char)));
        buffer = Marshal.AllocHGlobal(bytes.Length);
        try
        {
            Marshal.Copy(bytes, 0, buffer, bytes.Length);
            return new LsaUnicodeString { Length = length, MaximumLength = length, Buffer = buffer };
        }
        catch
        {
            Marshal.FreeHGlobal(buffer);
            buffer = IntPtr.Zero;
            throw;
        }
    }

    private static string ProbeStatusDetail(Exception error, params string[] sensitive) =>
        error switch
        {
            ProbeNtStatusException status => "NTSTATUS 0x" + status.Status.ToString("X8"),
            LauncherException { NativeStatus: uint status } => "NTSTATUS 0x" + status.ToString("X8"),
            _ => FormatProbeException(error, sensitive)
        };

    private static (SafeWindowStationHandle Station, SafeDesktopHandle Desktop)?
        CreateImpersonatedProbeStationAndDesktop(string stationName, string desktopName,
            SecurityIdentifier logonSid, SafeAccessTokenHandle creatorToken,
            SafeAccessTokenHandle childToken, List<string> lines, params string[] sensitive)
    {
        SafeWindowStationHandle? station = null;
        SafeDesktopHandle? desktop = null;
        if (!ImpersonateLoggedOnUser(creatorToken))
        {
            var error = ProbeWin32Failure("ImpersonateLoggedOnUser", Marshal.GetLastWin32Error(),
                "ImpersonateLoggedOnUser failed.");
            lines.Add("I2: " + FormatProbeException(error, sensitive));
            lines.Add("I2: SKIP");
            return null;
        }

        try
        {
            try
            {
                station = CreateStation(stationName, logonSid);
                var creatorId = ReadTokenValue<TokenStatistics>(creatorToken, 10,
                    "TokenStatistics").AuthenticationId;
                var childId = ReadTokenValue<TokenStatistics>(childToken, 10,
                    "TokenStatistics").AuthenticationId;
                lines.Add("I2 creator LUID == child LUID: " +
                    creatorId.Equals(childId).ToString().ToLowerInvariant());
                desktop = CreateDesktopOnStation(station, desktopName, logonSid);
            }
            finally
            {
                if (!RevertToSelf())
                {
                    var error = ProbeWin32Failure("RevertToSelf", Marshal.GetLastWin32Error(),
                        "RevertToSelf failed.");
                    var details = FormatProbeException(error, sensitive);
                    lines.Add("I2: " + details);
                    Console.WriteLine("I2: " + details);
                    Console.Out.Flush();
                    var cleanupError = DisposeOwned(error, desktop);
                    cleanupError = DisposeOwned(cleanupError, station);
                    throw new ProbeAbortException(FormatProbeException(cleanupError ?? error, sensitive));
                }
            }
        }
        catch (ProbeAbortException)
        {
            throw;
        }
        catch (Exception error)
        {
            var cleanupError = DisposeOwned(error, desktop);
            cleanupError = DisposeOwned(cleanupError ?? error, station);
            lines.Add("I2: " + FormatProbeException(cleanupError ?? error, sensitive));
            lines.Add("I2: SKIP");
            return null;
        }
        return (station!, desktop!);
    }

    private static bool ReadCreatorAuthenticationIdMatches(SafeAccessTokenHandle childToken)
    {
        if (!OpenThreadToken(GetCurrentThread(), 0x0008, true, out var threadToken))
        {
            var error = Marshal.GetLastWin32Error();
            threadToken?.Dispose();
            throw Failure("OpenThreadToken", error);
        }
        using (threadToken)
        {
            if (threadToken.IsInvalid)
                throw new InvalidOperationException("OpenThreadToken returned an invalid token.");
            var creator = ReadTokenValue<TokenStatistics>(threadToken, 10, "TokenStatistics").AuthenticationId;
            var child = ReadTokenValue<TokenStatistics>(childToken, 10, "TokenStatistics").AuthenticationId;
            return creator.Equals(child);
        }
    }

    private static void LaunchDesktopProbeRowChild(DesktopProbeRow row, SafeAccessTokenHandle token,
        string runtime, string desktopName, List<string> lines, params string[] sensitive)
    {
        if (!row.UserEnvironment)
        {
            LaunchDesktopProbeChild(row.Name, token, runtime, desktopName, lines, sensitive: sensitive);
            return;
        }

        if (!CreateEnvironmentBlock(out var environment, token, false))
        {
            var error = ProbeWin32Failure("CreateEnvironmentBlock", Marshal.GetLastWin32Error(),
                "CreateEnvironmentBlock failed.");
            lines.Add("E environment block: false; " + FormatProbeException(error, sensitive));
            lines.Add("E: SKIP environment block unavailable");
            return;
        }
        lines.Add("E environment block: true");
        if (environment == IntPtr.Zero)
            throw new InvalidOperationException("CreateEnvironmentBlock returned no block.");

        Exception? launchError = null;
        try
        {
            LaunchDesktopProbeChild(row.Name, token, runtime, desktopName, lines,
                creationFlags: 0x08000404, environment: environment, sensitive: sensitive);
        }
        catch (Exception error) { launchError = error; }
        finally
        {
            if (!DestroyEnvironmentBlock(environment))
            {
                var error = Failure("DestroyEnvironmentBlock", Marshal.GetLastWin32Error());
                lines.Add("cleanup failed: E environment block: " + FormatProbeException(error, sensitive));
                launchError = CombineFailure(launchError, error);
            }
        }
        if (launchError is not null)
            System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(launchError).Throw();
    }

    private static void RunLoadedProfileDesktopProbeRow(DesktopProbeRow row, SafeAccessTokenHandle token,
        string runtime, string user, List<string> lines, params string[] sensitive)
    {
        IntPtr profile = IntPtr.Zero;
        try
        {
            var info = new ProfileInfo
            {
                Size = Marshal.SizeOf<ProfileInfo>(),
                Flags = 1,
                UserName = user
            };
            try
            {
                using var privilege = new PrivilegeScope("Load validation user profile",
                    "SeRestorePrivilege", "SeBackupPrivilege");
                if (LoadUserProfile(token, ref info))
                {
                    profile = info.Profile;
                    if (profile == IntPtr.Zero)
                        lines.Add("L profile loaded: false; " + FormatProbeException(
                            new InvalidOperationException("PROFILEINFO returned no profile handle."), sensitive));
                    else
                        lines.Add("L profile loaded: true");
                }
                else
                {
                    var code = Marshal.GetLastWin32Error();
                    lines.Add("L profile loaded: false; " + FormatProbeException(
                        Failure("LoadUserProfileW", code), sensitive));
                }
            }
            catch (Exception error)
            {
                lines.Add("L profile loaded: false; " + FormatProbeException(error, sensitive));
            }
            RunDesktopProbeRow(row, token, runtime, GetLogonSid(token), ReadTokenUserSid(token),
                lines, sensitive);
        }
        finally
        {
            if (profile == IntPtr.Zero)
            {
                lines.Add("L profile unloaded: true (no profile handle)");
            }
            else
            {
                try
                {
                    using var privilege = new PrivilegeScope("Unload validation user profile",
                        "SeRestorePrivilege", "SeBackupPrivilege");
                    if (UnloadUserProfile(token, profile))
                        lines.Add("L profile unloaded: true");
                    else
                    {
                        var code = Marshal.GetLastWin32Error();
                        lines.Add("L profile unloaded: false; " + FormatProbeException(
                            Failure("UnloadUserProfile", code), sensitive));
                    }
                }
                catch (Exception error)
                {
                    lines.Add("L profile unloaded: false; " + FormatProbeException(error, sensitive));
                }
            }
        }
    }

    private static void LaunchDesktopProbeChild(string row, SafeAccessTokenHandle token, string runtime,
        string desktopName, List<string> lines, uint creationFlags = 0x08000004,
        IntPtr environment = default, string? imagePath = null, string? commandLineText = null,
        params string[] sensitive)
    {
        var command = PublicationAccessChecks.ValidationCommand(runtime, "--publication-app-desktop-noop");
        var commandLine = new StringBuilder(commandLineText ?? command.CommandLine);
        var application = imagePath ?? command.Executable;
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
                if (!CreateProcessAsUser(token, application, commandLine, IntPtr.Zero,
                    IntPtr.Zero, false, creationFlags, environment, runtime, ref startup, out info))
                    createError = Marshal.GetLastWin32Error();
                else
                {
                    process = new SafeProcessHandle(info.Process, true);
                    thread = new SafeWaitHandle(info.Thread, true);
                }
            }
            if (process is null && thread is null)
            {
                var error = ProbeWin32Failure("CreateProcessAsUserW", createError,
                    "CreateProcessAsUserW failed.");
                lines.Add(row + ": " + FormatProbeException(error, sensitive));
                return;
            }
            if (process is null || thread is null)
                throw new InvalidOperationException("CreateProcessAsUserW returned incomplete process handles.");
            if (row is "a" or "P" or "S5" or "X1" or "S4S" or "WD" or "R1" or "F" or "F0" or "F1" or "F4" or "N" or "ULIM" or "UFULL" or "PWAU" or "PWAN")
                AppendChildJobFacts(row, process, lines);
            if (row is "a" or "P" or "S5" or "X1" or "S4S" or "WD" or "R1" or "F" or "F0" or "F1" or "F4" or "N" or "ULIM" or "UFULL" or "PWAU" or "PWAN")
                AppendChildTokenFacts(row, process, info.ProcessId, lines, sensitive);
            if (ResumeThread(thread) == uint.MaxValue)
                throw Failure("ResumeThread", Marshal.GetLastWin32Error());
            var wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 60000);
            if (wait == 0x102)
            {
                if (!PublicationAccessChecks.TerminateProcess(process.DangerousGetHandle(), 1))
                    throw Failure("TerminateProcess(timed out app child)", Marshal.GetLastWin32Error());
                if (PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), uint.MaxValue) != 0)
                    throw Failure("WaitForSingleObject(terminated app child)", Marshal.GetLastWin32Error());
                lines.Add(row + ": CreateProcessAsUserW ok; child exit code TIMEOUT");
                return;
            }
            if (wait != 0)
                throw Failure("WaitForSingleObject(app child)", Marshal.GetLastWin32Error());
            if (!PublicationAccessChecks.GetExitCodeProcess(process.DangerousGetHandle(), out var exitCode))
                throw Failure("GetExitCodeProcess(app child)", Marshal.GetLastWin32Error());
            lines.Add(row + ": CreateProcessAsUserW ok; child exit code 0x" + exitCode.ToString("X8"));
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

    private static void AppendLauncherJobFacts(List<string> lines)
    {
        if (!IsProcessInJob(GetCurrentProcess(), IntPtr.Zero, out var inJob))
        {
            lines.Add("J launcher IsProcessInJob: Win32 0x" + Marshal.GetLastWin32Error().ToString("X8"));
            return;
        }
        lines.Add("J launcher in job: " + inJob.ToString().ToLowerInvariant());
        if (!inJob)
        {
            lines.Add("J launcher UI restrictions: none");
            return;
        }
        uint restrictions = 0;
        if (QueryInformationJobObject(IntPtr.Zero, 4, ref restrictions, sizeof(uint), IntPtr.Zero))
            lines.Add("J launcher UI restrictions: 0x" + restrictions.ToString("X8"));
        else
            lines.Add("J launcher QueryInformationJobObject: Win32 0x" +
                Marshal.GetLastWin32Error().ToString("X8"));
    }

    private static void AppendChildJobFacts(string row, SafeProcessHandle process, List<string> lines)
    {
        if (IsProcessInJob(process.DangerousGetHandle(), IntPtr.Zero, out var inJob))
            lines.Add("J " + row + " child in job: " + inJob.ToString().ToLowerInvariant());
        else
            lines.Add("J " + row + " IsProcessInJob: Win32 0x" + Marshal.GetLastWin32Error().ToString("X8"));
        uint syscallDisable = 0;
        if (GetProcessMitigationPolicy(process.DangerousGetHandle(), 2, ref syscallDisable,
            new UIntPtr(sizeof(uint))))
            lines.Add("J " + row + " child win32k syscall disable: 0x" + syscallDisable.ToString("X8"));
        else
            lines.Add("J " + row + " GetProcessMitigationPolicy: Win32 0x" +
                Marshal.GetLastWin32Error().ToString("X8"));
    }

    private static void LaunchDesktopProbeChildWithLoaderSnaps(string row, SafeAccessTokenHandle token,
        string runtime, string desktopName, List<string> lines, uint creationFlags, params string[] sensitive)
    {
        var command = PublicationAccessChecks.ValidationCommand(runtime, "--publication-app-desktop-noop");
        var commandLine = new StringBuilder(command.CommandLine);
        var desktopPath = Marshal.StringToHGlobalUni(desktopName);
        SafeProcessHandle? process = null;
        SafeWaitHandle? thread = null;
        IntPtr debugEvent = IntPtr.Zero;
        ProbeDebugSession? session = null;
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
                    IntPtr.Zero, false, creationFlags, IntPtr.Zero, runtime, ref startup, out info))
                    createError = Marshal.GetLastWin32Error();
                else
                {
                    process = new SafeProcessHandle(info.Process, true);
                    thread = new SafeWaitHandle(info.Thread, true);
                }
            }
            if (process is null && thread is null)
            {
                var error = ProbeWin32Failure("CreateProcessAsUserW", createError,
                    "CreateProcessAsUserW failed.");
                lines.Add(row + ": " + FormatProbeException(error, sensitive));
                return;
            }
            if (process is null || thread is null)
                throw new InvalidOperationException("CreateProcessAsUserW returned incomplete process handles.");
            debugEvent = Marshal.AllocHGlobal(176);
            Marshal.Copy(new byte[176], 0, debugEvent, 176);
            session = new ProbeDebugSession(row, sensitive, row is "LSc" or "LScP", false);
            session.MainProcessId = info.ProcessId;
            EnableLoaderSnaps(row, process, lines);
            if (ResumeThread(thread) == uint.MaxValue)
                throw Failure("ResumeThread", Marshal.GetLastWin32Error());
            var timedOut = !WaitForProbeDebugExit(debugEvent, session, 60000);
            if (timedOut)
            {
                TerminateLiveProbeDebuggees(session, 1);
                if (PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0) == 0x102 &&
                    !PublicationAccessChecks.TerminateProcess(process.DangerousGetHandle(), 1) &&
                    PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0) != 0)
                    throw Failure("TerminateProcess(timed out app child)", Marshal.GetLastWin32Error());
                if (!WaitForProbeDebugExit(debugEvent, session, 10000, true))
                    throw Failure("WaitForProbeDebugExit(drain)", 258);
            }
            AppendProbeDebugOutput(session, lines);
            lines.Add(row + ": CreateProcessAsUserW ok; child exit code " +
                (timedOut ? "TIMEOUT" : session.MainExitCode.HasValue
                    ? "0x" + session.MainExitCode.Value.ToString("X8") : "none"));
        }
        finally
        {
            if (process is not null)
            {
                try
                {
                    if (session is not null && !session.AllExited)
                    {
                        TerminateLiveProbeDebuggees(session, 1);
                        if (PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0) == 0x102 &&
                            !PublicationAccessChecks.TerminateProcess(process.DangerousGetHandle(), 1) &&
                            PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0) != 0)
                            throw Failure("TerminateProcess(app child cleanup)", Marshal.GetLastWin32Error());
                        if (debugEvent != IntPtr.Zero && !WaitForProbeDebugExit(debugEvent, session, 10000, true))
                            throw Failure("WaitForProbeDebugExit(cleanup)", 258);
                    }
                    var wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 10000);
                    if (wait == 0x102)
                        throw Failure("WaitForSingleObject(app child cleanup)", 258);
                    if (wait != 0)
                        throw Failure("WaitForSingleObject(app child cleanup)", Marshal.GetLastWin32Error());
                    if (session is not null && !session.AllExited)
                        throw Failure("WaitForProbeDebugExit(cleanup)", 258);
                }
                catch (Exception error) { cleanupError = CombineFailure(cleanupError, error); }
            }
            cleanupError = DisposeOwned(cleanupError, thread);
            cleanupError = DisposeOwned(cleanupError, process);
            if (debugEvent != IntPtr.Zero) Marshal.FreeHGlobal(debugEvent);
            Marshal.FreeHGlobal(desktopPath);
            if (cleanupError is not null)
                System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(cleanupError).Throw();
        }
    }

    private static void EnableLoaderSnaps(string row, SafeProcessHandle process, List<string> lines)
    {
        var readback = EnableLoaderSnaps(process.DangerousGetHandle());
        lines.Add(row + " PEB NtGlobalFlag readback: 0x" + readback.ToString("X8"));
    }

    private static uint EnableLoaderSnaps(IntPtr process)
    {
        var information = Marshal.AllocHGlobal(48);
        try
        {
            var status = NtQueryInformationProcess(process, 0, information, 48, out _);
            if (status != 0)
                throw new ProbeNtStatusException("NtQueryInformationProcess(ProcessBasicInformation)", status);
            var peb = Marshal.ReadIntPtr(information, 8);
            if (peb == IntPtr.Zero)
                throw new InvalidOperationException("NtQueryInformationProcess returned no PEB address.");
            var address = IntPtr.Add(peb, 0xBC);
            var flags = BitConverter.ToUInt32(ReadProbeMemory(process, address, sizeof(uint),
                "ReadProcessMemory(PEB NtGlobalFlag)"), 0) | 0x2u;
            WriteProbeMemory(process, address, BitConverter.GetBytes(flags), "WriteProcessMemory(PEB NtGlobalFlag)");
            return BitConverter.ToUInt32(ReadProbeMemory(process, address, sizeof(uint),
                "ReadProcessMemory(PEB NtGlobalFlag readback)"), 0);
        }
        finally { Marshal.FreeHGlobal(information); }
    }

    private static byte[] ReadProbeMemory(IntPtr process, IntPtr address, int length, string call)
    {
        var buffer = new byte[length];
        if (!ReadProcessMemory(process, address, buffer, new UIntPtr((uint)length), out var read))
            throw Failure(call, Marshal.GetLastWin32Error());
        if (read.ToUInt64() != (ulong)length) throw Failure(call, 299);
        return buffer;
    }

    private static void WriteProbeMemory(IntPtr process, IntPtr address, byte[] bytes, string call)
    {
        if (!WriteProcessMemory(process, address, bytes, new UIntPtr((uint)bytes.Length), out var written))
            throw Failure(call, Marshal.GetLastWin32Error());
        if (written.ToUInt64() != (ulong)bytes.Length) throw Failure(call, 299);
    }

    private static bool WaitForProbeDebugExit(IntPtr debugEvent, ProbeDebugSession session,
        int timeoutMilliseconds, bool terminateLive = false)
    {
        var elapsed = Stopwatch.StartNew();
        while (!session.AllExited && elapsed.ElapsedMilliseconds < timeoutMilliseconds)
        {
            var remaining = timeoutMilliseconds - (int)elapsed.ElapsedMilliseconds;
            if (!WaitForDebugEvent(debugEvent, (uint)Math.Min(1000, remaining)))
            {
                var error = Marshal.GetLastWin32Error();
                if (error == 121) continue;
                throw Failure("WaitForDebugEvent", error);
            }
            ProcessProbeDebugEvent(debugEvent, session);
            if (terminateLive) TerminateLiveProbeDebuggees(session, 1);
        }
        return session.AllExited;
    }

    private static void ProcessProbeDebugEvent(IntPtr debugEvent, ProbeDebugSession session)
    {
        var eventType = unchecked((uint)Marshal.ReadInt32(debugEvent, 0));
        var processId = unchecked((uint)Marshal.ReadInt32(debugEvent, 4));
        var threadId = unchecked((uint)Marshal.ReadInt32(debugEvent, 8));
        var continueStatus = 0x00010002u;
        var fileHandle = IntPtr.Zero;
        var debuggee = session.Find(processId);
        Exception? failure = null;
        try
        {
            switch (eventType)
            {
                case 1:
                {
                    var code = unchecked((uint)Marshal.ReadInt32(debugEvent, 16));
                    var firstChance = Marshal.ReadInt32(debugEvent, 168) != 0 ? 1 : 0;
                    if (debuggee is not null && code is not 0x80000003u and not 0x4000001Fu and
                        not 0x40010006u and not 0x4001000Au)
                        debuggee.Capture.AddException(code, firstChance);
                    if (code != 0x80000003u && code != 0x4000001Fu)
                        continueStatus = 0x80010001u;
                    break;
                }
                case 3:
                {
                    fileHandle = Marshal.ReadIntPtr(debugEvent, 16);
                    var processHandle = Marshal.ReadIntPtr(debugEvent, 24);
                    var imageName = "unknown";
                    if (fileHandle != IntPtr.Zero)
                    {
                        try { imageName = Path.GetFileName(ReadProbeDebugFileName(fileHandle)); }
                        catch (Exception error) { failure = error; }
                    }
                    imageName = MaskProbeText(imageName, session.Sensitive);
                    debuggee = session.Add(processId, imageName, processHandle);
                    if (failure is not null)
                    {
                        debuggee.Capture.AddHostException(FormatProbeException(failure, session.Sensitive));
                        failure = null;
                    }
                    if (session.EnableDescendantLoaderSnaps && processId != session.MainProcessId)
                    {
                        try
                        {
                            var readback = EnableLoaderSnaps(processHandle);
                            session.Lines.Add(session.Row + " PEB NtGlobalFlag readback " + imageName +
                                ": 0x" + readback.ToString("X8"));
                        }
                        catch (Exception error)
                        {
                            debuggee.Capture.AddHostException(FormatProbeException(error, session.Sensitive));
                        }
                    }
                    break;
                }
                case 6:
                    fileHandle = Marshal.ReadIntPtr(debugEvent, 16);
                    if (fileHandle != IntPtr.Zero)
                    {
                        if (debuggee is not null) debuggee.Capture.DllLoadCount++;
                        if (session.CaptureDllLoads)
                            session.AddDllName(MaskProbeText(ReadProbeDebugFileName(fileHandle), session.Sensitive));
                    }
                    break;
                case 8:
                    if (debuggee is not null) CaptureProbeDebugString(debuggee, debugEvent, session);
                    break;
                case 5:
                {
                    var exitCode = unchecked((uint)Marshal.ReadInt32(debugEvent, 16));
                    debuggee ??= session.Add(processId, "unknown", IntPtr.Zero);
                    debuggee.ExitCode = exitCode;
                    debuggee.Exited = true;
                    if (processId == session.MainProcessId) session.MainExitCode = exitCode;
                    break;
                }
            }
        }
        catch (Exception error)
        {
            debuggee ??= session.Find(processId);
            if (debuggee is not null)
                debuggee.Capture.AddHostException(FormatProbeException(error, session.Sensitive));
            else
                failure = error;
        }
        if (fileHandle != IntPtr.Zero && !CloseHandleNative(fileHandle))
            failure = CombineFailure(failure, Failure("CloseHandle(debug event file)", Marshal.GetLastWin32Error()));
        if (!ContinueDebugEvent(processId, threadId, continueStatus))
            failure = CombineFailure(failure, Failure("ContinueDebugEvent", Marshal.GetLastWin32Error()));
        if (failure is not null)
            System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
    }

    private static void CaptureProbeDebugString(ProbeDebuggee debuggee, IntPtr debugEvent,
        ProbeDebugSession session)
    {
        debuggee.Capture.DebugStringCount++;
        var address = Marshal.ReadIntPtr(debugEvent, 16);
        var isUnicode = unchecked((ushort)Marshal.ReadInt16(debugEvent, 24)) != 0;
        var characterCount = unchecked((ushort)Marshal.ReadInt16(debugEvent, 26));
        if (characterCount == 0) return;
        var bytes = ReadProbeMemory(debuggee.ProcessHandle, address,
            checked(characterCount * (isUnicode ? 2 : 1)),
            "ReadProcessMemory(OUTPUT_DEBUG_STRING)");
        var value = (isUnicode ? Encoding.Unicode : Encoding.Default).GetString(bytes)
            .Trim('\0').TrimEnd('\r', '\n');
        foreach (var rawLine in value.Split('\n'))
        {
            var line = rawLine.TrimEnd('\r', '\0');
            if (line.Length == 0) continue;
            line = System.Text.RegularExpressions.Regex.Replace(line, @"^[0-9A-Fa-f]+:[0-9A-Fa-f]+ @ \d+ - ", "");
            if (line.Length > 300) line = line[..300];
            debuggee.Capture.AddLoaderLine(MaskProbeText(line, session.Sensitive), session.RemoteStarted);
        }
    }

    private static string ReadProbeDebugFileName(IntPtr fileHandle)
    {
        var capacity = 512;
        while (capacity <= 32768)
        {
            var path = new StringBuilder(capacity);
            var length = GetFinalPathNameByHandleW(fileHandle, path, (uint)capacity, 0);
            if (length == 0) throw Failure("GetFinalPathNameByHandleW", Marshal.GetLastWin32Error());
            if (length < capacity) return Path.GetFileName(path.ToString());
            capacity = checked((int)length + 1);
        }
        throw Failure("GetFinalPathNameByHandleW", 122);
    }

    private static void TerminateLiveProbeDebuggees(ProbeDebugSession session, uint exitCode)
    {
        foreach (var debuggee in session.Processes.Where(item => !item.Exited &&
            item.ProcessHandle != IntPtr.Zero))
        {
            var wait = PublicationAccessChecks.WaitForSingleObject(debuggee.ProcessHandle, 0);
            if (wait == 0) continue;
            if (wait != 0x102)
            {
                debuggee.Capture.AddHostException(FormatProbeException(
                    Failure("WaitForSingleObject(debuggee)", Marshal.GetLastWin32Error()), session.Sensitive));
                continue;
            }
            if (!PublicationAccessChecks.TerminateProcess(debuggee.ProcessHandle, exitCode) &&
                PublicationAccessChecks.WaitForSingleObject(debuggee.ProcessHandle, 0) != 0)
                debuggee.Capture.AddHostException(FormatProbeException(
                    Failure("TerminateProcess(debuggee)", Marshal.GetLastWin32Error()), session.Sensitive));
        }
    }

    private static void AppendProbeDebugOutput(ProbeDebugSession session, List<string> lines)
    {
        lines.AddRange(session.Lines.Select(line => MaskProbeText(line, session.Sensitive)));
        foreach (var debuggee in session.Processes)
        {
            foreach (var loaderLine in debuggee.Capture.LoaderLines)
                lines.Add(MaskProbeText(session.Row is "LSg" or "S5g"
                    ? session.Row + " ldr: " + loaderLine
                    : session.Row + " ldr " + debuggee.ImageName + ": " + loaderLine, session.Sensitive));
            foreach (var exceptionLine in debuggee.Capture.ExceptionLines)
                lines.Add(MaskProbeText(session.Row is "LSg" or "S5g"
                    ? session.Row + " exception: " + exceptionLine
                    : session.Row + " exception " + debuggee.ImageName + ": " + exceptionLine, session.Sensitive));
            foreach (var exceptionLine in debuggee.Capture.HostExceptionLines)
                lines.Add(MaskProbeText(session.Row is "LSg" or "S5g"
                    ? session.Row + " exception: " + exceptionLine
                    : session.Row + " exception " + debuggee.ImageName + ": " + exceptionLine, session.Sensitive));
        }
        if (session.Row is "LSg" or "S5g")
        {
            lines.Add(MaskProbeText(session.Row + " debug strings: " + session.DebugStringCount.ToString(
                System.Globalization.CultureInfo.InvariantCulture) + "; ldr lines kept: " +
                session.LoaderLineCount.ToString(System.Globalization.CultureInfo.InvariantCulture) +
                "; dll loads: " + session.DllLoadCount.ToString(System.Globalization.CultureInfo.InvariantCulture),
                session.Sensitive));
            lines.Add(MaskProbeText(session.Row + " last dlls: " + string.Join(", ", session.DllNames),
                session.Sensitive));
        }
        else
        {
            lines.Add(MaskProbeText(session.Row + " processes: " + string.Join(", ",
                session.Processes.Select(item => item.ImageName)), session.Sensitive));
            lines.Add(MaskProbeText(session.Row + " last dlls: " + string.Join(", ", session.DllNames),
                session.Sensitive));
        }
    }

    private sealed class ProbeLoaderCapture(bool remoteProbe)
    {
        private readonly List<(long Order, string Text)> warnings = new();
        private readonly Queue<(long Order, string Text)> initLines = new();
        private readonly List<(long Order, string Text)> statusLines = new();
        private readonly List<(long Order, string Text)> remoteLines = new();
        private long order;
        private int warningCount;
        private int statusCount;

        internal int DebugStringCount { get; set; }
        internal int DllLoadCount { get; set; }
        internal uint ExitCode { get; set; }
        internal bool Exited { get; set; }
        internal List<string> ExceptionLines { get; } = new();
        internal List<string> HostExceptionLines { get; } = new();
        internal string[] LoaderLines => warnings.Concat(initLines).Concat(statusLines).Concat(remoteLines)
            .GroupBy(item => item.Order).Select(group => group.First()).OrderBy(item => item.Order)
            .Select(item => item.Text).ToArray();

        internal void AddLoaderLine(string line, bool remoteCapture)
        {
            var current = ++order;
            if (warningCount < 40 && (line.Contains("ERROR", StringComparison.OrdinalIgnoreCase) ||
                line.Contains("WARNING", StringComparison.OrdinalIgnoreCase)))
            {
                warningCount++;
                warnings.Add((current, line));
            }
            var callingInit = line.Contains("Calling init routine", StringComparison.OrdinalIgnoreCase);
            var status = System.Text.RegularExpressions.Regex.Match(line,
                @"RETURN:\s*Status\s+0x([0-9A-Fa-f]{8})", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
            var nonzeroStatus = status.Success && !string.Equals(status.Groups[1].Value, "00000000",
                StringComparison.OrdinalIgnoreCase);
            if (remoteProbe)
            {
                if (remoteCapture && remoteLines.Count < 40 &&
                    (callingInit || line.Contains("RETURN: Status", StringComparison.OrdinalIgnoreCase)))
                    remoteLines.Add((current, line));
                return;
            }
            if (callingInit)
            {
                initLines.Enqueue((current, line));
                while (initLines.Count > 12) initLines.Dequeue();
            }
            if (nonzeroStatus && statusCount < 20)
            {
                statusCount++;
                statusLines.Add((current, line));
            }
        }

        internal void AddException(uint code, int firstChance)
        {
            if (ExceptionLines.Count < 10)
                ExceptionLines.Add("0x" + code.ToString("X8") +
                    " first-chance " + firstChance.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }

        internal void AddHostException(string detail)
        {
            if (HostExceptionLines.Count < 20) HostExceptionLines.Add(detail);
        }
    }

    private sealed class ProbeDebuggee(uint processId, string imageName, IntPtr processHandle,
        ProbeLoaderCapture capture)
    {
        internal uint ProcessId { get; } = processId;
        internal string ImageName { get; } = imageName;
        internal IntPtr ProcessHandle { get; } = processHandle;
        internal ProbeLoaderCapture Capture { get; } = capture;
        internal bool Exited { get; set; }
        internal uint ExitCode { get; set; }
    }

    private sealed class ProbeDebugSession(string row, string[] sensitive, bool enableDescendantLoaderSnaps,
        bool remoteLoaderCapture)
    {
        private readonly Dictionary<uint, ProbeDebuggee> debuggeesById = new();
        private readonly List<ProbeDebuggee> debuggees = new();
        private readonly Queue<string> dllNames = new();

        internal string Row { get; } = row;
        internal string[] Sensitive { get; } = sensitive;
        internal bool EnableDescendantLoaderSnaps { get; } = enableDescendantLoaderSnaps;
        internal bool RemoteLoaderCapture { get; } = remoteLoaderCapture;
        internal uint MainProcessId { get; set; }
        internal uint? MainExitCode { get; set; }
        internal bool RemoteStarted { get; set; }
        internal List<string> Lines { get; } = new();
        internal IReadOnlyList<ProbeDebuggee> Processes => debuggees;
        internal string[] DllNames => dllNames.ToArray();
        internal int DebugStringCount => debuggees.Sum(item => item.Capture.DebugStringCount);
        internal int DllLoadCount => debuggees.Sum(item => item.Capture.DllLoadCount);
        internal int LoaderLineCount => debuggees.Sum(item => item.Capture.LoaderLines.Length);
        internal bool CaptureDllLoads => !RemoteLoaderCapture || RemoteStarted;
        internal bool AllExited => debuggees.Count > 0 && debuggees.All(item => item.Exited);

        internal ProbeDebuggee? Find(uint processId) => debuggeesById.GetValueOrDefault(processId);

        internal ProbeDebuggee Add(uint processId, string imageName, IntPtr processHandle)
        {
            if (debuggeesById.TryGetValue(processId, out var existing)) return existing;
            var capture = new ProbeLoaderCapture(RemoteLoaderCapture);
            var debuggee = new ProbeDebuggee(processId, imageName, processHandle, capture);
            debuggeesById.Add(processId, debuggee);
            debuggees.Add(debuggee);
            return debuggee;
        }

        internal void AddDllName(string name)
        {
            dllNames.Enqueue(name);
            while (dllNames.Count > 15) dllNames.Dequeue();
        }
    }

    private static void LaunchDesktopProbeChildWithRemoteUser32Probe(string row, SafeAccessTokenHandle token,
        string runtime, string desktopName, string imagePath, string commandLineText, List<string> lines,
        uint creationFlags, params string[] sensitive)
    {
        var commandLine = new StringBuilder(commandLineText);
        var desktopPath = Marshal.StringToHGlobalUni(desktopName);
        SafeProcessHandle? process = null;
        SafeWaitHandle? thread = null;
        IntPtr debugEvent = IntPtr.Zero;
        IntPtr remoteBuffer = IntPtr.Zero;
        ProbeDebugSession? session = null;
        Exception? rowError = null;
        Exception? cleanupError = null;
        uint? gdiResult = null;
        uint? user32Result = null;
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
                if (!CreateProcessAsUser(token, imagePath, commandLine, IntPtr.Zero,
                    IntPtr.Zero, false, creationFlags, IntPtr.Zero, runtime, ref startup, out info))
                    createError = Marshal.GetLastWin32Error();
                else
                {
                    process = new SafeProcessHandle(info.Process, true);
                    thread = new SafeWaitHandle(info.Thread, true);
                }
            }
            if (process is null && thread is null)
                throw ProbeWin32Failure("CreateProcessAsUserW", createError, "CreateProcessAsUserW failed.");
            if (process is null || thread is null)
                throw new InvalidOperationException("CreateProcessAsUserW returned incomplete process handles.");
            debugEvent = Marshal.AllocHGlobal(176);
            Marshal.Copy(new byte[176], 0, debugEvent, 176);
            session = new ProbeDebugSession(row, sensitive, false, true);
            session.MainProcessId = info.ProcessId;
            EnableLoaderSnaps(row, process, lines);
            if (ResumeThread(thread) == uint.MaxValue)
                throw Failure("ResumeThread", Marshal.GetLastWin32Error());
            var totalTimer = Stopwatch.StartNew();
            var initialBreakpoint = WaitForProbeInitialBreakpoint(debugEvent, session, totalTimer);
            var continueProbe = initialBreakpoint;
            if (!initialBreakpoint && session.MainExitCode.HasValue)
                lines.Add(row + ": child exited early 0x" + session.MainExitCode.Value.ToString("X8"));
            if (!initialBreakpoint && !session.MainExitCode.HasValue)
            {
                lines.Add(row + " initial breakpoint: TIMEOUT");
                continueProbe = false;
            }
            if (continueProbe)
            {
                var settleTimer = Stopwatch.StartNew();
                while (settleTimer.ElapsedMilliseconds < 1500 && !session.MainExitCode.HasValue &&
                    totalTimer.ElapsedMilliseconds < 60000)
                    PumpProbeDebugEvent(debugEvent, session,
                        (uint)Math.Min(1000, Math.Min(1500 - settleTimer.ElapsedMilliseconds,
                            60000 - totalTimer.ElapsedMilliseconds)));
                if (session.MainExitCode.HasValue)
                {
                    lines.Add(row + ": child exited early 0x" + session.MainExitCode.Value.ToString("X8"));
                    continueProbe = false;
                }
                if (totalTimer.ElapsedMilliseconds >= 60000)
                {
                    lines.Add(row + " settle: TIMEOUT");
                    continueProbe = false;
                }
            }
            if (continueProbe)
            {
                remoteBuffer = VirtualAllocEx(process.DangerousGetHandle(), IntPtr.Zero,
                    new UIntPtr(4096), 0x3000, 0x04);
                if (remoteBuffer == IntPtr.Zero)
                    throw Failure("VirtualAllocEx(remote library path)", Marshal.GetLastWin32Error());
                var kernel32 = GetModuleHandleW("kernel32.dll");
                if (kernel32 == IntPtr.Zero)
                    throw Failure("GetModuleHandleW(kernel32.dll)", Marshal.GetLastWin32Error());
                var loadLibrary = GetProcAddress(kernel32, "LoadLibraryW");
                if (loadLibrary == IntPtr.Zero)
                    throw Failure("GetProcAddress(LoadLibraryW)", Marshal.GetLastWin32Error());
                var gdiStep = RunRemoteLoadStep(row, "gdi32", Path.Combine(Environment.SystemDirectory,
                    "gdi32.dll"), loadLibrary, process, remoteBuffer, debugEvent, session, totalTimer, lines);
                if (gdiStep.ExitCode.HasValue) gdiResult = gdiStep.ExitCode;
                if (!gdiStep.Continue) continueProbe = false;
                if (continueProbe)
                {
                    var user32Step = RunRemoteLoadStep(row, "user32", Path.Combine(Environment.SystemDirectory,
                        "user32.dll"), loadLibrary, process, remoteBuffer, debugEvent, session, totalTimer,
                        lines);
                    if (user32Step.ExitCode.HasValue) user32Result = user32Step.ExitCode;
                    if (!user32Step.Continue) continueProbe = false;
                }
                if (continueProbe && user32Result.HasValue && user32Result.Value != 0)
                {
                    var user32 = GetModuleHandleW("user32.dll");
                    if (user32 == IntPtr.Zero)
                    {
                        var error = Failure("GetModuleHandleW(user32.dll)", Marshal.GetLastWin32Error());
                        lines.Add(row + " station: Win32 0x" + unchecked((uint)error.Code).ToString("X8"));
                        lines.Add(row + " desktop: Win32 0x" + unchecked((uint)error.Code).ToString("X8"));
                    }
                    else
                    {
                        var getStation = GetProcAddress(user32, "GetProcessWindowStation");
                        var getDesktop = GetProcAddress(user32, "GetThreadDesktop");
                        if (getStation == IntPtr.Zero || getDesktop == IntPtr.Zero)
                        {
                            var error = Marshal.GetLastWin32Error();
                            if (getStation == IntPtr.Zero) lines.Add(row + " station: Win32 0x" +
                                unchecked((uint)error).ToString("X8"));
                            if (getDesktop == IntPtr.Zero) lines.Add(row + " desktop: Win32 0x" +
                                unchecked((uint)error).ToString("X8"));
                        }
                        else
                        {
                            var stationResult = RunRemoteObjectStep(row, "station", getStation, IntPtr.Zero,
                                process, debugEvent, session, totalTimer, lines);
                            if (stationResult.Continue)
                                RunRemoteObjectStep(row, "desktop", getDesktop, new IntPtr((long)info.ThreadId),
                                    process, debugEvent, session, totalTimer, lines);
                        }
                    }
                }
            }
        }
        catch (Exception error) { rowError = error; }
        finally
        {
            if (process is not null)
            {
                try
                {
                    if (remoteBuffer != IntPtr.Zero &&
                        PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0) == 0x102 &&
                        !VirtualFreeEx(process.DangerousGetHandle(), remoteBuffer, UIntPtr.Zero, 0x8000))
                        throw Failure("VirtualFreeEx(remote library path)", Marshal.GetLastWin32Error());
                }
                catch (Exception error) { cleanupError = CombineFailure(cleanupError, error); }
                try
                {
                    if (PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0) == 0x102 &&
                        !PublicationAccessChecks.TerminateProcess(process.DangerousGetHandle(), 0) &&
                        PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 0) != 0)
                        throw Failure("TerminateProcess(remote USER32 probe child)", Marshal.GetLastWin32Error());
                    if (session is not null && !session.AllExited && debugEvent != IntPtr.Zero &&
                        !WaitForProbeDebugExit(debugEvent, session, 10000, true))
                        throw Failure("WaitForProbeDebugExit(remote USER32 probe cleanup)", 258);
                    var wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 10000);
                    if (wait == 0x102) throw Failure("WaitForSingleObject(remote USER32 probe child)", 258);
                    if (wait != 0) throw Failure("WaitForSingleObject(remote USER32 probe child)",
                        Marshal.GetLastWin32Error());
                }
                catch (Exception error) { cleanupError = CombineFailure(cleanupError, error); }
            }
            if (remoteBuffer != IntPtr.Zero && process is null)
            {
                cleanupError = CombineFailure(cleanupError,
                    new InvalidOperationException("The remote probe allocation has no process handle."));
            }
            cleanupError = DisposeOwned(cleanupError, thread);
            cleanupError = DisposeOwned(cleanupError, process);
            if (debugEvent != IntPtr.Zero) Marshal.FreeHGlobal(debugEvent);
            Marshal.FreeHGlobal(desktopPath);
        }

        if (session is not null)
        {
            AppendRemoteProbeDebugOutput(session, lines);
            lines.Add(MaskProbeText(row + " dll loads after remote: " +
                string.Join(", ", session.DllNames), sensitive));
        }
        else lines.Add(MaskProbeText(row + " dll loads after remote: ", sensitive));
        if (cleanupError is not null)
        {
            lines.Add("cleanup failed: " + row + " " + FormatProbeException(cleanupError, sensitive));
            rowError = CombineFailure(rowError, cleanupError);
        }
        if (rowError is not null)
        {
            lines.Add(row + ": " + FormatProbeException(rowError, sensitive));
            return;
        }
        var exit = session?.MainExitCode;
        lines.Add(row + ": CreateProcessAsUserW ok; gdi32 " +
            (gdiResult.HasValue ? "0x" + gdiResult.Value.ToString("X8") : "none") + "; user32 " +
            (user32Result.HasValue ? "0x" + user32Result.Value.ToString("X8") : "none") + "; exit " +
            (exit.HasValue ? "0x" + exit.Value.ToString("X8") : "none"));
    }

    private static bool WaitForProbeInitialBreakpoint(IntPtr debugEvent, ProbeDebugSession session,
        Stopwatch totalTimer)
    {
        while (!session.MainExitCode.HasValue && totalTimer.ElapsedMilliseconds < 60000)
        {
            if (!WaitForDebugEvent(debugEvent, (uint)Math.Min(1000, 60000 - totalTimer.ElapsedMilliseconds)))
            {
                var error = Marshal.GetLastWin32Error();
                if (error == 121) continue;
                throw Failure("WaitForDebugEvent(initial breakpoint)", error);
            }
            var eventType = unchecked((uint)Marshal.ReadInt32(debugEvent, 0));
            var processId = unchecked((uint)Marshal.ReadInt32(debugEvent, 4));
            var exceptionCode = eventType == 1 ? unchecked((uint)Marshal.ReadInt32(debugEvent, 16)) : 0;
            ProcessProbeDebugEvent(debugEvent, session);
            if (eventType == 1 && processId == session.MainProcessId && exceptionCode == 0x80000003u)
                return true;
        }
        return false;
    }

    private static void PumpProbeDebugEvent(IntPtr debugEvent, ProbeDebugSession session, uint timeout)
    {
        if (!WaitForDebugEvent(debugEvent, timeout))
        {
            var error = Marshal.GetLastWin32Error();
            if (error == 121) return;
            throw Failure("WaitForDebugEvent", error);
        }
        ProcessProbeDebugEvent(debugEvent, session);
    }

    private static (bool Continue, uint? ExitCode) RunRemoteLoadStep(string row, string library,
        string libraryPath, IntPtr loadLibrary, SafeProcessHandle process, IntPtr remoteBuffer,
        IntPtr debugEvent, ProbeDebugSession session, Stopwatch totalTimer, List<string> lines)
    {
        try
        {
            var bytes = Encoding.Unicode.GetBytes(libraryPath + '\0');
            WriteProbeMemory(process.DangerousGetHandle(), remoteBuffer, bytes,
                "WriteProcessMemory(" + library + ".dll path)");
            var result = RunRemoteThread(loadLibrary, remoteBuffer, process, debugEvent, session, totalTimer);
            if (result.ExitCode.HasValue)
            {
                lines.Add(row + " " + library + " LoadLibraryW: 0x" + result.ExitCode.Value.ToString("X8"));
                return (true, result.ExitCode);
            }
            if (result.TimedOut)
            {
                lines.Add(row + " " + library + " LoadLibraryW: TIMEOUT");
                return (false, null);
            }
            if (result.ProcessExited)
            {
                lines.Add(row + ": child exited early 0x" + session.MainExitCode.GetValueOrDefault().ToString("X8"));
                return (false, null);
            }
            throw new InvalidOperationException("The remote " + library + " load returned no result.");
        }
        catch (Exception error)
        {
            var code = error switch
            {
                Win32Exception native => native.NativeErrorCode,
                LauncherException launcher => launcher.Code,
                _ => error.HResult
            };
            lines.Add(row + " " + library + " LoadLibraryW: Win32 0x" + unchecked((uint)code).ToString("X8"));
            return (false, null);
        }
    }

    private static (bool Continue, bool TimedOut, bool ProcessExited) RunRemoteObjectStep(string row, string name,
        IntPtr function, IntPtr parameter, SafeProcessHandle process, IntPtr debugEvent,
        ProbeDebugSession session, Stopwatch totalTimer, List<string> lines)
    {
        try
        {
            var result = RunRemoteThread(function, parameter, process, debugEvent, session, totalTimer);
            if (result.ExitCode.HasValue)
            {
                if (result.ExitCode.Value == 0)
                    lines.Add(row + " " + name + ": 0x0");
                else
                {
                    var objectName = ReadRemoteUserObjectName(process, new IntPtr((long)result.ExitCode.Value));
                    lines.Add(MaskProbeText(row + " " + name + ": " + objectName, session.Sensitive));
                }
                return (true, false, false);
            }
            if (result.TimedOut)
            {
                lines.Add(row + " " + name + ": TIMEOUT");
                return (false, true, false);
            }
            if (result.ProcessExited)
            {
                lines.Add(row + ": child exited early 0x" + session.MainExitCode.GetValueOrDefault().ToString("X8"));
                return (false, false, true);
            }
            throw new InvalidOperationException("The remote " + name + " call returned no result.");
        }
        catch (Exception error)
        {
            var code = error switch
            {
                Win32Exception native => native.NativeErrorCode,
                LauncherException launcher => launcher.Code,
                _ => error.HResult
            };
            lines.Add(row + " " + name + ": Win32 0x" + unchecked((uint)code).ToString("X8"));
            return (true, false, false);
        }
    }

    private static (uint? ExitCode, bool TimedOut, bool ProcessExited) RunRemoteThread(IntPtr function,
        IntPtr parameter, SafeProcessHandle process, IntPtr debugEvent, ProbeDebugSession session,
        Stopwatch totalTimer)
    {
        if (totalTimer.ElapsedMilliseconds >= 60000) return (null, true, false);
        var threadHandle = CreateRemoteThread(process.DangerousGetHandle(), IntPtr.Zero, UIntPtr.Zero,
            function, parameter, 0, out var remoteThreadId);
        using var remoteThread = new SafeWaitHandle(threadHandle, true);
        if (remoteThread.IsInvalid) throw Failure("CreateRemoteThread", Marshal.GetLastWin32Error());
        session.RemoteStarted = true;
        var stepTimer = Stopwatch.StartNew();
        while (stepTimer.ElapsedMilliseconds < 20000 && totalTimer.ElapsedMilliseconds < 60000)
        {
            var timeout = (uint)Math.Min(1000, Math.Min(20000 - stepTimer.ElapsedMilliseconds,
                60000 - totalTimer.ElapsedMilliseconds));
            if (!WaitForDebugEvent(debugEvent, timeout))
            {
                var error = Marshal.GetLastWin32Error();
                if (error == 121) continue;
                throw Failure("WaitForDebugEvent(remote thread)", error);
            }
            var eventType = unchecked((uint)Marshal.ReadInt32(debugEvent, 0));
            var processId = unchecked((uint)Marshal.ReadInt32(debugEvent, 4));
            var threadId = unchecked((uint)Marshal.ReadInt32(debugEvent, 8));
            var eventExitCode = eventType == 4 ? unchecked((uint)Marshal.ReadInt32(debugEvent, 16)) : 0;
            ProcessProbeDebugEvent(debugEvent, session);
            if (eventType == 5 && processId == session.MainProcessId)
                return (null, false, true);
            if (eventType == 4 && processId == session.MainProcessId && threadId == remoteThreadId)
                return (eventExitCode, false, false);
        }
        return (null, true, false);
    }

    private static string ReadRemoteUserObjectName(SafeProcessHandle process, IntPtr remoteObject)
    {
        if (!DuplicateHandle(process.DangerousGetHandle(), remoteObject, GetCurrentProcess(),
            out var duplicate, 0, false, 2))
            throw Failure("DuplicateHandle(remote user object)", Marshal.GetLastWin32Error());
        Exception? failure = null;
        string? result = null;
        try
        {
            uint required = 0;
            if (!GetUserObjectInformationW(duplicate, 2, IntPtr.Zero, 0, out required))
            {
                var error = Marshal.GetLastWin32Error();
                if (error != 122) throw Failure("GetUserObjectInformationW(size)", error);
            }
            if (required < 2 || required > 65536)
                throw Failure("GetUserObjectInformationW(size)", 122);
            var buffer = Marshal.AllocHGlobal(checked((int)required));
            try
            {
                if (!GetUserObjectInformationW(duplicate, 2, buffer, required, out _))
                    throw Failure("GetUserObjectInformationW", Marshal.GetLastWin32Error());
                result = Marshal.PtrToStringUni(buffer) ?? string.Empty;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
        catch (Exception error) { failure = error; }
        finally
        {
            if (!CloseHandleNative(duplicate))
                failure = CombineFailure(failure, Failure("CloseHandle(duplicated user object)",
                    Marshal.GetLastWin32Error()));
        }
        if (failure is not null)
            System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
        return result ?? throw new InvalidOperationException("GetUserObjectInformationW returned no name.");
    }

    private static void AppendRemoteProbeDebugOutput(ProbeDebugSession session, List<string> lines)
    {
        lines.AddRange(session.Lines.Select(line => MaskProbeText(line, session.Sensitive)));
        foreach (var debuggee in session.Processes)
        {
            foreach (var loaderLine in debuggee.Capture.LoaderLines)
                lines.Add(MaskProbeText(session.Row + " ldr: " + loaderLine, session.Sensitive));
            foreach (var exceptionLine in debuggee.Capture.ExceptionLines)
                lines.Add(MaskProbeText(session.Row + " exception: " + exceptionLine, session.Sensitive));
            foreach (var exceptionLine in debuggee.Capture.HostExceptionLines)
                lines.Add(MaskProbeText(session.Row + " exception: " + exceptionLine, session.Sensitive));
        }
    }

    private static void LaunchDesktopProbeChildWithToken(string row, SafeAccessTokenHandle token,
        string runtime, string stationName, string desktopName, SafeWindowStationHandle station,
        SecurityIdentifier logonSid, SecurityIdentifier userSid, List<string> lines, params string[] sensitive)
    {
        var command = PublicationAccessChecks.ValidationCommand(runtime, "--publication-app-desktop-noop");
        var commandLine = new StringBuilder(command.CommandLine);
        var desktopPath = Marshal.StringToHGlobalUni(stationName + "\\" + desktopName);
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
            AppendSeclogonState("before", lines, sensitive);
            AppendProbeWindowStationDacl("station", "before", stationName, logonSid, userSid,
                lines, sensitive);
            AppendProbeDesktopDacl("desktop", "before", station, desktopName, logonSid, userSid,
                lines, sensitive);
            var created = CreateProcessWithTokenW(token, 0, command.Executable, commandLine,
                0x08000004, IntPtr.Zero, runtime, ref startup, out var info);
            var createError = created ? 0 : Marshal.GetLastWin32Error();
            AppendProbeWindowStationDacl("station", "after", stationName, logonSid, userSid,
                lines, sensitive);
            AppendProbeDesktopDacl("desktop", "after", station, desktopName, logonSid, userSid,
                lines, sensitive);
            var launchRow = row;
            if (!created && createError == 87)
            {
                var firstError = ProbeWin32Failure("CreateProcessWithTokenW", createError,
                    "CreateProcessWithTokenW failed.");
                lines.Add("CW: " + FormatProbeException(firstError, sensitive) +
                    "; retrying once with flags 0x00000004");
                created = CreateProcessWithTokenW(token, 0, command.Executable, commandLine,
                    0x00000004, IntPtr.Zero, runtime, ref startup, out info);
                createError = created ? 0 : Marshal.GetLastWin32Error();
                AppendProbeWindowStationDacl("station", "after", stationName, logonSid, userSid,
                    lines, sensitive);
                AppendProbeDesktopDacl("desktop", "after", station, desktopName, logonSid, userSid,
                    lines, sensitive);
                launchRow = "CW4";
            }
            if (!created)
            {
                var error = ProbeWin32Failure("CreateProcessWithTokenW", createError,
                    "CreateProcessWithTokenW failed.");
                lines.Add(launchRow + ": " + FormatProbeException(error, sensitive));
                return;
            }
            process = new SafeProcessHandle(info.Process, true);
            thread = new SafeWaitHandle(info.Thread, true);
            AppendChildJobFacts(launchRow, process, lines);
            AppendChildTokenFacts("CW", process, info.ProcessId, lines, sensitive);
            if (ResumeThread(thread) == uint.MaxValue)
                throw Failure("ResumeThread", Marshal.GetLastWin32Error());
            var wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), 60000);
            if (wait == 0x102)
            {
                if (!PublicationAccessChecks.TerminateProcess(process.DangerousGetHandle(), 1))
                    throw Failure("TerminateProcess(timed out app child)", Marshal.GetLastWin32Error());
                if (PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), uint.MaxValue) != 0)
                    throw Failure("WaitForSingleObject(terminated app child)", Marshal.GetLastWin32Error());
                AppendSeclogonState("after", lines, sensitive);
                lines.Add(launchRow + ": CreateProcessWithTokenW ok; child exit code TIMEOUT");
                return;
            }
            if (wait != 0)
                throw Failure("WaitForSingleObject(app child)", Marshal.GetLastWin32Error());
            AppendSeclogonState("after", lines, sensitive);
            if (!PublicationAccessChecks.GetExitCodeProcess(process.DangerousGetHandle(), out var exitCode))
                throw Failure("GetExitCodeProcess(app child)", Marshal.GetLastWin32Error());
            lines.Add(launchRow + ": CreateProcessWithTokenW ok; child exit code 0x" + exitCode.ToString("X8"));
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

    private static void AppendProbeWindowStationDacl(string objectName, string phase, string stationName,
        SecurityIdentifier logonSid, SecurityIdentifier userSid, List<string> lines, string[] sensitive)
    {
        try
        {
            using var handle = OpenWindowStationW(stationName, false, 0x00020000);
            if (handle.IsInvalid) throw Failure("OpenWindowStationW", Marshal.GetLastWin32Error());
            AppendProbeObjectDacl(handle, objectName, phase, logonSid, userSid, lines);
        }
        catch (Exception error)
        {
            lines.Add("CW " + objectName + " DACL " + phase + ": " + FormatProbeException(error, sensitive));
        }
    }

    private static void AppendProbeDesktopDacl(string objectName, string phase,
        SafeWindowStationHandle station, string desktopName, SecurityIdentifier logonSid,
        SecurityIdentifier userSid, List<string> lines, string[] sensitive)
    {
        try
        {
            using var handle = OpenProbeDesktopReadControl(station, desktopName);
            AppendProbeObjectDacl(handle, objectName, phase, logonSid, userSid, lines);
        }
        catch (Exception error)
        {
            lines.Add("CW " + objectName + " DACL " + phase + ": " + FormatProbeException(error, sensitive));
        }
    }

    private static SafeDesktopHandle OpenProbeDesktopReadControl(SafeWindowStationHandle station,
        string desktopName)
    {
        var previous = GetProcessWindowStation();
        if (previous == IntPtr.Zero) throw Failure("GetProcessWindowStation", Marshal.GetLastWin32Error());
        if (!SetProcessWindowStation(station.DangerousGetHandle()))
            throw Failure("SetProcessWindowStation(private)", Marshal.GetLastWin32Error());
        SafeDesktopHandle? desktop = null;
        Exception? failure = null;
        try
        {
            desktop = OpenDesktopW(desktopName, 0, false, 0x00020000);
            if (desktop.IsInvalid) throw Failure("OpenDesktopW", Marshal.GetLastWin32Error());
        }
        catch (Exception error) { failure = error; }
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

    private static void AppendProbeObjectDacl(SafeHandle handle, string objectName, string phase,
        SecurityIdentifier logonSid, SecurityIdentifier userSid, List<string> lines)
    {
        string Alias(SecurityIdentifier sid)
        {
            if (sid.Equals(logonSid)) return "childlogon";
            if (sid.Equals(userSid)) return "runner";
            return ProbeSidAlias(sid);
        }
        var prefix = "CW " + objectName + " ACE " + phase + ":";
        var countPrefix = "CW " + objectName + " ACE count " + phase + ": ";
        AppendProbeDirectoryDacl(handle, lines, prefix, Alias, countPrefix);
    }

    private static void AppendSeclogonState(string phase, List<string> lines, string[] sensitive)
    {
        try
        {
            var (state, startType) = ReadSeclogonState();
            lines.Add("CW seclogon " + phase + ": state " +
                state.ToString(System.Globalization.CultureInfo.InvariantCulture) + "; start type " +
                startType.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }
        catch (Exception error)
        {
            lines.Add("CW seclogon " + phase + ": " + FormatProbeException(error, sensitive));
        }
    }

    private static (uint State, uint StartType) ReadSeclogonState()
    {
        var managerValue = OpenSCManagerW(null, null, 0x00000001);
        if (managerValue == IntPtr.Zero) throw Failure("OpenSCManagerW", Marshal.GetLastWin32Error());
        using var manager = new SafeServiceHandle(managerValue);
        var serviceValue = OpenServiceW(manager.DangerousGetHandle(), "seclogon", 0x00000005);
        if (serviceValue == IntPtr.Zero) throw Failure("OpenServiceW", Marshal.GetLastWin32Error());
        using var service = new SafeServiceHandle(serviceValue);
        if (!QueryServiceStatusEx(service, 0, out var status, (uint)Marshal.SizeOf<ServiceStatusProcess>(),
            out _))
            throw Failure("QueryServiceStatusEx", Marshal.GetLastWin32Error());
        return (status.CurrentState, ReadSeclogonStartType(service));
    }

    private static uint ReadSeclogonStartType(SafeServiceHandle service)
    {
        if (QueryServiceConfigW(service, IntPtr.Zero, 0, out var required))
            throw new InvalidOperationException("QueryServiceConfigW(size) unexpectedly succeeded.");
        var error = Marshal.GetLastWin32Error();
        if (error != 122) throw Failure("QueryServiceConfigW(size)", error);
        if (required < 8u) throw Failure("QueryServiceConfigW(size)", 122);
        var buffer = Marshal.AllocHGlobal(checked((int)required));
        try
        {
            if (!QueryServiceConfigW(service, buffer, required, out _))
                throw Failure("QueryServiceConfigW", Marshal.GetLastWin32Error());
            return unchecked((uint)Marshal.ReadInt32(buffer, sizeof(uint)));
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static void AppendTokenFacts(string name, SafeAccessTokenHandle token, List<string> lines,
        params string[] sensitive)
    {
        var sessionId = ReadTokenValue<int>(token, 12, "TokenSessionId");
        var integrityRid = ReadIntegrityRid(token);
        var administrators = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        var adminAttributes = ReadTokenGroupAttributes(token, administrators);
        lines.Add(MaskProbeText(name + " token TokenSessionId: " +
            sessionId.ToString(System.Globalization.CultureInfo.InvariantCulture), sensitive));
        lines.Add(MaskProbeText(name + " token integrity RID: 0x" + integrityRid.ToString("X8"), sensitive));
        lines.Add(MaskProbeText(name + " token Administrators group attributes: 0x" +
            adminAttributes.ToString("X8"), sensitive));
    }

    private static void AppendChildTokenFacts(string row, SafeProcessHandle process, uint processId,
        List<string> lines, params string[] sensitive)
    {
        if (!OpenProcessToken(process.DangerousGetHandle(), 0x00000008, out var token))
        {
            token?.Dispose();
            AppendTokenFailure(row, "OpenProcessToken(child)", Marshal.GetLastWin32Error(), lines, sensitive);
            return;
        }
        using (token)
        {
            int? tokenSessionId = null;
            uint? processSessionId = null;
            try { tokenSessionId = ReadTokenValue<int>(token, 12, "TokenSessionId"); }
            catch (Exception error) { AppendTokenFailure(row, "TokenSessionId", error, lines, sensitive); }
            if (ProcessIdToSessionId(processId, out var sessionId)) processSessionId = sessionId;
            else AppendTokenFailure(row, "ProcessIdToSessionId", Marshal.GetLastWin32Error(), lines, sensitive);
            if (tokenSessionId.HasValue && processSessionId.HasValue)
                AppendTokenLine(row, "session: token " + tokenSessionId.Value.ToString(
                    System.Globalization.CultureInfo.InvariantCulture) + "; process " +
                    processSessionId.Value.ToString(System.Globalization.CultureInfo.InvariantCulture), lines,
                    sensitive);

            try
            {
                var statistics = ReadTokenValue<TokenStatistics>(token, 10, "TokenStatistics");
                AppendTokenLine(row, "statistics: auth 0x" + statistics.AuthenticationId.High.ToString("X8") +
                    ":0x" + statistics.AuthenticationId.Low.ToString("X8") + "; type " +
                    statistics.TokenType.ToString(System.Globalization.CultureInfo.InvariantCulture) + "; imp " +
                    statistics.ImpersonationLevel.ToString(System.Globalization.CultureInfo.InvariantCulture),
                    lines, sensitive);
            }
            catch (Exception error) { AppendTokenFailure(row, "TokenStatistics", error, lines, sensitive); }

            try
            {
                var origin = ReadTokenValue<PrivilegeChecks.PrivilegeLuid>(token, 17, "TokenOrigin");
                AppendTokenLine(row, "origin: 0x" + origin.High.ToString("X8") + ":0x" +
                    origin.Low.ToString("X8"), lines, sensitive);
            }
            catch (Exception error) { AppendTokenFailure(row, "TokenOrigin", error, lines, sensitive); }

            try { AppendTokenLine(row, "integrity RID: 0x" + ReadIntegrityRid(token).ToString("X8"),
                lines, sensitive); }
            catch (Exception error) { AppendTokenFailure(row, "TokenIntegrityLevel", error, lines, sensitive); }

            try { AppendTokenLine(row, "user: " + TokenSidAlias(ReadTokenUserSid(token), 0), lines, sensitive); }
            catch (Exception error) { AppendTokenFailure(row, "TokenUser", error, lines, sensitive); }

            AppendTokenGroups(row, token, lines, sensitive);
            AppendTokenPrivileges(row, token, lines, sensitive);
        }
    }

    private static void AppendTokenGroups(string row, SafeAccessTokenHandle token, List<string> lines,
        string[] sensitive)
    {
        var buffer = IntPtr.Zero;
        try
        {
            var size = GetTokenInfoSize(token, 2, "TokenGroups");
            buffer = Marshal.AllocHGlobal(size);
            if (!GetTokenInformation(token, 2, buffer, size, out _))
                throw Failure("GetTokenInformation(TokenGroups)", Marshal.GetLastWin32Error());
            var count = Marshal.ReadInt32(buffer);
            if (count < 0) throw new InvalidOperationException("TokenGroups returned a negative count.");
            var offset = Marshal.OffsetOf<TokenGroupsHeader>(nameof(TokenGroupsHeader.First)).ToInt32();
            var entrySize = Marshal.SizeOf<PublicationAccessChecks.GroupInfo>();
            var groups = new List<string>(count);
            for (var index = 0; index < count; index++)
            {
                var entry = Marshal.PtrToStructure<PublicationAccessChecks.GroupInfo>(
                    IntPtr.Add(buffer, offset + index * entrySize));
                groups.Add(TokenSidAlias(new SecurityIdentifier(entry.Sid), entry.Attributes) + " 0x" +
                    entry.Attributes.ToString("X8"));
            }
            AppendTokenLine(row, "groups (" + count.ToString(System.Globalization.CultureInfo.InvariantCulture) +
                "): " + string.Join(", ", groups), lines, sensitive);
        }
        catch (Exception error) { AppendTokenFailure(row, "TokenGroups", error, lines, sensitive); }
        finally { if (buffer != IntPtr.Zero) Marshal.FreeHGlobal(buffer); }
    }

    private static void AppendTokenPrivileges(string row, SafeAccessTokenHandle token, List<string> lines,
        string[] sensitive)
    {
        var buffer = IntPtr.Zero;
        try
        {
            var size = GetTokenInfoSize(token, 3, "TokenPrivileges");
            buffer = Marshal.AllocHGlobal(size);
            if (!GetTokenInformation(token, 3, buffer, size, out _))
                throw Failure("GetTokenInformation(TokenPrivileges)", Marshal.GetLastWin32Error());
            var count = Marshal.ReadInt32(buffer);
            if (count < 0) throw new InvalidOperationException("TokenPrivileges returned a negative count.");
            var offset = Marshal.OffsetOf<TokenPrivilegesHeader>(nameof(TokenPrivilegesHeader.First)).ToInt32();
            var entrySize = Marshal.SizeOf<TokenPrivilegeInfo>();
            var privileges = new List<string>(count);
            for (var index = 0; index < count; index++)
            {
                var entry = Marshal.PtrToStructure<TokenPrivilegeInfo>(
                    IntPtr.Add(buffer, offset + index * entrySize));
                string name;
                try { name = LookupPrivilegeName(entry.Luid); }
                catch (Exception error)
                {
                    AppendTokenFailure(row, "LookupPrivilegeNameW", error, lines, sensitive);
                    name = "<lookup-failed>";
                }
                privileges.Add(name + " 0x" + entry.Attributes.ToString("X8"));
            }
            AppendTokenLine(row, "privileges (" + count.ToString(
                System.Globalization.CultureInfo.InvariantCulture) + "): " + string.Join(", ", privileges),
                lines, sensitive);
        }
        catch (Exception error) { AppendTokenFailure(row, "TokenPrivileges", error, lines, sensitive); }
        finally { if (buffer != IntPtr.Zero) Marshal.FreeHGlobal(buffer); }
    }

    private static string LookupPrivilegeName(PrivilegeChecks.PrivilegeLuid luid)
    {
        uint length = 0;
        if (!LookupPrivilegeNameW(null, ref luid, null, ref length))
        {
            var error = Marshal.GetLastWin32Error();
            if (error != 122 || length == 0) throw Failure("LookupPrivilegeNameW(size)", error);
        }
        var name = new StringBuilder(checked((int)length + 1));
        if (!LookupPrivilegeNameW(null, ref luid, name, ref length))
            throw Failure("LookupPrivilegeNameW", Marshal.GetLastWin32Error());
        return name.ToString();
    }

    private static string TokenSidAlias(SecurityIdentifier sid, uint attributes)
    {
        if ((attributes & 0xC0000000) == 0xC0000000) return "logon";
        var alias = ProbeSidAlias(sid);
        if (!string.Equals(alias, "<masked>", StringComparison.Ordinal)) return alias;
        var parts = sid.Value.Split('-');
        if (parts.Length >= 4 && parts[0] == "S" && parts[1] == "1")
        {
            if (parts[2] == "5" && parts[3] == "21") return "dom-rid" + parts[^1];
            if (parts[2] == "5" && parts[3] == "32") return "builtin-rid" + parts[^1];
            return "other a" + parts[2] + "-s" + parts[3];
        }
        return "other";
    }

    private static void AppendTokenLine(string row, string detail, List<string> lines, string[] sensitive) =>
        lines.Add(MaskProbeText("T " + row + " " + detail, sensitive));

    private static void AppendTokenFailure(string row, string call, int error, List<string> lines,
        string[] sensitive) => AppendTokenLine(row, call + ": Win32 0x" + unchecked((uint)error).ToString("X8"),
            lines, sensitive);

    private static void AppendTokenFailure(string row, string call, Exception error, List<string> lines,
        string[] sensitive)
    {
        var code = error switch
        {
            Win32Exception native => native.NativeErrorCode,
            LauncherException launcher => launcher.Code,
            _ => error.HResult
        };
        AppendTokenFailure(row, call, code, lines, sensitive);
    }

    private static void AppendChildImageFacts(string imagePath, List<string> lines, string prefix)
    {
        using var stream = File.OpenRead(imagePath);
        using var pe = new PEReader(stream);
        var header = pe.PEHeaders.PEHeader ?? throw new BadImageFormatException("The child image has no PE header.");
        var imports = ReadImageImports(pe, header.ImportTableDirectory, false, header.ImageBase);
        var delayImports = ReadImageImports(pe, header.DelayImportTableDirectory, true, header.ImageBase);
        var user32Imported = imports.Concat(delayImports).Any(name =>
            string.Equals(name, "user32.dll", StringComparison.OrdinalIgnoreCase));
        lines.Add(prefix + "child image: " + Path.GetFileName(imagePath));
        lines.Add(prefix + "imports: " + (imports.Length == 0 ? "none" : string.Join(", ", imports)));
        lines.Add(prefix + "delay imports: " + (delayImports.Length == 0 ? "none" : string.Join(", ", delayImports)));
        lines.Add(prefix + "user32 imported: " + user32Imported.ToString().ToLowerInvariant());
    }

    private static string[] ReadImageImports(PEReader pe, DirectoryEntry directory, bool delayImports,
        ulong imageBase)
    {
        if (directory.RelativeVirtualAddress == 0 && directory.Size == 0) return Array.Empty<string>();
        if (directory.RelativeVirtualAddress <= 0 || directory.Size <= 0)
            throw new BadImageFormatException("The child image has an invalid import directory.");
        var descriptorSize = delayImports ? 32 : 20;
        if (directory.Size < descriptorSize)
            throw new BadImageFormatException("The child image import directory is too short.");
        var reader = pe.GetSectionData(directory.RelativeVirtualAddress).GetReader();
        var names = new List<string>();
        for (var offset = 0; offset + descriptorSize <= directory.Size; offset += descriptorSize)
        {
            uint nameRva;
            if (delayImports)
            {
                var attributes = reader.ReadUInt32();
                var name = reader.ReadUInt32();
                var moduleHandle = reader.ReadUInt32();
                var addressTable = reader.ReadUInt32();
                var nameTable = reader.ReadUInt32();
                var boundAddressTable = reader.ReadUInt32();
                var unloadAddressTable = reader.ReadUInt32();
                var timeStamp = reader.ReadUInt32();
                if ((attributes | name | moduleHandle | addressTable | nameTable | boundAddressTable |
                    unloadAddressTable | timeStamp) == 0) break;
                if ((attributes & 1) != 0)
                    nameRva = name;
                else
                {
                    if ((ulong)name < imageBase || (ulong)name - imageBase > int.MaxValue)
                        throw new BadImageFormatException("The child image delay import name is out of range.");
                    nameRva = checked((uint)((ulong)name - imageBase));
                }
            }
            else
            {
                var originalFirstThunk = reader.ReadUInt32();
                var timeStamp = reader.ReadUInt32();
                var forwarderChain = reader.ReadUInt32();
                nameRva = reader.ReadUInt32();
                var firstThunk = reader.ReadUInt32();
                if ((originalFirstThunk | timeStamp | forwarderChain | nameRva | firstThunk) == 0) break;
            }
            if (nameRva == 0 || nameRva > int.MaxValue)
                throw new BadImageFormatException("The child image import name is out of range.");
            names.Add(ReadImageString(pe, (int)nameRva));
        }
        return names.Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
    }

    private static string ReadImageString(PEReader pe, int relativeVirtualAddress)
    {
        var reader = pe.GetSectionData(relativeVirtualAddress).GetReader();
        var bytes = new List<byte>();
        while (reader.RemainingBytes > 0)
        {
            var value = reader.ReadByte();
            if (value == 0) return Encoding.ASCII.GetString(bytes.ToArray());
            bytes.Add(value);
        }
        throw new BadImageFormatException("The child image import name is not terminated.");
    }

    private static SafeAccessTokenHandle CreateSystemPrimaryToken()
    {
        if (!OpenProcessToken(GetCurrentProcess(), 0x0000000A, out var source))
            throw Failure("OpenProcessToken(current process)", Marshal.GetLastWin32Error());
        using (source) return DuplicatePrimaryToken(source, "SYSTEM process token");
    }

    private static SafeAccessTokenHandle CreateMediumS4UPrimaryToken(SafeAccessTokenHandle source)
    {
        var token = DuplicatePrimaryToken(source, "S4U token");
        try
        {
            SetTokenIntegrityLevel(token, new SecurityIdentifier("S-1-16-8192"));
            return token;
        }
        catch
        {
            token.Dispose();
            throw;
        }
    }

    private static void SetTokenIntegrityLevel(SafeAccessTokenHandle token, SecurityIdentifier integrity)
    {
        var sidBytes = new byte[integrity.BinaryLength];
        integrity.GetBinaryForm(sidBytes, 0);
        var sid = Marshal.AllocHGlobal(sidBytes.Length);
        try
        {
            Marshal.Copy(sidBytes, 0, sid, sidBytes.Length);
            var label = new PublicationAccessChecks.GroupInfo { Sid = sid, Attributes = 0x20 };
            if (!SetTokenInformation(token, 25, ref label,
                Marshal.SizeOf<PublicationAccessChecks.GroupInfo>() + sidBytes.Length))
                throw Failure("SetTokenInformation(TokenIntegrityLevel)", Marshal.GetLastWin32Error());
        }
        finally { Marshal.FreeHGlobal(sid); }
    }

    private static SafeAccessTokenHandle DuplicatePrimaryToken(SafeAccessTokenHandle source, string name)
    {
        if (!DuplicateTokenEx(source, 0x0000008B, IntPtr.Zero, 2, 1, out var token))
            throw Failure("DuplicateTokenEx(" + name + ")", Marshal.GetLastWin32Error());
        if (!token.IsInvalid) return token;
        token.Dispose();
        throw new InvalidOperationException("DuplicateTokenEx(" + name + ") returned an invalid token.");
    }

    private static SafeAccessTokenHandle DuplicateProbePrimaryToken(SafeAccessTokenHandle source,
        string name, uint desiredAccess)
    {
        if (!DuplicateTokenEx(source, desiredAccess, IntPtr.Zero, 2, 1, out var token))
            throw Failure("DuplicateTokenEx(" + name + ")", Marshal.GetLastWin32Error());
        if (!token.IsInvalid) return token;
        token.Dispose();
        throw new InvalidOperationException("DuplicateTokenEx(" + name + ") returned an invalid token.");
    }

    private static RunnerTokenSource? FindRunnerToken(SecurityIdentifier userSid, int targetSession)
    {
        Process[] processes;
        try { processes = Process.GetProcesses(); }
        catch { return null; }
        try
        {
            foreach (var process in processes)
            {
                if (process.Id == Environment.ProcessId) continue;
                SafeProcessHandle processHandle;
                try { processHandle = OpenProcess(0x1000, false, checked((uint)process.Id)); }
                catch { continue; }
                using (processHandle)
                {
                    if (processHandle.IsInvalid) continue;
                    if (!OpenProcessToken(processHandle.DangerousGetHandle(), 0x0000000A, out var source))
                    {
                        source?.Dispose();
                        continue;
                    }
                    using (source)
                    {
                        try
                        {
                            if (ReadTokenUserSid(source) != userSid) continue;
                            if (ReadTokenValue<int>(source, 12, "TokenSessionId") != targetSession) continue;
                            if (TryGetProbeLogonSid(source) is null) continue;
                        }
                        catch { continue; }
                        var name = "unknown";
                        try { name = Path.GetFileName(process.ProcessName) ?? "unknown"; }
                        catch (InvalidOperationException) { name = "unknown"; }
                        catch (Win32Exception) { name = "unknown"; }
                        return new RunnerTokenSource(
                            DuplicateProbePrimaryToken(source, "runner process token", 0x0000018B), name);
                    }
                }
            }
            return null;
        }
        finally
        {
            foreach (var process in processes) process.Dispose();
        }
    }

    private static bool ReadDaclContainsSid(SafeHandle handle, SecurityIdentifier target)
    {
        var error = GetSecurityInfo(handle, 6, 0x4, out _, out _, out var dacl, out _, out var descriptor);
        if (error != 0)
        {
            if (descriptor != IntPtr.Zero) LocalFreeNative(descriptor);
            throw ProbeWin32Failure("GetSecurityInfo(DACL)", (int)error, "GetSecurityInfo(DACL) failed.");
        }
        try
        {
            if (dacl == IntPtr.Zero) return false;
            var count = unchecked((ushort)Marshal.ReadInt16(dacl, 4));
            var offset = 8;
            for (var index = 0; index < count; index++)
            {
                var ace = IntPtr.Add(dacl, offset);
                var aceType = Marshal.ReadByte(ace);
                var aceSize = unchecked((ushort)Marshal.ReadInt16(ace, 2));
                if (aceSize < 8) throw new InvalidOperationException("A DACL ACE had an invalid size.");
                var sidOffset = DaclAceSidOffset(ace, aceType, aceSize);
                if (sidOffset >= 0 && new SecurityIdentifier(IntPtr.Add(ace, sidOffset)) == target) return true;
                offset += aceSize;
            }
            return false;
        }
        finally { LocalFreeNative(descriptor); }
    }

    private static int DaclAceSidOffset(IntPtr ace, byte aceType, int aceSize)
    {
        if (aceType is 0 or 1 or 2 or 3 or 9 or 10) return aceSize >= 16 ? 8 : -1;
        if (aceType is not (5 or 6 or 7 or 8 or 11 or 12 or 15 or 16) || aceSize < 12) return -1;
        var flags = unchecked((uint)Marshal.ReadInt32(ace, 8));
        var sidOffset = 12 + ((flags & 1) != 0 ? 16 : 0) + ((flags & 2) != 0 ? 16 : 0);
        return aceSize >= sidOffset + 8 ? sidOffset : -1;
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
        {
            if (descriptor != IntPtr.Zero) LocalFreeNative(descriptor);
            throw ProbeWin32Failure("GetSecurityInfo(LABEL_SECURITY_INFORMATION)", (int)error,
                "GetSecurityInfo(LABEL_SECURITY_INFORMATION) failed.");
        }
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
            if (error != 0)
                throw ProbeWin32Failure("SetSecurityInfo(mandatory label)", (int)error,
                    "SetSecurityInfo(mandatory label) failed.");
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

    private static string MaskProbeText(string text, params string[] sensitive)
        => MaskProbeText(text, sensitive, true);

    private static string MaskProbeText(string text, string[] sensitive, bool maskUserPath)
    {
        var message = text;
        foreach (var value in sensitive.Concat(new[] { Environment.UserName, Environment.MachineName }))
        {
            if (!string.IsNullOrWhiteSpace(value))
                message = message.Replace(value, "<masked>", StringComparison.OrdinalIgnoreCase);
        }
        message = System.Text.RegularExpressions.Regex.Replace(message,
            @"(?i)S-\d-\d+(?:-\d+)+", "<masked>");
        if (maskUserPath)
        {
            message = System.Text.RegularExpressions.Regex.Replace(message,
                @"(?i)[A-Z]:\\Users\\[^""'\r\n]+", "<masked>");
            message = System.Text.RegularExpressions.Regex.Replace(message,
                @"(?i)(?:/home/|/Users/)[^""'\r\n]+", "<masked>");
        }
        return message;
    }

    private static string FormatProbeException(Exception error, params string[] sensitive)
    {
        var message = MaskProbeText(error.Message, sensitive, false);
        message = System.Text.RegularExpressions.Regex.Replace(message,
            @"(?i)\b[A-Z0-9._-]+\\[A-Z0-9._$-]+\b", "<masked>");
        message = System.Text.RegularExpressions.Regex.Replace(message,
            @"(?i)[A-Z]:\\Users\\[^""'\r\n]+", "<masked>");
        message = System.Text.RegularExpressions.Regex.Replace(message,
            @"(?i)(?:/home/|/Users/)[^""'\r\n]+", "<masked>");
        var (call, code, codeName) = error switch
        {
            Win32Exception native => (Convert.ToString(native.Data["ProbeCall"],
                System.Globalization.CultureInfo.InvariantCulture) ?? "Win32 API", native.NativeErrorCode,
                "NativeErrorCode"),
            LauncherException launcher => (launcher.Call, launcher.Code, "NativeErrorCode"),
            ProbeNtStatusException native => (native.Call, unchecked((int)native.Status), "NTSTATUS"),
            _ => (string.Empty, error.HResult, "HResult")
        };
        var type = error is Win32Exception ? nameof(Win32Exception) : error.GetType().Name;
        var callText = string.IsNullOrEmpty(call) ? string.Empty : " call=" + call;
        var details = type + callText + " " + codeName + "=0x" + unchecked((uint)code).ToString("X8") +
            ": " + message;
        if (error is AggregateException aggregate)
            details += " | " + string.Join(" | ", aggregate.Flatten().InnerExceptions.Select(
                inner => FormatProbeException(inner, sensitive)));
        return details;
    }

    private static string FormatInteractiveProbeException(Exception error, params string[] sensitive) =>
        FormatProbeException(error, sensitive).Replace("password", "<masked>",
            StringComparison.OrdinalIgnoreCase);

    private static Win32Exception ProbeWin32Failure(string call, int code, string message)
    {
        var error = new Win32Exception(code, message);
        error.Data["ProbeCall"] = call;
        return error;
    }

    private enum DesktopProbeToken
    {
        FilteredS4u,
        System,
        SystemMedium,
        UnfilteredS4u,
        UnfilteredS4uHigh,
        Runner,
        S4uSource
    }

    private sealed record DesktopProbeRow(string Name, DesktopProbeToken Token, bool AddMediumLabel,
        bool ReadLabels, bool ProbeAccess = false, bool NoPrivateStation = false,
        bool ImpersonateCreator = false, bool UserEnvironment = false, bool RunnerDefaultDesktop = false,
        bool LogonSessionStation = false, uint CreationFlags = 0x08000004, bool CommandPrompt = false);

    private sealed class WindowObjectDaclSnapshot : IDisposable
    {
        internal WindowObjectDaclSnapshot(IntPtr securityDescriptor, IntPtr dacl, string sddl, int aceCount)
        {
            SecurityDescriptor = securityDescriptor;
            Dacl = dacl;
            Sddl = sddl;
            AceCount = aceCount;
        }

        internal IntPtr SecurityDescriptor { get; private set; }
        internal IntPtr Dacl { get; }
        internal string Sddl { get; }
        internal int AceCount { get; }

        public void Dispose()
        {
            if (SecurityDescriptor == IntPtr.Zero) return;
            LocalFreeNative(SecurityDescriptor);
            SecurityDescriptor = IntPtr.Zero;
        }
    }

    private sealed class DesktopWindowObjectProbe : IDisposable
    {
        internal DesktopWindowObjectProbe(SafeWindowStationHandle station, SafeDesktopHandle desktop,
            WindowObjectDaclSnapshot stationPre, WindowObjectDaclSnapshot desktopPre, string sidPath)
        {
            Station = station;
            Desktop = desktop;
            StationPre = stationPre;
            DesktopPre = desktopPre;
            SidPath = sidPath;
        }

        internal SafeWindowStationHandle Station { get; }
        internal SafeDesktopHandle Desktop { get; }
        internal WindowObjectDaclSnapshot StationPre { get; }
        internal WindowObjectDaclSnapshot DesktopPre { get; }
        internal string SidPath { get; }
        internal bool P4Started { get; set; }
        internal bool MayHaveModifiedDacls { get; set; }
        internal int AddedStationAces { get; set; }
        internal int AddedDesktopAces { get; set; }

        public void Dispose()
        {
            Exception? failure = null;
            failure = DisposeOwned(failure, DesktopPre);
            failure = DisposeOwned(failure, StationPre);
            failure = DisposeOwned(failure, Desktop);
            failure = DisposeOwned(failure, Station);
            if (failure is not null)
                System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
        }
    }

    private sealed record DesktopWindowObjectRestoreResult(bool Clean, string? DirtyObject,
        int StationPostCount, int DesktopPostCount, string? FailureDetail = null);

    private sealed class WindowObjectProbeException : Exception
    {
        internal WindowObjectProbeException(string call, int win32Code)
            : base(call + " returned Win32 0x" + unchecked((uint)win32Code).ToString("X8"))
        {
            Call = call;
            Win32Code = win32Code;
        }

        internal string Call { get; }
        internal int Win32Code { get; }
    }

    private sealed record WtsSessionState(uint SessionId, int State);

    private sealed class ProbeAbortException : Exception
    {
        internal ProbeAbortException(string message) : base(message) { }
    }

    private sealed class NoActiveInteractiveSessionException : Exception
    {
        internal NoActiveInteractiveSessionException(uint console, string? state)
            : base("NoActiveInteractiveSession (console " +
                console.ToString(System.Globalization.CultureInfo.InvariantCulture) + ", state " +
                (state ?? "missing") + ")") { }
    }

    private sealed class ProbeAppReadyException : Exception
    {
        internal ProbeAppReadyException(string reason, string? errorText)
            : base(reason)
        {
            Reason = reason;
            ErrorText = errorText;
        }

        internal string Reason { get; }
        internal string? ErrorText { get; }
    }

    private sealed class ProbeNtStatusException : Exception
    {
        internal ProbeNtStatusException(string call, uint status)
            : base(call + " returned NTSTATUS 0x" + status.ToString("X8"))
        {
            Call = call;
            Status = status;
        }

        internal string Call { get; }
        internal uint Status { get; }
    }

    private sealed record RunnerTokenSource(SafeAccessTokenHandle Token, string ImageName);

    private static SecurityIdentifier AllocateDesktopProbeLogonSid()
    {
        if (!AllocateLocallyUniqueId(out var luid))
            throw Failure("AllocateLocallyUniqueId", Marshal.GetLastWin32Error());
        var sid = new byte[20];
        sid[0] = 1;
        sid[1] = 3;
        sid[7] = 5;
        BitConverter.GetBytes(5u).CopyTo(sid, 8);
        BitConverter.GetBytes(unchecked((uint)luid.High)).CopyTo(sid, 12);
        BitConverter.GetBytes(luid.Low).CopyTo(sid, 16);
        return new SecurityIdentifier(sid, 0);
    }

    private static SafeAccessTokenHandle CreatePasswordToken(string domain, string user,
        SecurityIdentifier logonSid, IntPtr passwordPtr)
    {
        IntPtr logonSidBuffer = IntPtr.Zero;
        IntPtr localSidBuffer = IntPtr.Zero;
        IntPtr groups = IntPtr.Zero;
        SafeAccessTokenHandle? result = null;
        try
        {
            using (new PrivilegeScope("Create a validation logon", "SeTcbPrivilege"))
            {
                logonSidBuffer = AllocateSidBuffer(logonSid);
                localSidBuffer = AllocateSidBuffer(new SecurityIdentifier(WellKnownSidType.LocalSid, null));
                var offset = Marshal.OffsetOf<TokenGroupsHeader>(nameof(TokenGroupsHeader.First)).ToInt32();
                var entrySize = Marshal.SizeOf<PublicationAccessChecks.GroupInfo>();
                groups = Marshal.AllocHGlobal(offset + entrySize * 2);
                for (var index = 0; index < offset + entrySize * 2; index++)
                    Marshal.WriteByte(groups, index, 0);
                Marshal.WriteInt32(groups, 2);
                Marshal.StructureToPtr(new PublicationAccessChecks.GroupInfo
                {
                    Sid = logonSidBuffer,
                    Attributes = 0xC0000007
                }, IntPtr.Add(groups, offset), false);
                Marshal.StructureToPtr(new PublicationAccessChecks.GroupInfo
                {
                    Sid = localSidBuffer,
                    Attributes = 0x00000007
                }, IntPtr.Add(groups, offset + entrySize), false);
                if (!LogonUserExExW(user, domain, passwordPtr, 2, 0, groups, out var token,
                    IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero))
                {
                    token?.Dispose();
                    throw Failure("LogonUserExExW", Marshal.GetLastWin32Error());
                }
                if (token is null || token.IsInvalid)
                {
                    token?.Dispose();
                    throw new InvalidOperationException("LogonUserExExW returned an invalid token.");
                }
                result = token;
            }
            var returned = result ?? throw new InvalidOperationException("LogonUserExExW returned no token.");
            result = null;
            return returned;
        }
        catch
        {
            result?.Dispose();
            throw;
        }
        finally
        {
            if (groups != IntPtr.Zero) Marshal.FreeHGlobal(groups);
            if (localSidBuffer != IntPtr.Zero) Marshal.FreeHGlobal(localSidBuffer);
            if (logonSidBuffer != IntPtr.Zero) Marshal.FreeHGlobal(logonSidBuffer);
        }
    }

    private static SafeAccessTokenHandle CreateS4UToken(string domain, string user, int logonType = 4,
        bool addServiceGroup = false, SecurityIdentifier? logonSid = null)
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
            IntPtr localGroups = IntPtr.Zero;
            var groupSidBuffers = new List<IntPtr>();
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
                var groupEntries = new List<(IntPtr Sid, uint Attributes)>();
                if (addServiceGroup)
                {
                    var serviceSid = AllocateSidBuffer(
                        new SecurityIdentifier(WellKnownSidType.ServiceSid, null));
                    groupSidBuffers.Add(serviceSid);
                    groupEntries.Add((serviceSid, 0x00000007));
                }
                if (logonSid is not null)
                {
                    var logonSidBuffer = AllocateSidBuffer(logonSid);
                    groupSidBuffers.Add(logonSidBuffer);
                    groupEntries.Add((logonSidBuffer, 0xC0000007));
                }
                if (groupEntries.Count != 0)
                {
                    var firstOffset = Marshal.OffsetOf<TokenGroupsHeader>(nameof(TokenGroupsHeader.First)).ToInt32();
                    var entrySize = Marshal.SizeOf<PublicationAccessChecks.GroupInfo>();
                    localGroups = Marshal.AllocHGlobal(checked(firstOffset + groupEntries.Count * entrySize));
                    Marshal.WriteInt32(localGroups, groupEntries.Count);
                    for (var index = 0; index < groupEntries.Count; index++)
                    {
                        var entry = groupEntries[index];
                        Marshal.StructureToPtr(new PublicationAccessChecks.GroupInfo
                        {
                            Sid = entry.Sid,
                            Attributes = entry.Attributes
                        }, IntPtr.Add(localGroups, firstOffset + index * entrySize), false);
                    }
                }
                Marshal.StructureToPtr(logon, information, false);
                var source = new TokenSource { SourceName = new byte[8] };
                Array.Copy(Encoding.ASCII.GetBytes("PVUVal"), source.SourceName, 6);
                source.SourceIdentifier = new PrivilegeChecks.PrivilegeLuid
                {
                    Low = unchecked((uint)Environment.ProcessId),
                    High = Environment.TickCount
                };
                status = LsaLogonUser(lsa, ref origin.Value, logonType, package, information,
                    (uint)informationLength, localGroups, ref source, out profile,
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
            finally
            {
                if (localGroups != IntPtr.Zero) Marshal.FreeHGlobal(localGroups);
                foreach (var sidBuffer in groupSidBuffers) Marshal.FreeHGlobal(sidBuffer);
                Marshal.FreeHGlobal(information);
            }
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
        bool labelAccess = false, bool probeAccess = false)
    {
        var descriptor = CreateDescriptor(logonSid, 0x37f, probeAccess);
        try
        {
            var attributes = new PublicationAccessChecks.NativeSecurityAttributes
            {
                Length = Marshal.SizeOf<PublicationAccessChecks.NativeSecurityAttributes>(),
                Descriptor = descriptor
            };
            var station = CreateWindowStationNative(name, 0,
                0x37fu | (probeAccess ? 0x000A0000u : 0u) |
                (labelAccess ? 0x01000000u : 0u), ref attributes);
            if (station.IsInvalid) throw Failure("CreateWindowStationW", Marshal.GetLastWin32Error());
            return station;
        }
        finally { PublicationAccessChecks.LocalFree(descriptor); }
    }

    private static SafeDesktopHandle CreateDesktopOnStation(SafeWindowStationHandle station,
        string desktopName, SecurityIdentifier logonSid, bool labelAccess = false, bool probeAccess = false)
    {
        var previous = GetProcessWindowStation();
        if (previous == IntPtr.Zero) throw Failure("GetProcessWindowStation", Marshal.GetLastWin32Error());
        if (!SetProcessWindowStation(station.DangerousGetHandle()))
            throw Failure("SetProcessWindowStation(private)", Marshal.GetLastWin32Error());
        SafeDesktopHandle? desktop = null;
        Exception? failure = null;
        try
        {
            var descriptor = CreateDescriptor(logonSid, 0x1ff, probeAccess);
            try
            {
                var attributes = new PublicationAccessChecks.NativeSecurityAttributes
                {
                    Length = Marshal.SizeOf<PublicationAccessChecks.NativeSecurityAttributes>(),
                    Descriptor = descriptor
                };
                desktop = CreateDesktopNative(desktopName, IntPtr.Zero, IntPtr.Zero,
                    0, 0x1ffu | (probeAccess ? 0x000A0000u : 0u) |
                    (labelAccess ? 0x01000000u : 0u), ref attributes);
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

    private static IntPtr CreateDescriptor(SecurityIdentifier logonSid, uint access, bool probeAccess = false)
    {
        var systemAccess = access | (probeAccess ? 0x000A0000u : 0u);
        var sddl = "D:P(A;;0x" + access.ToString("X8") + ";;;" + logonSid.Value +
            ")(A;;0x" + systemAccess.ToString("X8") + ";;;SY)";
        if (!PublicationAccessChecks.ConvertStringSecurityDescriptorToSecurityDescriptor(
            sddl, 1, out var descriptor, IntPtr.Zero))
            throw Failure("ConvertStringSecurityDescriptorToSecurityDescriptorW",
                Marshal.GetLastWin32Error());
        return descriptor;
    }

    private static SafeWindowStationHandle CreateProbeStation(string name, SecurityIdentifier? logonSid,
        SecurityIdentifier userSid, bool labelAccess)
    {
        var descriptor = CreateProbeDescriptor(logonSid, userSid, 0x37f);
        try
        {
            var attributes = new PublicationAccessChecks.NativeSecurityAttributes
            {
                Length = Marshal.SizeOf<PublicationAccessChecks.NativeSecurityAttributes>(),
                Descriptor = descriptor
            };
            var station = CreateWindowStationNative(name, 0,
                0x37fu | 0x000A0000u | (labelAccess ? 0x01000000u : 0u), ref attributes);
            if (station.IsInvalid) throw Failure("CreateWindowStationW", Marshal.GetLastWin32Error());
            return station;
        }
        finally { PublicationAccessChecks.LocalFree(descriptor); }
    }

    private static SafeDesktopHandle CreateProbeDesktopOnStation(SafeWindowStationHandle station,
        string desktopName, SecurityIdentifier? logonSid, SecurityIdentifier userSid, bool labelAccess)
    {
        var previous = GetProcessWindowStation();
        if (previous == IntPtr.Zero) throw Failure("GetProcessWindowStation", Marshal.GetLastWin32Error());
        if (!SetProcessWindowStation(station.DangerousGetHandle()))
            throw Failure("SetProcessWindowStation(private)", Marshal.GetLastWin32Error());
        SafeDesktopHandle? desktop = null;
        Exception? failure = null;
        try
        {
            var descriptor = CreateProbeDescriptor(logonSid, userSid, 0x1ff);
            try
            {
                var attributes = new PublicationAccessChecks.NativeSecurityAttributes
                {
                    Length = Marshal.SizeOf<PublicationAccessChecks.NativeSecurityAttributes>(),
                    Descriptor = descriptor
                };
                desktop = CreateDesktopNative(desktopName, IntPtr.Zero, IntPtr.Zero,
                    0, 0x1ffu | 0x000A0000u | (labelAccess ? 0x01000000u : 0u), ref attributes);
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

    private static IntPtr CreateProbeDescriptor(SecurityIdentifier? logonSid, SecurityIdentifier userSid,
        uint access)
    {
        var sddl = "D:P";
        if (logonSid is not null)
            sddl += "(A;;0x" + access.ToString("X8") + ";;;" + logonSid.Value + ")";
        sddl += "(A;;0x" + access.ToString("X8") + ";;;" + userSid.Value + ")";
        sddl += "(A;;0x" + (access | 0x000A0000u).ToString("X8") + ";;;SY)";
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

    private static SecurityIdentifier? TryGetProbeLogonSid(SafeAccessTokenHandle token)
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
            return null;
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

    private sealed class SafeServiceHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        internal SafeServiceHandle(IntPtr handle) : base(true) => SetHandle(handle);
        protected override bool ReleaseHandle() => CloseServiceHandle(handle);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ServiceStatusProcess
    {
        internal uint ServiceType;
        internal uint CurrentState;
        internal uint ControlsAccepted;
        internal uint Win32ExitCode;
        internal uint ServiceSpecificExitCode;
        internal uint CheckPoint;
        internal uint WaitHint;
        internal uint ProcessId;
        internal uint ServiceFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct LsaString { internal ushort Length; internal ushort MaximumLength; internal IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    private struct UnicodeString { internal ushort Length; internal ushort MaximumLength; internal IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    private struct LsaUnicodeString { internal ushort Length; internal ushort MaximumLength; internal IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    private struct ObjectAttributes
    {
        internal int Length;
        internal IntPtr RootDirectory;
        internal IntPtr ObjectName;
        internal uint Attributes;
        internal IntPtr SecurityDescriptor;
        internal IntPtr SecurityQualityOfService;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WtsSessionInfo
    {
        internal uint SessionId;
        internal IntPtr WinStationName;
        internal int State;
    }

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
    private struct UserInfo1003 { internal IntPtr usri1003_password; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct UserInfo1
    {
        [MarshalAs(UnmanagedType.LPWStr)] internal string? usri1_name;
        internal IntPtr usri1_password;
        internal uint usri1_password_age;
        internal uint usri1_priv;
        [MarshalAs(UnmanagedType.LPWStr)] internal string? usri1_home_dir;
        [MarshalAs(UnmanagedType.LPWStr)] internal string? usri1_comment;
        internal uint usri1_flags;
        [MarshalAs(UnmanagedType.LPWStr)] internal string? usri1_script_path;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct LocalGroupMembersInfo0 { internal IntPtr Sid; }

    [StructLayout(LayoutKind.Sequential)]
    private struct StartupInfoEx
    {
        internal PublicationAccessChecks.StartupInfo Startup;
        internal IntPtr AttributeList;
    }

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

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ProfileInfo
    {
        internal int Size;
        internal uint Flags;
        [MarshalAs(UnmanagedType.LPWStr)] internal string? UserName;
        [MarshalAs(UnmanagedType.LPWStr)] internal string? ProfilePath;
        [MarshalAs(UnmanagedType.LPWStr)] internal string? DefaultPath;
        [MarshalAs(UnmanagedType.LPWStr)] internal string? ServerName;
        [MarshalAs(UnmanagedType.LPWStr)] internal string? PolicyPath;
        internal IntPtr Profile;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenGroupsHeader { internal uint Count; internal PublicationAccessChecks.GroupInfo First; }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenPrivilegeInfo
    {
        internal PrivilegeChecks.PrivilegeLuid Luid;
        internal uint Attributes;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenPrivilegesHeader { internal uint Count; internal TokenPrivilegeInfo First; }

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

    [DllImport("advapi32.dll", EntryPoint = "LsaOpenPolicy", ExactSpelling = true, SetLastError = false)]
    private static extern uint LsaOpenPolicy(IntPtr systemName, ref ObjectAttributes attributes,
        uint desiredAccess, out IntPtr policy);

    [DllImport("advapi32.dll", EntryPoint = "LsaEnumerateAccountRights", ExactSpelling = true,
        SetLastError = false)]
    private static extern uint LsaEnumerateAccountRights(IntPtr policy, IntPtr accountSid,
        out IntPtr userRights, out uint count);

    [DllImport("advapi32.dll", EntryPoint = "LsaAddAccountRights", ExactSpelling = true,
        SetLastError = false)]
    private static extern uint LsaAddAccountRights(IntPtr policy, IntPtr accountSid,
        ref LsaUnicodeString userRights, uint count);

    [DllImport("advapi32.dll", EntryPoint = "LsaRemoveAccountRights", ExactSpelling = true,
        SetLastError = false)]
    private static extern uint LsaRemoveAccountRights(IntPtr policy, IntPtr accountSid,
        [MarshalAs(UnmanagedType.U1)] bool allRights, ref LsaUnicodeString userRights, uint count);

    [DllImport("advapi32.dll", EntryPoint = "LsaClose", ExactSpelling = true, SetLastError = false)]
    private static extern uint LsaClose(IntPtr policy);

    [DllImport("advapi32.dll", EntryPoint = "LsaFreeMemory", ExactSpelling = true, SetLastError = false)]
    private static extern uint LsaFreeMemory(IntPtr memory);

    [DllImport("advapi32.dll", SetLastError = false)]
    private static extern uint LsaNtStatusToWinError(uint status);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(SafeAccessTokenHandle token, int informationClass,
        IntPtr information, int informationLength, out int returnedLength);

    [DllImport("netapi32.dll", EntryPoint = "NetUserSetInfo", CharSet = CharSet.Unicode,
        ExactSpelling = true)]
    private static extern uint NetUserSetInfo(string? serverName, string userName, uint level,
        ref UserInfo1003 information, out uint parameterError);

    [DllImport("netapi32.dll", EntryPoint = "NetUserAdd", CharSet = CharSet.Unicode,
        ExactSpelling = true)]
    private static extern uint NetUserAdd(string? serverName, uint level, ref UserInfo1 information,
        out uint parameterError);

    [DllImport("netapi32.dll", EntryPoint = "NetUserEnum", CharSet = CharSet.Unicode,
        ExactSpelling = true)]
    private static extern uint NetUserEnum(string? serverName, uint level, uint filter, out IntPtr buffer,
        uint preferredMaximumLength, out uint entriesRead, out uint totalEntries, ref uint resumeHandle);

    [DllImport("netapi32.dll", EntryPoint = "NetLocalGroupAddMembers", CharSet = CharSet.Unicode,
        ExactSpelling = true)]
    private static extern int NetLocalGroupAddMembers(string? server, string group, int level,
        ref LocalGroupMembersInfo0 members, uint count);

    [DllImport("netapi32.dll", EntryPoint = "NetUserDel", CharSet = CharSet.Unicode,
        ExactSpelling = true)]
    private static extern uint NetUserDel(string? serverName, string userName);

    [DllImport("netapi32.dll", EntryPoint = "NetUserGetInfo", CharSet = CharSet.Unicode,
        ExactSpelling = true)]
    private static extern uint NetUserGetInfo(string? serverName, string userName, uint level,
        out IntPtr buffer);

    [DllImport("netapi32.dll", EntryPoint = "NetApiBufferFree", ExactSpelling = true)]
    private static extern uint NetApiBufferFree(IntPtr buffer);

    [DllImport("advapi32.dll", EntryPoint = "LogonUserExExW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LogonUserExExW(string userName, string? domain, IntPtr passwordPtr,
        uint logonType, uint logonProvider, IntPtr tokenGroups, out SafeAccessTokenHandle token,
        IntPtr logonSid, IntPtr profileBuffer, IntPtr profileLength, IntPtr quotaLimits);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeProcessHandle OpenProcess(uint desiredAccess,
        [MarshalAs(UnmanagedType.Bool)] bool inheritHandle, uint processId);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr process, uint desiredAccess,
        out SafeAccessTokenHandle token);

    [DllImport("advapi32.dll", EntryPoint = "ImpersonateLoggedOnUser", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ImpersonateLoggedOnUser(SafeAccessTokenHandle token);

    [DllImport("advapi32.dll", EntryPoint = "RevertToSelf", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RevertToSelf();

    [DllImport("advapi32.dll", EntryPoint = "OpenThreadToken", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool OpenThreadToken(IntPtr thread, uint desiredAccess,
        [MarshalAs(UnmanagedType.Bool)] bool openAsSelf, out SafeAccessTokenHandle token);

    [DllImport("kernel32.dll", EntryPoint = "GetCurrentThread", SetLastError = true)]
    private static extern IntPtr GetCurrentThread();

    [DllImport("userenv.dll", EntryPoint = "CreateEnvironmentBlock", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateEnvironmentBlock(out IntPtr environment,
        SafeAccessTokenHandle token, [MarshalAs(UnmanagedType.Bool)] bool inherit);

    [DllImport("userenv.dll", EntryPoint = "DestroyEnvironmentBlock", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyEnvironmentBlock(IntPtr environment);

    [DllImport("advapi32.dll", EntryPoint = "DuplicateTokenEx", SetLastError = true)]
    private static extern bool DuplicateTokenEx(SafeAccessTokenHandle existingToken, uint desiredAccess,
        IntPtr tokenAttributes, int impersonationLevel, int tokenType, out SafeAccessTokenHandle newToken);

    [DllImport("advapi32.dll", EntryPoint = "CreateRestrictedToken", SetLastError = true)]
    private static extern bool CreateRestrictedTokenProbe(SafeAccessTokenHandle token, uint flags,
        uint count, PublicationAccessChecks.GroupInfo[] disable, uint delete, IntPtr privileges,
        uint restrict, IntPtr groups, out SafeAccessTokenHandle user);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetTokenInformation(SafeAccessTokenHandle token, int informationClass,
        ref PublicationAccessChecks.GroupInfo information, int informationLength);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetTokenInformation(SafeAccessTokenHandle token, int informationClass,
        ref int information, int informationLength);

    [DllImport("advapi32.dll", EntryPoint = "CreateProcessAsUserW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern bool CreateProcessAsUser(SafeAccessTokenHandle token, string application,
        StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles,
        uint creationFlags, IntPtr environment, string currentDirectory,
        ref PublicationAccessChecks.StartupInfo startup,
        out PublicationAccessChecks.ProcessInformation process);

    [DllImport("advapi32.dll", EntryPoint = "CreateProcessAsUserW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern bool CreateProcessAsUserEx(SafeAccessTokenHandle token, string application,
        StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles,
        uint creationFlags, IntPtr environment, string currentDirectory, ref StartupInfoEx startup,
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

    [DllImport("user32.dll", EntryPoint = "OpenWindowStationW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern SafeWindowStationHandle OpenWindowStationW(string name,
        [MarshalAs(UnmanagedType.Bool)] bool inherit, uint desiredAccess);

    [DllImport("user32.dll", EntryPoint = "OpenDesktopW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern SafeDesktopHandle OpenDesktopW(string name, uint flags,
        [MarshalAs(UnmanagedType.Bool)] bool inherit, uint desiredAccess);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseWindowStation(IntPtr station);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseDesktop(IntPtr desktop);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint ResumeThread(SafeWaitHandle thread);

    [DllImport("kernel32.dll", EntryPoint = "SetHandleInformation", SetLastError = true)]
    private static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);

    [DllImport("kernel32.dll", EntryPoint = "InitializeProcThreadAttributeList", SetLastError = true)]
    private static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags,
        ref IntPtr size);

    [DllImport("kernel32.dll", EntryPoint = "UpdateProcThreadAttribute", SetLastError = true)]
    private static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute,
        IntPtr value, IntPtr size, IntPtr previous, IntPtr returned);

    [DllImport("kernel32.dll", EntryPoint = "DeleteProcThreadAttributeList", SetLastError = true)]
    private static extern void DeleteProcThreadAttributeList(IntPtr list);

    [DllImport("kernel32.dll", EntryPoint = "WaitForDebugEvent", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool WaitForDebugEvent(IntPtr debugEvent, uint milliseconds);

    [DllImport("kernel32.dll", EntryPoint = "ContinueDebugEvent", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool ContinueDebugEvent(uint processId, uint threadId, uint continueStatus);

    [DllImport("kernel32.dll", EntryPoint = "ReadProcessMemory", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool ReadProcessMemory(IntPtr process, IntPtr address, [Out] byte[] buffer,
        UIntPtr size, out UIntPtr bytesRead);

    [DllImport("kernel32.dll", EntryPoint = "WriteProcessMemory", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool WriteProcessMemory(IntPtr process, IntPtr address, [In] byte[] buffer,
        UIntPtr size, out UIntPtr bytesWritten);

    [DllImport("kernel32.dll", EntryPoint = "GetFinalPathNameByHandleW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern uint GetFinalPathNameByHandleW(IntPtr file, StringBuilder path,
        uint pathLength, uint flags);

    [DllImport("kernel32.dll", EntryPoint = "CloseHandle", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool CloseHandleNative(IntPtr handle);

    [DllImport("kernel32.dll", EntryPoint = "IsProcessInJob", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool IsProcessInJob(IntPtr process, IntPtr job,
        [MarshalAs(UnmanagedType.Bool)] out bool result);

    [DllImport("kernel32.dll", EntryPoint = "QueryInformationJobObject", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool QueryInformationJobObject(IntPtr job, int informationClass,
        ref uint information, uint informationLength, IntPtr returnLength);

    [DllImport("kernel32.dll", EntryPoint = "GetProcessMitigationPolicy", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool GetProcessMitigationPolicy(IntPtr process, int policy, ref uint buffer,
        UIntPtr bufferLength);

    [DllImport("ntdll.dll", EntryPoint = "NtQueryInformationProcess", ExactSpelling = true)]
    private static extern uint NtQueryInformationProcess(IntPtr process, int informationClass,
        IntPtr information, int informationLength, out uint returnLength);

    [DllImport("advapi32.dll", EntryPoint = "CreateProcessWithTokenW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern bool CreateProcessWithTokenW(SafeAccessTokenHandle token, uint logonFlags,
        string application, StringBuilder commandLine, uint creationFlags, IntPtr environment,
        string currentDirectory, ref PublicationAccessChecks.StartupInfo startup,
        out PublicationAccessChecks.ProcessInformation process);

    [DllImport("advapi32.dll", EntryPoint = "OpenSCManagerW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern IntPtr OpenSCManagerW(string? machineName, string? databaseName, uint desiredAccess);

    [DllImport("advapi32.dll", EntryPoint = "OpenServiceW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern IntPtr OpenServiceW(IntPtr manager, string serviceName, uint desiredAccess);

    [DllImport("advapi32.dll", EntryPoint = "QueryServiceStatusEx", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool QueryServiceStatusEx(SafeServiceHandle service, int informationLevel,
        out ServiceStatusProcess status, uint bufferSize, out uint bytesNeeded);

    [DllImport("advapi32.dll", EntryPoint = "QueryServiceConfigW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern bool QueryServiceConfigW(SafeServiceHandle service, IntPtr config,
        uint bufferSize, out uint bytesNeeded);

    [DllImport("advapi32.dll", EntryPoint = "CloseServiceHandle", ExactSpelling = true,
        SetLastError = true)]
    private static extern bool CloseServiceHandle(IntPtr service);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint index);

    [DllImport("advapi32.dll", SetLastError = false)]
    private static extern uint GetSecurityInfo(SafeHandle handle, uint objectType,
        uint securityInformation, out IntPtr owner, out IntPtr group, out IntPtr dacl,
        out IntPtr sacl, out IntPtr securityDescriptor);

    [DllImport("advapi32.dll", EntryPoint = "GetSecurityDescriptorLength", ExactSpelling = true,
        SetLastError = true)]
    private static extern uint GetSecurityDescriptorLength(IntPtr securityDescriptor);

    [DllImport("ntdll.dll", EntryPoint = "NtOpenDirectoryObject", ExactSpelling = true)]
    private static extern uint NtOpenDirectoryObject(out IntPtr directory, uint desiredAccess,
        ref ObjectAttributes attributes);

    [DllImport("ntdll.dll", EntryPoint = "NtClose", ExactSpelling = true)]
    private static extern uint NtClose(IntPtr handle);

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

    [DllImport("userenv.dll", EntryPoint = "LoadUserProfileW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LoadUserProfile(SafeAccessTokenHandle token, ref ProfileInfo profile);

    [DllImport("userenv.dll", EntryPoint = "UnloadUserProfile", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UnloadUserProfile(SafeAccessTokenHandle token, IntPtr profile);

    [DllImport("kernel32.dll", EntryPoint = "VirtualAllocEx", ExactSpelling = true, SetLastError = true)]
    private static extern IntPtr VirtualAllocEx(IntPtr process, IntPtr address, UIntPtr size,
        uint allocationType, uint protection);

    [DllImport("kernel32.dll", EntryPoint = "VirtualFreeEx", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool VirtualFreeEx(IntPtr process, IntPtr address, UIntPtr size, uint freeType);

    [DllImport("kernel32.dll", EntryPoint = "CreateRemoteThread", ExactSpelling = true, SetLastError = true)]
    private static extern IntPtr CreateRemoteThread(IntPtr process, IntPtr threadAttributes, UIntPtr stackSize,
        IntPtr startAddress, IntPtr parameter, uint creationFlags, out uint threadId);

    [DllImport("kernel32.dll", EntryPoint = "GetModuleHandleW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern IntPtr GetModuleHandleW(string moduleName);

    [DllImport("kernel32.dll", EntryPoint = "GetProcAddress", CharSet = CharSet.Ansi,
        ExactSpelling = true, SetLastError = true)]
    private static extern IntPtr GetProcAddress(IntPtr module, string procedureName);

    [DllImport("kernel32.dll", EntryPoint = "DuplicateHandle", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DuplicateHandle(IntPtr sourceProcess, IntPtr sourceHandle,
        IntPtr targetProcess, out IntPtr targetHandle, uint desiredAccess,
        [MarshalAs(UnmanagedType.Bool)] bool inheritHandle, uint options);

    [DllImport("kernel32.dll", EntryPoint = "ProcessIdToSessionId", ExactSpelling = true,
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ProcessIdToSessionId(uint processId, out uint sessionId);

    [DllImport("advapi32.dll", EntryPoint = "AllocateLocallyUniqueId", ExactSpelling = true,
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AllocateLocallyUniqueId(out PrivilegeChecks.PrivilegeLuid luid);

    [DllImport("user32.dll", EntryPoint = "GetUserObjectInformationW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetUserObjectInformationW(IntPtr handle, int informationClass,
        IntPtr information, uint informationLength, out uint requiredLength);

    [DllImport("kernel32.dll", EntryPoint = "WTSGetActiveConsoleSessionId", ExactSpelling = true)]
    private static extern uint WTSGetActiveConsoleSessionId();

    [DllImport("wtsapi32.dll", EntryPoint = "WTSEnumerateSessionsW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSEnumerateSessionsW(IntPtr server, uint reserved, uint version,
        out IntPtr sessions, out int count);

    [DllImport("wtsapi32.dll", EntryPoint = "WTSFreeMemory", ExactSpelling = true)]
    private static extern void WTSFreeMemory(IntPtr memory);

    [DllImport("advapi32.dll", EntryPoint = "LookupPrivilegeNameW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LookupPrivilegeNameW(string? systemName,
        ref PrivilegeChecks.PrivilegeLuid luid, StringBuilder? name, ref uint nameLength);

    [DllImport("kernel32.dll", EntryPoint = "LocalFree")]
    private static extern IntPtr LocalFreeNative(IntPtr memory);
}
