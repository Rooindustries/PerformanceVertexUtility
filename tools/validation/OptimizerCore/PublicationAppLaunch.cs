using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Threading;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;
using RooIndustries.Storage;

internal sealed record PublicationTokenFacts(string UserSid, bool IsElevated, uint IntegrityRid,
    int LogonHigh, uint LogonLow, int ElevationType, bool AdminsDenyOnly, bool HasTcb, bool HasAssignPrimary);

internal sealed record PublicationHarnessLaunch(string Runtime, string Folder, string Worker, string LogonSid,
    uint Session, Dictionary<string, string> Variables);

internal sealed record PublicationHarnessResult(int? ExitCode, string[] Failures);

internal sealed record PublicationAppRequest(string Runtime, string Input, string Save, string Ready, string Go,
    string Error);

internal sealed record PublicationAppStart(int ProcessId, PublicationTokenFacts? Launcher, string? Error);

internal sealed record PublicationSquatRequest(string Runtime, string Marker, string OwnerSid, string Ready, long Token);

internal sealed record PublicationSquatStart(long Handle, string? Error);

internal sealed class PublicationAppLaunch : IDisposable
{
    private const string LaunchFile = "launch.json";
    private const string OutputFile = "harness.log";
    private const string ResultFile = "result.json";
    private const string AppRequestFile = "app-request.json";
    private const string AppStartFile = "app-start.json";
    private const string SquatRequestFile = "squat-request.json";
    private const string SquatStartFile = "squat-start.json";
    private static readonly TimeSpan HarnessLimit = TimeSpan.FromMinutes(25);
    private const string TaskLimit = "PT30M";
    private static readonly TimeSpan RunnerLimit = TimeSpan.FromMinutes(35);

    private readonly string control;
    private readonly string runtime;
    private readonly string inputPath;
    private readonly string savePath;
    private readonly string readyPath;
    private readonly string goPath;
    private readonly string errorPath;
    private readonly string stderrPath;
    private SafeProcessHandle? process;
    private IDisposable? job;
    private Stopwatch? started;

    internal PublicationAppLaunch(string control, string runtime, string inputPath, string savePath,
        string readyPath, string goPath, string errorPath)
    {
        this.control = control;
        this.runtime = runtime;
        this.inputPath = inputPath;
        this.savePath = savePath;
        this.readyPath = readyPath;
        this.goPath = goPath;
        this.errorPath = errorPath;
        stderrPath = errorPath + ".stderr";
    }

    internal SafeProcessHandle Process => process ??
        throw new InvalidOperationException("The publication app child has not started.");

    internal PublicationTokenFacts Start()
    {
        started = Stopwatch.StartNew();
        var reply = Path.Combine(control, AppStartFile);
        WriteResult(Path.Combine(control, AppRequestFile),
            new PublicationAppRequest(runtime, inputPath, savePath, readyPath, goPath, errorPath));
        while (!File.Exists(reply))
        {
            if (started.Elapsed >= TimeSpan.FromSeconds(60))
                throw new TimeoutException("The SYSTEM launcher did not answer the app start request in 60 seconds.");
            Thread.Sleep(50);
        }
        var answer = JsonSerializer.Deserialize<PublicationAppStart>(File.ReadAllText(reply));
        var launcher = answer?.Launcher ?? throw new InvalidOperationException(
            "The SYSTEM launcher did not start the app save child: " + (answer?.Error ?? "empty reply") + ".");
        var opened = OpenProcess(0x00101101, false, answer.ProcessId);
        if (opened.IsInvalid) throw Failure("OpenProcess(app save child)", Marshal.GetLastWin32Error());
        process = opened;
        job = OwnJob(process);
        return launcher;
    }

    internal static SafeProcessHandle StartSquatter(string control, PublicationSquatRequest request)
    {
        var clock = Stopwatch.StartNew();
        var reply = Path.Combine(control, SquatStartFile);
        WriteResult(Path.Combine(control, SquatRequestFile), request);
        while (!File.Exists(reply))
        {
            if (clock.Elapsed >= TimeSpan.FromSeconds(60))
                throw new TimeoutException("The SYSTEM launcher did not answer the squatter start request in 60 seconds.");
            Thread.Sleep(50);
        }
        var answer = JsonSerializer.Deserialize<PublicationSquatStart>(File.ReadAllText(reply));
        if (answer is null || answer.Handle == 0)
            throw new InvalidOperationException("The SYSTEM launcher did not start the squatter: " +
                (answer?.Error ?? "empty reply") + ".");
        return new SafeProcessHandle(new IntPtr(answer.Handle), true);
    }

    internal PublicationTokenFacts WaitForReady(TimeSpan timeout)
    {
        var clock = started ?? throw new InvalidOperationException("The publication app child has not started.");
        while (!File.Exists(readyPath))
        {
            if (Exited(Process, "app save child before ready")) throw ChildFailure("exited before ready");
            if (clock.Elapsed >= timeout)
                throw ChildFailure("did not become ready within " + timeout.TotalSeconds.ToString("0") + " seconds");
            Thread.Sleep(50);
        }
        var facts = JsonSerializer.Deserialize<PublicationTokenFacts>(File.ReadAllText(readyPath)) ??
            throw ChildFailure("returned no token facts");
        if (Exited(Process, "app save child after ready")) throw ChildFailure("exited after ready");
        return facts;
    }

    internal static bool Exited(SafeProcessHandle process, string what, uint milliseconds = 0)
    {
        var wait = PublicationAccessChecks.WaitForSingleObject(process.DangerousGetHandle(), milliseconds);
        if (wait == 0x102) return false;
        if (wait != 0) throw Failure("WaitForSingleObject(" + what + ")", Marshal.GetLastWin32Error());
        return true;
    }

    private InvalidOperationException ChildFailure(string what)
    {
        var handle = Process.DangerousGetHandle();
        var wait = PublicationAccessChecks.WaitForSingleObject(handle, 0);
        var state = wait == 0x102 ? "still running"
            : wait != 0 ? "WaitForSingleObject failed with Win32 " + Marshal.GetLastWin32Error()
            : PublicationAccessChecks.GetExitCodeProcess(handle, out var code) ? "exit code 0x" + code.ToString("X8")
            : "GetExitCodeProcess failed with Win32 " + Marshal.GetLastWin32Error();
        return new InvalidOperationException("The publication app save child " + what + " (" + state +
            "). stderr: " + ReadShared(stderrPath) + " Error file: " + ReadShared(errorPath));
    }

