using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class PrivilegeChecks
{
    internal static void WithoutPrivileges(Action action, params string[] names)
    {
        var previous = new List<(string Name, bool Enabled)>();
        try
        {
            foreach (var name in names) previous.Add((name, SetPrivilege(name, false)));
            action();
        }
        finally { foreach (var saved in previous.AsEnumerable().Reverse()) SetPrivilege(saved.Name, saved.Enabled); }
    }

    public static void Run(Action<bool, string> check)
    {
        PrivilegeRestoreFailure(check);
        PrivilegeSetupFailure(check);
        StartupScript(check);
    }

    static void PrivilegeRestoreFailure(Action<bool, string> check)
    {
        var initial = SetPrivilege("SeIncreaseBasePriorityPrivilege", false);
        var preserved = false;
        PrivilegeScope.SimulateRestoreFailure = () => true;
        try { using (new PrivilegeScope("fixture", "SeIncreaseBasePriorityPrivilege")) throw new InvalidOperationException("original failure"); }
        catch (InvalidOperationException error) { preserved = error.Message == "original failure"; }
        finally { PrivilegeScope.SimulateRestoreFailure = null; }
        var io = 3;
        var status = NtSetInformationProcess(GetCurrentProcess(), 33, ref io, 4);
        io = 2;
        NtSetInformationProcess(GetCurrentProcess(), 33, ref io, 4);
        SetPrivilege("SeIncreaseBasePriorityPrivilege", initial);
        check(preserved, "A failed privilege restore keeps the original error");
        check(status < 0, "A failed privilege restore still leaves the privilege disabled");
        check(PrivilegeEnabled("SeIncreaseBasePriorityPrivilege") == initial, "The restore-failure check returns the privilege to its starting state");
    }

    static void PrivilegeSetupFailure(Action<bool, string> check)
    {
        var initial = SetPrivilege("SeTimeZonePrivilege", false);
        Exception? observed = null;
        PrivilegeScope.SimulateRestoreFailure = () => true;
        PrivilegeScope.SimulateDisableFailure = () => true;
        try { using (new PrivilegeScope("fixture", "SeTimeZonePrivilege", "SeRooIndustriesMissingPrivilege")) { } }
        catch (Exception error) { observed = error; }
        finally { PrivilegeScope.SimulateRestoreFailure = null; PrivilegeScope.SimulateDisableFailure = null; }
        SetPrivilege("SeTimeZonePrivilege", initial);
        check(PrivilegeEnabled("SeTimeZonePrivilege") == initial, "The setup-failure check returns the privilege to its starting state");
        check(observed is Win32Exception { NativeErrorCode: 1313 } && observed.Message.Contains("could not be returned to its previous state", StringComparison.Ordinal), "A privilege setup failure keeps its Windows error code and reports the privilege left enabled");
    }

    static void StartupScript(Action<bool, string> check)
    {
        var script = Path.Combine(Path.GetTempPath(), "Data 100% caf\u00e9", "backend", "scripts", "Start-RooIndustriesTimer.ps1");
        var task = TimerStartupControl.TaskArguments(script);
        var shared = string.Join(' ', RooIndustries.Optimizer.RuntimeEnvironment.PowerShellArguments(script).Select(value => value.Contains(' ') ? "\"" + value + "\"" : value));
        check(task.StartsWith("--headless ", StringComparison.Ordinal) && task.EndsWith(" -WindowStyle Hidden " + shared, StringComparison.Ordinal), "The sign-in task runs PowerShell with the shared launcher arguments plus only the windowless additions");
        check(RooIndustries.Optimizer.RuntimeEnvironment.PowerShell(script, []).ArgumentList.SequenceEqual(RooIndustries.Optimizer.RuntimeEnvironment.PowerShellArguments(RooIndustries.Optimizer.RuntimeEnvironment.HelperScript("Invoke-RooIndustriesScript.ps1"))), "The helper launcher uses the same PowerShell argument builder");
        check(!task.Contains("-Command", StringComparison.OrdinalIgnoreCase) && task.Contains("-File \"" + script + "\"", StringComparison.Ordinal), "The sign-in task runs the shipped script by full path with -File");
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-startup-script-" + Guid.NewGuid().ToString("N"));
        try
        {
            var named = Path.Combine(root, "caf\u00e9 \u2019");
            var shipped = TimerStartupControl.ShippedScript(named);
            var control = Path.Combine(named, "timer");
            Directory.CreateDirectory(Path.GetDirectoryName(shipped)!);
            Directory.CreateDirectory(control);
            File.Copy(TimerStartupControl.ShippedScript(RooIndustries.Optimizer.RuntimeEnvironment.InstallFolder()), shipped);
            var helper = Path.Combine(named, "Optimizer.Host.dll");
            var command = Path.Combine(named, "Optimizer.Host.cmd");
            File.WriteAllText(helper, "assembly");
            File.WriteAllText(command, "@exit /b 7");
            File.WriteAllText(Path.Combine(control, "startup.json"), System.Text.Json.JsonSerializer.Serialize(new { script = shipped, command = new[] { command }, verify = new[] { helper, command }.Select(file => new { location = file, hash = OperationFiles.HashFile(file) }) }));
            var probe = Path.Combine(named, "language.ps1");
            File.WriteAllText(probe, "$ExecutionContext.SessionState.LanguageMode");
            var run = StartTimer(shipped, control);
            check(run.Exit == 7, "Timer startup from a non-ASCII install path reaches its launcher in FullLanguage" + (run.Exit == 7 ? "" : ": " + run.Output.Trim()));
            if (!IsDisposableCiRunner()) { Console.WriteLine("SKIP Timer startup in ConstrainedLanguage: the check sets a machine-wide app control policy, so it runs only on a GitHub-hosted runner"); return; }
            if (!PolicyRootSecurity.Elevated()) { Console.WriteLine("SKIP Timer startup in ConstrainedLanguage: the app control policy that sets the mode needs an administrator session"); return; }
            var before = StartScript(probe).Output.Trim();
            var restore = LockDownScripts(root);
            try
            {
                var mode = "";
                for (var deadline = DateTime.UtcNow.AddSeconds(60); mode != "ConstrainedLanguage" && DateTime.UtcNow < deadline; Thread.Sleep(500)) mode = StartScript(probe).Output.Trim();
                check(before == "FullLanguage" && mode == "ConstrainedLanguage", "Windows' DefaultWindows app control policy, which trusts Windows code and folders only administrators can write, turns the timer's install folder from FullLanguage to ConstrainedLanguage: " + before + " then " + mode);
                run = StartTimer(shipped, control);
                check(run.Exit == 7, "Timer startup from a non-ASCII install path reaches its launcher in ConstrainedLanguage" + (run.Exit == 7 ? "" : ": " + run.Output.Trim()));
            }
            finally
            {
                var undo = PowerShell(restore);
                var after = undo.Exit == 0 ? StartScript(probe).Output.Trim() : "";
                check(undo.Exit == 0 && after == "FullLanguage", "The app control policy is removed and the folder runs in FullLanguage again" + (undo.Exit == 0 ? after == "FullLanguage" ? "" : ": " + after : ": CLEANUP NEEDED " + undo.Output.Trim()));
            }
        }
        finally { Directory.Delete(root, true); }
    }

    static bool IsDisposableCiRunner()
    {
        if (Environment.GetEnvironmentVariable("GITHUB_ACTIONS") != "true") return false;
        var environment = Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT");
        if (environment == "github-hosted") return true;
        var runnerName = Environment.GetEnvironmentVariable("RUNNER_NAME");
        return environment == "self-hosted"
            && runnerName is not null
            && runnerName.StartsWith("depot-", StringComparison.OrdinalIgnoreCase)
            && !string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("DEPOT_ORG_ID"));
    }

    static (int Exit, string Output) StartScript(string file) =>
        DataRootHarness.Run(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"), "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + file + "\"");

    static (int Exit, string Output) StartTimer(string script, string control) =>
        DataRootHarness.Run(RooIndustries.Optimizer.RuntimeEnvironment.PowerShellExecutable, string.Join(' ', RooIndustries.Optimizer.RuntimeEnvironment.PowerShellArguments(script).Select(value => value.Contains(' ') ? "\"" + value + "\"" : value)) + " " + TimerStartupControl.RootArgument(control));

    static (int Exit, string Output) PowerShell(string command) =>
        DataRootHarness.Run(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"), "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + Convert.ToBase64String(Encoding.Unicode.GetBytes(command)));

    static string LockDownScripts(string folder)
    {
        string Literal(string value) => RooIndustries.Optimizer.RuntimeEnvironment.PowerShellLiteral(value);
        var policy = Path.Combine(folder, "app-control.xml");
        var set = PowerShell("$ErrorActionPreference='Stop'\n" +
            "$policy=" + Literal(policy) + "\n" +
            "Copy-Item -LiteralPath (Join-Path $env:windir 'schemas\\CodeIntegrity\\ExamplePolicies\\DefaultWindows_Enforced.xml') -Destination $policy\n" +
            "[xml]$x=Get-Content -LiteralPath $policy -Raw\n" +
            "$ns=$x.DocumentElement.NamespaceURI\n" +
            "$rules=$x.SiPolicy.FileRules\n" +
            "if(-not $rules){$rules=$x.CreateElement('FileRules',$ns);[void]$x.SiPolicy.InsertBefore($rules,$x.SiPolicy.Signers)}\n" +
            "$user=$x.SiPolicy.SigningScenarios.SigningScenario|Where-Object {$_.Value -eq '12'}\n" +
            "$refs=$user.ProductSigners.FileRulesRef\n" +
            "if(-not $refs){$refs=$x.CreateElement('FileRulesRef',$ns);[void]$user.ProductSigners.AppendChild($refs)}\n" +
            "$n=0\n" +
            "foreach($root in (Get-PSDrive -PSProvider FileSystem).Root){$n++;$allow=$x.CreateElement('Allow',$ns);$allow.SetAttribute('ID','ID_ALLOW_PATH_'+$n);$allow.SetAttribute('FriendlyName',$root);$allow.SetAttribute('FilePath',$root+'*');[void]$rules.AppendChild($allow);$ref=$x.CreateElement('FileRuleRef',$ns);$ref.SetAttribute('RuleID','ID_ALLOW_PATH_'+$n);[void]$refs.AppendChild($ref)}\n" +
            "$x.Save($policy)\n" +
            "Set-RuleOption -FilePath $policy -Option 3 -Delete\n" +
            "Set-RuleOption -FilePath $policy -Option 19 -Delete\n" +
            "Set-RuleOption -FilePath $policy -Option 16\n" +
            "$id=[regex]::Match((Set-CIPolicyIdInfo -FilePath $policy -ResetPolicyID -PolicyName 'Timer startup check'|Out-String),'[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}').Value\n" +
            "if(-not $id){throw 'The policy has no ID.'}\n" +
            "$binary=Join-Path " + Literal(folder) + " ('{'+$id+'}.cip')\n" +
            "ConvertFrom-CIPolicy -XmlFilePath $policy -BinaryFilePath $binary|Out-Null\n" +
            "'policy='+$id\n" +
            "$result=CiTool.exe --update-policy $binary -json|Out-String\n" +
            "if(($result|ConvertFrom-Json).OperationResult -ne 0){throw ('CiTool did not add the policy: '+$result)}\n");
        var found = System.Text.RegularExpressions.Regex.Match(set.Output, "policy=([0-9A-Fa-f-]{36})");
        if (!found.Success) throw new InvalidOperationException("The app control policy was not added: " + set.Output.Trim());
        var restore = "$ErrorActionPreference='Stop'\n$result=CiTool.exe --remove-policy '{" + found.Groups[1].Value + "}' -json|Out-String\nif(($result|ConvertFrom-Json).OperationResult -ne 0){throw ('CiTool did not remove the policy: '+$result)}\n";
        if (set.Exit != 0)
        {
            var undo = PowerShell(restore);
            throw new InvalidOperationException("The app control policy could not be added: " + set.Output.Trim() + (undo.Exit == 0 ? "" : " CLEANUP NEEDED " + undo.Output.Trim()));
        }
        return restore;
    }

    static bool PrivilegeEnabled(string name)
    {
        var previous = SetPrivilege(name, false);
        SetPrivilege(name, previous);
        return previous;
    }

    static bool SetPrivilege(string name, bool enabled)
    {
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out var token)) throw new Win32Exception(Marshal.GetLastWin32Error());
        using (token)
        {
            if (!LookupPrivilegeValue(null, name, out var luid)) throw new Win32Exception(Marshal.GetLastWin32Error());
            var state = new TokenPrivilege { Count = 1, Luid = luid, Attributes = enabled ? 2u : 0u };
            if (!AdjustTokenPrivileges(token, false, ref state, Marshal.SizeOf<TokenPrivilege>(), out var previous, out _)) throw new Win32Exception(Marshal.GetLastWin32Error());
            if (Marshal.GetLastWin32Error() == 1300) throw new Win32Exception(1300, name + " is not held by this token.");
            return previous.Count == 0 ? enabled : (previous.Attributes & 2) != 0;
        }
    }

    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [StructLayout(LayoutKind.Sequential)] internal struct PrivilegeLuid { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] struct TokenPrivilege { public uint Count; public PrivilegeLuid Luid; public uint Attributes; }
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr process, uint access, out SafeFileHandle token);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool LookupPrivilegeValue(string? system, string name, out PrivilegeLuid luid);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(SafeFileHandle token, bool disableAll, ref TokenPrivilege state, int length, out TokenPrivilege previous, out int needed);
    [DllImport("ntdll.dll")] static extern int NtSetInformationProcess(IntPtr process, int informationClass, ref int information, int length);
}
