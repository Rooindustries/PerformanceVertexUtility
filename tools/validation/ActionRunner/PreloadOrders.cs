using System.Diagnostics;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.Services;

public sealed partial class OptimizerService
{
    public async Task HoldRestorePointQueryAsync(string action, string output)
    {
        Task query = action == "restore-point-list" ? ReadRestorePointsAsync()
            : RunCoreAsync<RestorePointPreview>("restore-point-preview", new() { ["outputPath"] = output });
        if (await Task.WhenAny(query, Task.Run(Console.ReadLine)) == query)
        {
            await query;
            throw new InvalidOperationException("The restore-point query finished before its owner exited.");
        }
    }

    public static async Task<bool> OwnerExitAsync(string root, string action)
    {
        var backend = Path.Combine(root, "backend");
        var host = Directory.CreateDirectory(Path.Combine(backend, "bin", "optimizer")).FullName;
        foreach (var file in new[] { "Optimizer.Host.dll", "Optimizer.Host.runtimeconfig.json", "Optimizer.Host.deps.json", "Optimizer.Core.dll", "Invoke-RooIndustriesScript.ps1", "FullLanguage.Common.ps1" })
            File.Copy(Path.Combine(AppContext.BaseDirectory, file), Path.Combine(host, file), true);
        var token = Guid.NewGuid().ToString("N");
        using var ready = new EventWaitHandle(false, EventResetMode.ManualReset, token);
        using var release = new EventWaitHandle(false, EventResetMode.ManualReset, token + "-release");
        File.WriteAllText(Path.Combine(host, "WindowsControls.ps1"), $$"""
            $ErrorActionPreference = 'Stop'
            $parent = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId
            [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'host.pid'), [string]$parent)
            [Threading.EventWaitHandle]::OpenExisting('{{token}}').Set() | Out-Null
            if (-not [Threading.EventWaitHandle]::OpenExisting('{{token}}-release').WaitOne(30000)) { throw 'Query was not released' }
            '[]'
            """);
        var output = Path.Combine(root, "restore-point.json");
        var start = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, RedirectStandardInput = true };
        if (Path.GetFileNameWithoutExtension(start.FileName).Equals("dotnet", StringComparison.OrdinalIgnoreCase))
            start.ArgumentList.Add(typeof(OptimizerService).Assembly.Location);
        foreach (var argument in new[] { "host-owner", action, output }) start.ArgumentList.Add(argument);
        using var owner = Process.Start(start) ?? throw new InvalidOperationException("Could not start the host owner.");
        Process? child = null;
        Exception? failure = null;
        try
        {
            if (!RooIndustriesJobChild.Reached(ready, owner)) throw new TimeoutException(action + " did not reach restore-point enumeration (" + RooIndustriesJobChild.Ended(owner) + ")");
            child = Process.GetProcessById(int.Parse(File.ReadAllText(Path.Combine(host, "host.pid"))));
            _ = child.SafeHandle;
            if (child.HasExited) throw new InvalidOperationException(action + " ended before its owner.");
            owner.StandardInput.Close();
            if (!await Task.Run(() => owner.WaitForExit(RooIndustriesJobChild.ChildDeadline))) throw new TimeoutException("The host owner did not exit (" + RooIndustriesJobChild.Ended(owner) + ")");
            if (owner.ExitCode != 0) throw new InvalidOperationException("The host owner failed.");
            if (action == "restore-point-list") return child.WaitForExit(RooIndustriesJobChild.ChildDeadline);
            if (child.HasExited) return false;
            release.Set();
            return child.WaitForExit(RooIndustriesJobChild.ChildDeadline) && OperationFiles.Read<RestorePointPreview>(output).Before.Length == 0;
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            release.Set();
            owner.StandardInput.Close();
            if (child is not null)
                using (child)
                    try
                    {
                        if (!child.HasExited)
                        {
                            var ended = RooIndustriesJobChild.Ended(child);
                            if (failure is null || !child.HasExited) throw new TimeoutException(action + " was still running when its check ended (" + ended + ")");
                        }
                    }
                    catch (Exception error) when (failure is not null) { throw new AggregateException(action + " failed and its cleanup was not complete.", failure, error); }
        }
    }

    public async Task<bool> ReadOrphanAsync(string root)
    {
        var policy = Directory.CreateDirectory(Path.Combine(root, "policy")).FullName;
        var settings = new ProcessPolicyStore(policy).SettingsPath;
        var orphan = OperationFiles.TemporaryPath(settings);
        Task<PolicySummary> Query() => RunCoreAsync<PolicySummary>("policy-summary", new() { ["policyRoot"] = policy });
        async Task<bool> NamedFailure() => (await Query()).RulesError is { } error &&
            error.Contains(OperationFiles.Finishing) && error.Contains(Path.GetFileName(settings));
        File.WriteAllText(orphan, """{"schemaVersion":1,"paused":true}""");
        File.SetLastWriteTimeUtc(orphan, DateTime.UtcNow.AddMinutes(-1));
        if (await Query() is not { Paused: true, RulesError: null } || File.Exists(settings)) return false;
        using (File.Open(orphan, FileMode.Open, FileAccess.Read, FileShare.None))
            if (!await NamedFailure()) return false;
        File.WriteAllText(orphan, "{");
        File.SetLastWriteTimeUtc(orphan, DateTime.UtcNow.AddMinutes(-1));
        if (await Query() is not { Paused: false, RulesError: null } || File.Exists(settings) || File.ReadAllText(orphan) != "{") return false;
        File.Move(orphan, settings);
        return !string.IsNullOrEmpty((await Query()).RulesError) && File.ReadAllText(settings) == "{";
    }

    public async Task<ProcessPriorityClass> PreloadOrderAsync(string key, string raise)
    {
        Task Foreground() => TweakReadAsync(key, TimeSpan.Zero, false, () => Task.FromResult("foreground"));
        if (raise is "before preload" or "on return") await Foreground();
        var priority = default(ProcessPriorityClass);
        await TweakReadAsync(key, TimeSpan.Zero, true, async () =>
        {
            Exception? failure = null;
            if (raise == "before start") await Foreground();
            using var helper = StartPreloadHelper(raise == "after registration" ? ProcessPriorityClass.Normal : ProcessPriorityClass.BelowNormal);
            try
            {
                if (raise == "during start") await Foreground();
                HostPriority.Value?.Register(helper);
                if (raise == "after registration" && helper.PriorityClass != ProcessPriorityClass.BelowNormal)
                    throw new InvalidOperationException("The preload did not start at background priority.");
                if (raise is "after registration" or "on return") await Foreground();
                helper.Refresh();
                priority = helper.PriorityClass;
                helper.StandardInput.WriteLine("ready");
                RooIndustriesJobChild.Line(helper, $"{key} raised {raise}: helper {priority}, later child", "Normal");
            }
            catch (Exception error) { failure = error; throw; }
            finally
            {
                helper.StandardInput.Close();
                if (!helper.WaitForExit(RooIndustriesJobChild.ChildDeadline))
                    try { throw new TimeoutException("The preload helper was still running " + RooIndustriesJobChild.ChildDeadline / 1000 + " s after its input closed and was ended (" + RooIndustriesJobChild.Ended(helper) + ")"); }
                    catch (Exception error) when (failure is not null) { throw new AggregateException("The " + key + " preload check failed and its cleanup was not complete.", failure, error); }
            }
            return "preloaded";
        });
        return priority;
    }

    private static Process StartPreloadHelper(ProcessPriorityClass priority)
    {
        using var launcher = Process.GetCurrentProcess();
        var original = launcher.PriorityClass;
        try
        {
            launcher.PriorityClass = priority;
            return Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"),
                "/d /q /c set /p ready= & powershell.exe -NoProfile -NonInteractive -Command \"[Diagnostics.Process]::GetCurrentProcess().PriorityClass\"")
            {
                RedirectStandardInput = true, RedirectStandardOutput = true, UseShellExecute = false, CreateNoWindow = true
            }) ?? throw new InvalidOperationException("Could not start the preload helper.");
        }
        finally { launcher.PriorityClass = original; }
    }
}