    private static string ReadShared(string path)
    {
        if (!File.Exists(path)) return "(none)";
        try
        {
            using var reader = new StreamReader(new FileStream(path, FileMode.Open, FileAccess.Read,
                FileShare.ReadWrite | FileShare.Delete));
            return reader.ReadToEnd().Trim();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return "(unreadable: " + error.Message + ")";
        }
    }

    private static SafeAccessTokenHandle DuplicatePrimary(SafeAccessTokenHandle source)
    {
        if (!DuplicateTokenEx(source, 0x18B, IntPtr.Zero, 2, 1, out var token))
            throw Failure("DuplicateTokenEx", Marshal.GetLastWin32Error());
        if (!token.IsInvalid) return token;
        token.Dispose();
        throw new InvalidOperationException("DuplicateTokenEx returned an invalid token.");
    }

    private static void SetSession(SafeAccessTokenHandle token, int session, string role)
    {
        using (new PrivilegeScope("Set the " + role + " token session", "SeTcbPrivilege"))
        {
            if (!SetTokenInformation(token, 12, ref session, 4))
                throw Failure("SetTokenInformation(TokenSessionId)", Marshal.GetLastWin32Error());
        }
        var actual = ReadTokenValue<int>(token, 12, "TokenSessionId");
        if (actual != session)
            throw new InvalidOperationException("The " + role + " token is in session " + actual + ", not " +
                session + ".");
    }

    private static (SafeProcessHandle Process, IDisposable Job) StartInJob(SafeAccessTokenHandle token,
        (string Executable, string Arguments, string CommandLine) command, string directory, string outputPath,
        IntPtr environment, SafeHandle? inherited, string station = "winsta0\\default")
    {
        var commandLine = new StringBuilder(command.CommandLine);
        var desktop = Marshal.StringToHGlobalUni(station);
        var attributeList = IntPtr.Zero;
        var handleList = IntPtr.Zero;
        var attributesInitialized = false;
        SafeProcessHandle? process = null;
        SafeWaitHandle? thread = null;
        IDisposable? job = null;
        Exception? failure = null;
        try
        {
            using var output = File.OpenHandle(outputPath, FileMode.CreateNew, FileAccess.Write, FileShare.ReadWrite);
            var outputHandle = output.DangerousGetHandle();
            if (!SetHandleInformation(outputHandle, 1, 1))
                throw Failure("SetHandleInformation(output)", Marshal.GetLastWin32Error());
            if (inherited is not null && !SetHandleInformation(inherited.DangerousGetHandle(), 1, 1))
                throw Failure("SetHandleInformation(inherited)", Marshal.GetLastWin32Error());
            var attributeSize = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref attributeSize);
            if (attributeSize == IntPtr.Zero)
                throw Failure("InitializeProcThreadAttributeList(size)", Marshal.GetLastWin32Error());
            attributeList = Marshal.AllocHGlobal(attributeSize);
            if (!InitializeProcThreadAttributeList(attributeList, 1, 0, ref attributeSize))
                throw Failure("InitializeProcThreadAttributeList", Marshal.GetLastWin32Error());
            attributesInitialized = true;
            IntPtr[] handles = inherited is null ? [outputHandle] : [outputHandle, inherited.DangerousGetHandle()];
            handleList = Marshal.AllocHGlobal(IntPtr.Size * handles.Length);
            Marshal.Copy(handles, 0, handleList, handles.Length);
            if (!UpdateProcThreadAttribute(attributeList, 0, new IntPtr(0x20002), handleList,
                new IntPtr(IntPtr.Size * handles.Length), IntPtr.Zero, IntPtr.Zero))
                throw Failure("UpdateProcThreadAttribute(handle list)", Marshal.GetLastWin32Error());
            var startup = new StartupInfoEx
            {
                Startup = new PublicationAccessChecks.StartupInfo
                {
                    Size = (uint)Marshal.SizeOf<StartupInfoEx>(),
                    Desktop = desktop,
                    Flags = 0x100,
                    StdOutput = outputHandle,
                    StdError = outputHandle
                },
                AttributeList = attributeList
            };
            var privilege = new PrivilegeScope("Create a validation child",
                "SeAssignPrimaryTokenPrivilege", "SeIncreaseQuotaPrivilege");
            try
            {
                PublicationAccessChecks.ProcessInformation info;
                bool created;
                int createError;
                try
                {
                    created = CreateProcessAsUserEx(token, command.Executable, commandLine, IntPtr.Zero,
                        IntPtr.Zero, true, 0x08000004 | 0x00080000 | (environment == IntPtr.Zero ? 0u : 0x400u),
                        environment, directory, ref startup, out info);
                    createError = created ? 0 : Marshal.GetLastWin32Error();
                }
                finally { output.Dispose(); }
                if (!created) throw Failure("CreateProcessAsUserW", createError);
                process = new SafeProcessHandle(info.Process, true);
                thread = new SafeWaitHandle(info.Thread, true);
                job = OwnJob(process);
            }
            catch (Exception error) { failure = error; }
            try { privilege.Dispose(); }
            catch (Exception error) { failure = CombineFailure(failure, error); }
            if (failure is null && ResumeThread(thread!) == uint.MaxValue)
                failure = Failure("ResumeThread", Marshal.GetLastWin32Error());
        }
        catch (Exception error) { failure = CombineFailure(failure, error); }
        finally
        {
            if (attributesInitialized) DeleteProcThreadAttributeList(attributeList);
            Marshal.FreeHGlobal(attributeList);
            Marshal.FreeHGlobal(handleList);
            Marshal.FreeHGlobal(desktop);
        }
        if (inherited is not null && !SetHandleInformation(inherited.DangerousGetHandle(), 1, 0))
            failure = CombineFailure(failure, Failure("SetHandleInformation(inherited)", Marshal.GetLastWin32Error()));
        failure = DisposeOwned(failure, thread);
        if (failure is null) return (process!, job!);
        failure = DisposeOwned(failure, job);
        throw DisposeOwned(failure, process)!;
    }

    internal static PublicationTokenFacts ReadCurrentTokenFacts()
    {
        using var identity = WindowsIdentity.GetCurrent(TokenAccessLevels.Query);
        return ReadTokenFacts(identity.AccessToken);
    }

    internal static PublicationTokenFacts ReadTokenFacts(SafeAccessTokenHandle token)
    {
        var user = ReadTokenBuffer(token, 1, "TokenUser",
            buffer => new SecurityIdentifier(Marshal.PtrToStructure<PublicationAccessChecks.GroupInfo>(buffer).Sid));
        var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        var privileges = ReadPrivilegeNames(token);
        var statistics = ReadTokenValue<TokenStatistics>(token, 10, "TokenStatistics");
        return new PublicationTokenFacts(user.Value, ReadTokenValue<TokenElevation>(token, 20, "TokenElevation").Value != 0,
            ReadIntegrityRid(token), statistics.AuthenticationId.High, statistics.AuthenticationId.Low,
            ReadTokenValue<int>(token, 18, "TokenElevationType"),
            ReadGroups(token).Any(group => group.Sid == admins && (group.Attributes & 0x10) != 0),
            privileges.Contains("SeTcbPrivilege"), privileges.Contains("SeAssignPrimaryTokenPrivilege"));
    }

    internal static SafeAccessTokenHandle StandardUser(string inherited)
    {
        using var identity = WindowsIdentity.GetCurrent(TokenAccessLevels.Query);
        var type = ReadTokenValue<int>(identity.AccessToken, 18, "TokenElevationType");
        if (type == 1)
            throw new InvalidOperationException("The process token has no linked limited token; the publication " +
                "checks need the per-run admin harness.");
        if (type != 2)
            throw new InvalidOperationException("The process token is not the full half of a split admin token " +
                "(elevation type " + type + ").");
        var linked = new SafeAccessTokenHandle(nint.Parse(inherited));
        try
        {
            RequireLimited(linked, "linked");
            return linked;
        }
        catch
        {
            linked.Dispose();
            throw;
        }
    }

    private static SafeAccessTokenHandle LinkedToken(SafeAccessTokenHandle token, string half)
    {
        var buffer = Marshal.AllocHGlobal(IntPtr.Size);
        SafeAccessTokenHandle? linked = null;
        try
        {
            using (new PrivilegeScope("Read the linked " + half + " token", "SeTcbPrivilege"))
            {
                if (!GetTokenInformation(token, 19, buffer, IntPtr.Size, out _))
                    throw Failure("GetTokenInformation(TokenLinkedToken)", Marshal.GetLastWin32Error());
                linked = new SafeAccessTokenHandle(Marshal.ReadIntPtr(buffer));
            }
            if (linked.IsInvalid) throw new InvalidOperationException("The linked " + half + " token is missing.");
            var type = ReadTokenValue<int>(linked, 8, "TokenType");
            if (type != 1)
                throw new InvalidOperationException("The linked " + half + " token is not a primary token " +
                    "(token type " + type + ").");
            return linked;
        }
        catch
        {
            linked?.Dispose();
            throw;
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    internal static void RequireLimited(SafeAccessTokenHandle token, string role)
    {
        var type = ReadTokenValue<int>(token, 18, "TokenElevationType");
        if (type != 3)
            throw new InvalidOperationException("The " + role + " token is not a limited token (elevation type " +
                type + ").");
        if (ReadTokenValue<TokenElevation>(token, 20, "TokenElevation").Value != 0)
            throw new InvalidOperationException("The " + role + " token is elevated.");
        var integrity = ReadIntegrityRid(token);
        if (integrity != 0x2000)
            throw new InvalidOperationException("The " + role + " token does not have medium integrity (0x" +
                integrity.ToString("X4") + ").");
    }

    internal static int Launch(string control)
    {
        var failures = new List<string>();
        int? exitCode = null;
        PerRunAdmin? admin = null;
        SafeAccessTokenHandle? logon = null;
        var profile = IntPtr.Zero;
        SafeProcessHandle? harness = null;
        IDisposable? harnessJob = null;
        SafeProcessHandle? appProcess = null;
        IDisposable? appJob = null;
        SafeProcessHandle? squatProcess = null;
        IDisposable? squatJob = null;
        try
        {
            using (var identity = WindowsIdentity.GetCurrent(TokenAccessLevels.Query))
            {
                if (!identity.IsSystem)
                    throw new InvalidOperationException("The publication launcher is not running as SYSTEM.");
            }
            var launch = JsonSerializer.Deserialize<PublicationHarnessLaunch>(
                File.ReadAllText(Path.Combine(control, LaunchFile))) ??
                throw new InvalidOperationException("The publication launch file is empty.");
            var session = WTSGetActiveConsoleSessionId();
            if (session == uint.MaxValue)
                throw new InvalidOperationException("No console session is active, so the harness has no session.");
            if (session != launch.Session)
                throw new InvalidOperationException("The console session is " + session + ", not the runner's " +
                    "session " + launch.Session + ".");
            var logonSid = new SecurityIdentifier(launch.LogonSid);
            admin = PerRunAdmin.Create();
            logon = PublicationAccessChecks.Logon(admin.Name, admin.Password, logonSid);
            var type = ReadTokenValue<int>(logon, 18, "TokenElevationType");
            if (type != 3)
                throw new InvalidOperationException("The per-run admin logon is not a limited token (elevation " +
                    "type " + type + ").");
            if (GetLogonSid(logon) != logonSid)
                throw new InvalidOperationException("The per-run admin logon does not carry the control-folder logon SID.");
            var info = new ProfileInfo { Size = Marshal.SizeOf<ProfileInfo>(), Flags = 1, UserName = admin.Name };
            using (new PrivilegeScope("Load the per-run admin profile", "SeRestorePrivilege", "SeBackupPrivilege"))
            {
                if (!LoadUserProfile(logon, ref info)) throw Failure("LoadUserProfileW", Marshal.GetLastWin32Error());
                profile = info.Profile;
            }
            if (profile == IntPtr.Zero)
                throw new InvalidOperationException("LoadUserProfileW returned no profile handle.");
            using var full = LinkedToken(logon, "full");
            var fullType = ReadTokenValue<int>(full, 18, "TokenElevationType");
            if (fullType != 2)
                throw new InvalidOperationException("The linked full token is not the elevated half (elevation " +
                    "type " + fullType + ").");
            using var token = DuplicatePrimary(full);
            SetSession(token, checked((int)session), "harness");
            var environment = HarnessEnvironment(token, launch.Variables);
            try
            {
                (harness, harnessJob) = StartInJob(token, PublicationAccessChecks.ValidationCommand(launch.Runtime,
                    "--publication-access-run", launch.Folder, launch.Worker, control,
                    logon.DangerousGetHandle().ToString()), launch.Runtime, Path.Combine(control, OutputFile),
                    environment, logon);
                var running = Stopwatch.StartNew();
                var request = Path.Combine(control, AppRequestFile);
                var reply = Path.Combine(control, AppStartFile);
                var squatRequest = Path.Combine(control, SquatRequestFile);
                var squatReply = Path.Combine(control, SquatStartFile);
                while (!Exited(harness, "harness", 100) && running.Elapsed < HarnessLimit)
                {
                    if (!File.Exists(squatReply) && File.Exists(squatRequest))
                    {
                        PublicationSquatStart squat;
                        try
                        {
                            var asked = JsonSerializer.Deserialize<PublicationSquatRequest>(
                                File.ReadAllText(squatRequest)) ??
                                throw new InvalidOperationException("The squatter start request is empty.");
                            if (!DuplicateHandle(harness.DangerousGetHandle(), new IntPtr(asked.Token),
                                GetCurrentProcess(), out var held, 0, false, 2))
                                throw Failure("DuplicateHandle(squatter token)", Marshal.GetLastWin32Error());
                            using var squatLogon = new SafeAccessTokenHandle(held);
                            using var squatToken = DuplicatePrimary(squatLogon);
                            SetSession(squatToken, 0, "squatter");
                            var squatEnvironment = HarnessEnvironment(squatToken, new());
                            try
                            {
                                (squatProcess, squatJob) = StartInJob(squatToken,
                                    PublicationAccessChecks.ValidationCommand(asked.Runtime,
                                    "--publication-squat-child", asked.Marker, asked.OwnerSid, asked.Ready),
                                    asked.Runtime, asked.Ready + ".stderr", squatEnvironment, null, "");
                            }
                            finally { Marshal.FreeHGlobal(squatEnvironment); }
                            if (!DuplicateHandle(GetCurrentProcess(), squatProcess.DangerousGetHandle(),
                                harness.DangerousGetHandle(), out var shared, 0x00101001, false, 0))
                                throw Failure("DuplicateHandle(squatter)", Marshal.GetLastWin32Error());
                            squat = new PublicationSquatStart(shared.ToInt64(), null);
                        }
                        catch (Exception error) { squat = new PublicationSquatStart(0, PerRunAdmin.Describe(error)); }
                        WriteResult(squatReply, squat);
                    }
                    if (File.Exists(reply) || !File.Exists(request)) continue;
                    PublicationAppStart answer;
                    try
                    {
                        var app = JsonSerializer.Deserialize<PublicationAppRequest>(File.ReadAllText(request)) ??
                            throw new InvalidOperationException("The app start request is empty.");
                        using var appToken = DuplicatePrimary(logon);
                        SetSession(appToken, checked((int)session), "app child");
                        var facts = ReadCurrentTokenFacts();
                        (appProcess, appJob) = StartInJob(appToken, PublicationAccessChecks.ValidationCommand(
                            app.Runtime, "--publication-app-save-child", app.Input, app.Save, app.Ready, app.Go,
                            app.Error), app.Runtime, app.Error + ".stderr", environment, null);
                        answer = new PublicationAppStart(GetProcessId(appProcess), facts, null);
                    }
                    catch (Exception error) { answer = new PublicationAppStart(0, null, PerRunAdmin.Describe(error)); }
                    WriteResult(reply, answer);
                }
            }
            finally { Marshal.FreeHGlobal(environment); }
            if (!Exited(harness, "harness"))
                throw new TimeoutException("The harness did not finish within " + HarnessLimit.TotalMinutes +
                    " minutes.");
            if (!PublicationAccessChecks.GetExitCodeProcess(harness.DangerousGetHandle(), out var code))
                throw Failure("GetExitCodeProcess(harness)", Marshal.GetLastWin32Error());
            exitCode = unchecked((int)code);
        }
        catch (Exception error) { failures.Add(PerRunAdmin.Describe(error)); }
        PerRunAdmin.Step(failures, "harness", () =>
        {
            if (CloseJob(harnessJob, harness, "harness") is { } failure) throw failure;
        });
        PerRunAdmin.Step(failures, "app child", () =>
        {
            if (CloseJob(appJob, appProcess, "app child") is { } failure) throw failure;
        });
        PerRunAdmin.Step(failures, "squatter", () =>
        {
            if (CloseJob(squatJob, squatProcess, "squatter") is { } failure) throw failure;
        });
        if (profile != IntPtr.Zero)
            PerRunAdmin.Step(failures, "profile unload", () =>
            {
                using (new PrivilegeScope("Unload the per-run admin profile", "SeRestorePrivilege",
                    "SeBackupPrivilege"))
                {
                    if (!UnloadUserProfile(logon!, profile))
                        throw Failure("UnloadUserProfile", Marshal.GetLastWin32Error());
                }
            });
        logon?.Dispose();
        if (admin is not null) PerRunAdmin.Step(failures, "per-run admin", admin.Dispose);
        WriteResult(Path.Combine(control, ResultFile), new PublicationHarnessResult(exitCode, failures.ToArray()));
        return exitCode == 0 && failures.Count == 0 ? 0 : 1;
    }

    private static IntPtr HarnessEnvironment(SafeAccessTokenHandle token, Dictionary<string, string> variables)
    {
        if (!CreateEnvironmentBlock(out var block, token, false))
            throw Failure("CreateEnvironmentBlock", Marshal.GetLastWin32Error());
        var merged = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        Exception? failure = null;
        try
        {
            for (var entry = block; Marshal.PtrToStringUni(entry) is { Length: > 0 } text;
                entry = IntPtr.Add(entry, (text.Length + 1) * 2))
            {
                var split = text.IndexOf('=', 1);
                merged[text[..split]] = text[(split + 1)..];
            }
        }
        catch (Exception error) { failure = error; }
        if (!DestroyEnvironmentBlock(block))
            failure = CombineFailure(failure, Failure("DestroyEnvironmentBlock", Marshal.GetLastWin32Error()));
        if (failure is not null) throw failure;
        foreach (var (name, value) in variables) merged[name] = value;
        return Marshal.StringToHGlobalUni(string.Concat(merged.Select(pair => pair.Key + "=" + pair.Value + "\0")));
    }

    internal static uint CurrentSession() =>
        ProcessIdToSessionId(checked((uint)Environment.ProcessId), out var session)
            ? session
            : throw Failure("ProcessIdToSessionId", Marshal.GetLastWin32Error());

    internal static void RemoveWindowAces(SecurityIdentifier sid)
    {
        var (station, desktop) = OpenWindowObjects();
        using (station)
        using (desktop)
        {
            StripAllowAces(station, "WinSta0", sid);
            StripAllowAces(desktop, "Default", sid);
        }
    }

    private static void StripAllowAces(SafeHandle handle, string name, SecurityIdentifier sid)
    {
        var acl = ReadWindowDacl(handle, name).DiscretionaryAcl;
        if (acl is null || !AllowAces(acl, sid).Any()) return;
        for (var index = acl.Count - 1; index >= 0; index--)
            if (acl[index] is CommonAce { AceQualifier: AceQualifier.AccessAllowed } ace && ace.SecurityIdentifier == sid)
                acl.RemoveAce(index);
        WriteWindowDacl(handle, name, acl);
        if (AllowAces(ReadWindowDacl(handle, name).DiscretionaryAcl, sid).Any())
            throw new InvalidOperationException("The " + name + " DACL still allows the marked logon SID after " +
                "SetSecurityInfo.");
    }

    private static IEnumerable<CommonAce> AllowAces(RawAcl? acl, SecurityIdentifier sid) =>
        acl?.Cast<GenericAce>().OfType<CommonAce>().Where(ace =>
            ace.AceQualifier == AceQualifier.AccessAllowed && ace.SecurityIdentifier == sid) ?? [];

    private static (SafeWindowStationHandle Station, SafeDesktopHandle Desktop) OpenWindowObjects()
    {
        var current = GetProcessWindowStation();
        if (current == IntPtr.Zero) throw Failure("GetProcessWindowStation", Marshal.GetLastWin32Error());
        if (!string.Equals(ReadUserObjectName(current), "WinSta0", StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("The runner is not on the interactive window station WinSta0, so " +
                "no window access was changed.");
        var station = OpenWindowStationW("WinSta0", false, 0x00060000);
        if (station.IsInvalid)
        {
            var error = Marshal.GetLastWin32Error();
            station.Dispose();
            throw Failure("OpenWindowStationW(WinSta0)", error);
        }
        var desktop = OpenDesktopW("Default", 0, false, 0x00060000);
        if (!desktop.IsInvalid) return (station, desktop);
        var desktopError = Marshal.GetLastWin32Error();
        desktop.Dispose();
        station.Dispose();
        throw Failure("OpenDesktopW(Default)", desktopError);
    }

    private static string ReadUserObjectName(IntPtr handle)
    {
        if (!GetUserObjectInformationW(handle, 2, IntPtr.Zero, 0, out var required))
        {
            var error = Marshal.GetLastWin32Error();
            if (error != 122) throw Failure("GetUserObjectInformationW(UOI_NAME size)", error);
        }
        if (required < sizeof(char) || required > 65536)
            throw new InvalidOperationException("GetUserObjectInformationW(UOI_NAME) returned an invalid size.");
        var buffer = Marshal.AllocHGlobal(checked((int)required));
        try
        {
            if (!GetUserObjectInformationW(handle, 2, buffer, required, out _))
                throw Failure("GetUserObjectInformationW(UOI_NAME)", Marshal.GetLastWin32Error());
            return Marshal.PtrToStringUni(buffer) ?? "";
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static RawSecurityDescriptor ReadWindowDacl(SafeHandle handle, string name)
    {
        var error = GetSecurityInfo(handle, 7, 0x4, out _, out _, out _, out _, out var descriptor);
        try
        {
            if (error != 0) throw Failure("GetSecurityInfo(" + name + " DACL)", unchecked((int)error));
            if (descriptor == IntPtr.Zero)
                throw new InvalidOperationException("GetSecurityInfo(" + name + " DACL) returned no descriptor.");
            var length = GetSecurityDescriptorLength(descriptor);
            if (length == 0)
                throw Failure("GetSecurityDescriptorLength(" + name + ")", Marshal.GetLastWin32Error());
            var binary = new byte[checked((int)length)];
            Marshal.Copy(descriptor, binary, 0, binary.Length);
            return new RawSecurityDescriptor(binary, 0);
        }
        finally { if (descriptor != IntPtr.Zero) PublicationAccessChecks.LocalFree(descriptor); }
    }

    private static void WriteWindowDacl(SafeHandle handle, string name, RawAcl acl)
    {
        var binary = new byte[acl.BinaryLength];
        acl.GetBinaryForm(binary, 0);
        var buffer = Marshal.AllocHGlobal(binary.Length);
        try
        {
            Marshal.Copy(binary, 0, buffer, binary.Length);
            var error = SetSecurityInfo(handle, 7, 0x4, IntPtr.Zero, IntPtr.Zero, buffer, IntPtr.Zero);
            if (error != 0) throw Failure("SetSecurityInfo(" + name + " DACL)", unchecked((int)error));
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static IDisposable OwnJob(SafeProcessHandle process)
    {
        try { return ProcessJob.OwnRead(process); }
        catch (Exception error)
        {
            var handle = process.DangerousGetHandle();
            if (!PublicationAccessChecks.TerminateProcess(handle, 1))
                throw new AggregateException(error,
                    Failure("TerminateProcess(validation child)", Marshal.GetLastWin32Error()));
            if (PublicationAccessChecks.WaitForSingleObject(handle, uint.MaxValue) != 0)
                throw new AggregateException(error,
                    Failure("WaitForSingleObject(terminated validation child)", Marshal.GetLastWin32Error()));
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

    private static SecurityIdentifier GetLogonSid(SafeAccessTokenHandle token) =>
        ReadGroups(token).FirstOrDefault(group => (group.Attributes & 0xc0000000) == 0xc0000000).Sid ??
        throw new InvalidOperationException("The token has no logon SID.");

    private static List<(SecurityIdentifier Sid, uint Attributes)> ReadGroups(SafeAccessTokenHandle token) =>
        ReadTokenBuffer(token, 2, "TokenGroups", buffer =>
        {
            var offset = Marshal.OffsetOf<TokenGroupsHeader>(nameof(TokenGroupsHeader.First)).ToInt32();
            var size = Marshal.SizeOf<PublicationAccessChecks.GroupInfo>();
            return Enumerable.Range(0, Marshal.ReadInt32(buffer))
                .Select(index => Marshal.PtrToStructure<PublicationAccessChecks.GroupInfo>(
                    IntPtr.Add(buffer, offset + index * size)))
                .Select(entry => (new SecurityIdentifier(entry.Sid), entry.Attributes)).ToList();
        });

    private static HashSet<string> ReadPrivilegeNames(SafeAccessTokenHandle token) =>
        ReadTokenBuffer(token, 3, "TokenPrivileges", buffer =>
        {
            var offset = Marshal.OffsetOf<TokenPrivilegesHeader>(nameof(TokenPrivilegesHeader.First)).ToInt32();
            var size = Marshal.SizeOf<TokenPrivilegeInfo>();
            return Enumerable.Range(0, Marshal.ReadInt32(buffer))
                .Select(index => LookupPrivilegeName(Marshal.PtrToStructure<TokenPrivilegeInfo>(
                    IntPtr.Add(buffer, offset + index * size)).Luid))
                .ToHashSet(StringComparer.OrdinalIgnoreCase);
        });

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

    private static T ReadTokenBuffer<T>(SafeAccessTokenHandle token, int informationClass, string name,
        Func<IntPtr, T> read)
    {
        var size = GetTokenInfoSize(token, informationClass, name);
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            if (!GetTokenInformation(token, informationClass, buffer, size, out _))
                throw Failure("GetTokenInformation(" + name + ")", Marshal.GetLastWin32Error());
            return read(buffer);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static uint ReadIntegrityRid(SafeAccessTokenHandle token) =>
        ReadTokenBuffer(token, 25, "TokenIntegrityLevel", buffer =>
        {
            var label = Marshal.PtrToStructure<PublicationAccessChecks.GroupInfo>(buffer);
            var count = GetSidSubAuthorityCount(label.Sid);
            if (count == IntPtr.Zero) throw Failure("GetSidSubAuthorityCount", Marshal.GetLastWin32Error());
            var subAuthorityCount = Marshal.ReadByte(count);
            if (subAuthorityCount == 0)
                throw new InvalidOperationException("The token integrity SID has no subauthorities.");
            var last = GetSidSubAuthority(label.Sid, (uint)(subAuthorityCount - 1));
            if (last == IntPtr.Zero) throw Failure("GetSidSubAuthority", Marshal.GetLastWin32Error());
            return unchecked((uint)Marshal.ReadInt32(last));
        });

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

    private static Win32Exception Failure(string call, int code) => new(code, call + " failed.");

    private static void WriteResult<T>(string path, T result)
    {
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(result));
        File.Move(temporary, path, true);
    }

    public void Dispose()
    {
        var failure = CloseJob(job, process, "app child");
        job = null;
        process = null;
        if (failure is not null) throw failure;
    }

    private static Exception? CloseJob(IDisposable? job, SafeProcessHandle? process, string role)
    {
        var failure = DisposeOwned(null, job);
        if (process is null) return failure;
        try
        {
            if (!Exited(process, role + " after its job closed", 10000))
                throw new TimeoutException("The publication " + role + " did not stop when its job closed.");
        }
        catch (Exception error) { failure = CombineFailure(failure, error); }
        return DisposeOwned(failure, process);
    }

    private sealed class SystemTask : IDisposable
    {
        private readonly string name = "RooIndustries-Publication-" + Guid.NewGuid().ToString("N");
        private readonly List<object> parts = new();
        private object? folder;
        private object? task;

        internal bool Ended { get; private set; }

        internal void Run((string Executable, string Arguments, string CommandLine) command, string directory,
            string limit)
        {
            var type = Type.GetTypeFromProgID("Schedule.Service", true)!;
            var scheduler = Own(Activator.CreateInstance(type) ??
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
            RooIndustriesTaskSchedulerTypeInfo.Set(settings, "ExecutionTimeLimit", limit);
            RooIndustriesTaskSchedulerTypeInfo.Set(settings, "MultipleInstances", 2);
            var actions = Own(RooIndustriesTaskSchedulerTypeInfo.Get(definition, "Actions") ??
                throw new InvalidOperationException("Task Scheduler returned no actions."));
            var action = Own(RooIndustriesTaskSchedulerTypeInfo.Call(actions, "Create", 0) ??
                throw new InvalidOperationException("Task Scheduler returned no Path."));
            RooIndustriesTaskSchedulerTypeInfo.Set(action, "Path", command.Executable);
            RooIndustriesTaskSchedulerTypeInfo.Set(action, "Arguments", command.Arguments);
            RooIndustriesTaskSchedulerTypeInfo.Set(action, "WorkingDirectory", directory);
            task = Own(RooIndustriesTaskSchedulerTypeInfo.Call(folder, "RegisterTaskDefinition", name,
                definition, 2, "SYSTEM", null, 5, null) ??
                throw new InvalidOperationException("Task Scheduler returned no registered task."));
            Own(RooIndustriesTaskSchedulerTypeInfo.Call(task, "Run", new object?[] { null }) ??
                throw new InvalidOperationException("Task Scheduler returned no running task."));
        }

        internal bool Running => task is not null &&
            Convert.ToInt32(RooIndustriesTaskSchedulerTypeInfo.Get(task, "State")) is 2 or 4;

        internal int? Outcome()
        {
            if (Running) return null;
            var result = Convert.ToInt32(RooIndustriesTaskSchedulerTypeInfo.Get(task!, "LastTaskResult"));
            return result is 0x41301 or 0x41303 ? null : result;
        }

        public void Dispose()
        {
            var errors = new List<Exception>();
            try
            {
                try
                {
                    if (Running)
                    {
                        RooIndustriesTaskSchedulerTypeInfo.Call(task!, "Stop", 0);
                        var stopped = Stopwatch.StartNew();
                        while (Running && stopped.Elapsed < TimeSpan.FromSeconds(10)) Thread.Sleep(50);
                        if (Running) throw new TimeoutException("The SYSTEM publication task did not stop.");
                    }
                    Ended = true;
                }
                catch (Exception error) { errors.Add(error); }
                if (Ended && folder is not null)
                {
                    try
                    {
                        if (Find() is not null) RooIndustriesTaskSchedulerTypeInfo.Call(folder, "DeleteTask", name, 0);
                        if (Find() is not null)
                            throw new InvalidOperationException("The SYSTEM publication task remains after removal.");
                    }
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
                task = null;
                folder = null;
            }
            if (errors.Count != 0) throw new AggregateException("The SYSTEM publication task cleanup failed.", errors);
        }

        private object? Find()
        {
            try { return Own(RooIndustriesTaskSchedulerTypeInfo.Call(folder!, "GetTask", name)!); }
            catch (COMException error) when (error.HResult == unchecked((int)0x80070002)) { return null; }
            catch (FileNotFoundException) { return null; }
        }

        private object Own(object value)
        {
            if (!parts.Any(item => ReferenceEquals(item, value))) parts.Add(value);
            return value;
        }

        private object Part(object target, string member, string missing) =>
            Own(RooIndustriesTaskSchedulerTypeInfo.Get(target, member) ??
                throw new InvalidOperationException("Task Scheduler returned no " + missing + "."));
    }

    internal static int RunAsRunner(Action<bool, string> check, string folder, string worker)
    {
        var failures = new List<string>();
        PublicationHarnessResult? result = null;
        string? control = null;
        WindowAccess? access = null;
        SystemTask? task = null;
        var recorded = File.Exists(Path.Combine(folder, Publication.RecordFile));
        try
        {
            PerRunAdmin.Sweep();
            var session = CurrentSession();
            var console = WTSGetActiveConsoleSessionId();
            if (console == uint.MaxValue)
                throw new InvalidOperationException("No console session is active, so the harness has no session.");
            if (console != session)
                throw new InvalidOperationException("The runner is in session " + session + ", not the console " +
                    "session " + console + ".");
            var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
            var system = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
            control = PublicationAccessChecks.CreateControlFolder(admins, system);
            var runtime = PublicationAccessChecks.CreateRuntimeCopy(control, admins, system);
            var variables = Environment.GetEnvironmentVariables().Cast<System.Collections.DictionaryEntry>()
                .Where(entry => entry.Key is string name &&
                    (name.StartsWith("ROO_INDUSTRIES_", StringComparison.OrdinalIgnoreCase) ||
                    name.StartsWith("DOTNET_", StringComparison.OrdinalIgnoreCase)))
                .ToDictionary(entry => (string)entry.Key, entry => (string)entry.Value!);
            var logonSid = AllocateLogonSid();
            WriteResult(Path.Combine(control, LaunchFile), new PublicationHarnessLaunch(
                runtime, Publication.Canonical(folder), worker, logonSid.Value, session, variables));
            access = WindowAccess.Grant(logonSid, session);
            task = new SystemTask();
            task.Run(PublicationAccessChecks.ValidationCommand(runtime, "--publication-access-launch", control),
                runtime, TaskLimit);
            var waiting = Stopwatch.StartNew();
            int? outcome;
            while ((outcome = task.Outcome()) is null)
            {
                if (waiting.Elapsed >= RunnerLimit)
                    throw new TimeoutException("The SYSTEM launcher did not finish within " +
                        RunnerLimit.TotalMinutes + " minutes.");
                Thread.Sleep(1000);
            }
            var resultPath = Path.Combine(control, ResultFile);
            if (!File.Exists(resultPath))
                throw new InvalidOperationException("The SYSTEM launcher ended with task result 0x" +
                    outcome.Value.ToString("X8") + " and wrote no result.");
            result = JsonSerializer.Deserialize<PublicationHarnessResult>(File.ReadAllText(resultPath)) ??
                throw new InvalidOperationException("The SYSTEM launcher result is empty.");
            failures.AddRange(result.Failures);
        }
        catch (Exception error) { failures.Add(PerRunAdmin.Describe(error)); }
        if (task is not null) PerRunAdmin.Step(failures, "SYSTEM task", task.Dispose);
        var running = task is { Ended: false };
        if (task is not null && !running && !recorded && File.Exists(Path.Combine(folder, Publication.RecordFile)))
            PerRunAdmin.Step(failures, "lock record", () =>
            {
                File.Delete(Path.Combine(folder, Publication.RecordFile));
                using var runner = WindowsIdentity.GetCurrent();
                Publication.Record(folder, runner.User!);
                if (Publication.Recorded(Publication.Marker(folder)) != runner.User)
                    throw new InvalidOperationException("The test folder's lock record does not name the runner.");
            });
        if (control is not null)
            PerRunAdmin.Step(failures, "harness output", () =>
            {
                var output = Path.Combine(control, OutputFile);
                if (!File.Exists(output)) return;
                Console.Out.Flush();
                using var log = new FileStream(output, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                var stdout = Console.OpenStandardOutput();
                log.CopyTo(stdout);
                stdout.Flush();
            });
        if (running)
            failures.Add("the SYSTEM task still runs, so its lock record, window access, per-run accounts and " +
                "control folder were left in place");
        else
        {
            if (access is not null) PerRunAdmin.Step(failures, "window access", access.Dispose);
            PerRunAdmin.Step(failures, "sweep", PerRunAdmin.Sweep);
            if (control is not null)
                PerRunAdmin.Step(failures, "control folder", () =>
                {
                    Directory.Delete(control, true);
                    if (Directory.Exists(control))
                        throw new InvalidOperationException("The control folder remains after removal.");
                });
        }
        var exitCode = result?.ExitCode ?? 1;
        if (failures.Count == 0) return exitCode;
        check(false, "The per-run admin harness run failed: " + string.Join("; ", failures) + ".");
        return exitCode == 0 ? 1 : exitCode;
    }

    private static SecurityIdentifier AllocateLogonSid()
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

    private sealed class WindowAccess : IDisposable
    {
        private readonly SafeWindowStationHandle station;
        private readonly SafeDesktopHandle desktop;
        private readonly SecurityIdentifier sid;

        private WindowAccess(SafeWindowStationHandle station, SafeDesktopHandle desktop, SecurityIdentifier sid)
        {
            this.station = station;
            this.desktop = desktop;
            this.sid = sid;
        }

        internal static WindowAccess Grant(SecurityIdentifier logonSid, uint session)
        {
            var (station, desktop) = OpenWindowObjects();
            WindowAccess? access = null;
            try
            {
                var stationPre = ReadWindowDacl(station, "WinSta0");
                var desktopPre = ReadWindowDacl(desktop, "Default");
                if (stationPre.DiscretionaryAcl is null || desktopPre.DiscretionaryAcl is null)
                    throw new InvalidOperationException("WinSta0 or its Default desktop has no DACL, so no window " +
                        "access was added.");
                PerRunAdmin.MarkWindowAccess(logonSid, session);
                access = new WindowAccess(station, desktop, logonSid);
                AddAllowAce(station, "WinSta0", stationPre.DiscretionaryAcl, 0x0002037F, logonSid);
                AddAllowAce(desktop, "Default", desktopPre.DiscretionaryAcl, 0x000201FF, logonSid);
                return access;
            }
            catch (Exception error)
            {
                if (access is null)
                {
                    desktop.Dispose();
                    station.Dispose();
                    throw;
                }
                try { access.Dispose(); }
                catch (Exception cleanup) { throw new AggregateException(error, cleanup); }
                throw;
            }
        }

        private static void AddAllowAce(SafeHandle handle, string name, RawAcl pre, int mask, SecurityIdentifier sid)
        {
            var binary = new byte[pre.BinaryLength];
            pre.GetBinaryForm(binary, 0);
            var acl = new RawAcl(binary, 0);
            acl.InsertAce(acl.Count, new CommonAce(AceFlags.None, AceQualifier.AccessAllowed, mask, sid, false, null));
            WriteWindowDacl(handle, name, acl);
            if (!AllowAces(ReadWindowDacl(handle, name).DiscretionaryAcl, sid).Any(ace => ace.AccessMask == mask))
                throw new InvalidOperationException("The " + name + " DACL does not allow the run's logon SID after " +
                    "SetSecurityInfo.");
        }

        public void Dispose()
        {
            var failures = new List<string>();
            Remove(failures, station, "WinSta0");
            Remove(failures, desktop, "Default");
            if (failures.Count == 0)
            {
                try { PerRunAdmin.ClearWindowAccess(); }
                catch (Exception error) { failures.Add("marker (" + PerRunAdmin.Describe(error) + ")"); }
            }
            desktop.Dispose();
            station.Dispose();
            if (failures.Count != 0)
                throw new InvalidOperationException("The window access restore left: " + string.Join(", ", failures) +
                    ".");
        }

        private void Remove(List<string> failures, SafeHandle handle, string name)
        {
            try { StripAllowAces(handle, name, sid); }
            catch (Exception error) { failures.Add(name + " (" + PerRunAdmin.Describe(error) + ")"); }
        }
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
    internal struct TokenGroupsHeader { internal uint Count; internal PublicationAccessChecks.GroupInfo First; }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenPrivilegeInfo { internal PrivilegeChecks.PrivilegeLuid Luid; internal uint Attributes; }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenPrivilegesHeader { internal uint Count; internal TokenPrivilegeInfo First; }

    [StructLayout(LayoutKind.Sequential)]
    private struct StartupInfoEx
    {
        internal PublicationAccessChecks.StartupInfo Startup;
        internal IntPtr AttributeList;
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

    [DllImport("userenv.dll", EntryPoint = "CreateEnvironmentBlock", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateEnvironmentBlock(out IntPtr environment,
        SafeAccessTokenHandle token, [MarshalAs(UnmanagedType.Bool)] bool inherit);

    [DllImport("userenv.dll", EntryPoint = "DestroyEnvironmentBlock", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyEnvironmentBlock(IntPtr environment);

    [DllImport("userenv.dll", EntryPoint = "LoadUserProfileW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LoadUserProfile(SafeAccessTokenHandle token, ref ProfileInfo profile);

    [DllImport("userenv.dll", EntryPoint = "UnloadUserProfile", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UnloadUserProfile(SafeAccessTokenHandle token, IntPtr profile);

    [DllImport("kernel32.dll", EntryPoint = "WTSGetActiveConsoleSessionId", ExactSpelling = true)]
    private static extern uint WTSGetActiveConsoleSessionId();

    [DllImport("advapi32.dll", EntryPoint = "AllocateLocallyUniqueId", ExactSpelling = true,
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AllocateLocallyUniqueId(out PrivilegeChecks.PrivilegeLuid luid);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(SafeAccessTokenHandle token, int informationClass,
        IntPtr information, int informationLength, out int returnedLength);

    [DllImport("advapi32.dll", EntryPoint = "CreateProcessAsUserW", CharSet = CharSet.Unicode,
        SetLastError = true)]
    private static extern bool CreateProcessAsUserEx(SafeAccessTokenHandle token, string application,
        StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles,
        uint creationFlags, IntPtr environment, string currentDirectory, ref StartupInfoEx startup,
        out PublicationAccessChecks.ProcessInformation process);

    [DllImport("advapi32.dll", EntryPoint = "DuplicateTokenEx", SetLastError = true)]
    private static extern bool DuplicateTokenEx(SafeAccessTokenHandle existingToken, uint desiredAccess,
        IntPtr tokenAttributes, int impersonationLevel, int tokenType, out SafeAccessTokenHandle newToken);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetTokenInformation(SafeAccessTokenHandle token, int informationClass,
        ref int information, int informationLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, int processId);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern int GetProcessId(SafeProcessHandle process);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DuplicateHandle(IntPtr sourceProcess, IntPtr source, IntPtr targetProcess,
        out IntPtr target, uint access, bool inherit, uint options);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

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

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr GetProcessWindowStation();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseWindowStation(IntPtr station);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseDesktop(IntPtr desktop);

    [DllImport("advapi32.dll", EntryPoint = "LookupPrivilegeNameW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LookupPrivilegeNameW(string? systemName,
        ref PrivilegeChecks.PrivilegeLuid luid, StringBuilder? name, ref uint nameLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint ResumeThread(SafeWaitHandle thread);

    [DllImport("user32.dll", EntryPoint = "OpenWindowStationW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern SafeWindowStationHandle OpenWindowStationW(string name,
        [MarshalAs(UnmanagedType.Bool)] bool inherit, uint desiredAccess);

    [DllImport("user32.dll", EntryPoint = "OpenDesktopW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    private static extern SafeDesktopHandle OpenDesktopW(string name, uint flags,
        [MarshalAs(UnmanagedType.Bool)] bool inherit, uint desiredAccess);

    [DllImport("user32.dll", EntryPoint = "GetUserObjectInformationW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetUserObjectInformationW(IntPtr handle, int informationClass,
        IntPtr information, uint informationLength, out uint requiredLength);

    [DllImport("advapi32.dll", SetLastError = false)]
    private static extern uint GetSecurityInfo(SafeHandle handle, uint objectType,
        uint securityInformation, out IntPtr owner, out IntPtr group, out IntPtr dacl,
        out IntPtr sacl, out IntPtr securityDescriptor);

    [DllImport("advapi32.dll", EntryPoint = "GetSecurityDescriptorLength", ExactSpelling = true,
        SetLastError = true)]
    private static extern uint GetSecurityDescriptorLength(IntPtr securityDescriptor);

    [DllImport("advapi32.dll", SetLastError = false)]
    private static extern uint SetSecurityInfo(SafeHandle handle, uint objectType,
        uint securityInformation, IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl);

    [DllImport("kernel32.dll", EntryPoint = "ProcessIdToSessionId", ExactSpelling = true,
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ProcessIdToSessionId(uint processId, out uint sessionId);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint index);
}
