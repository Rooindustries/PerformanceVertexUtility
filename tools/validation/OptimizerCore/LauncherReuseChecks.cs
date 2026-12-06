using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using RooIndustries.Optimizer;

static class LauncherReuseChecks
{
    public static void Run(Action<bool, string> check)
    {
        var ping = Path.Combine(Environment.SystemDirectory, "PING.EXE");
        using var stranger = Process.Start(new ProcessStartInfo(ping, "-n 400 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true })!;
        var debug = RooIndustriesProcessFixture.SetDebug(false);
        try
        {
            RooIndustriesProcessFixture.Allow(stranger.Handle, 0);
            var created = ProcessSnapshot.Take()[stranger.Id].CreationTimeFileTimeUtc;
            var earlier = (long.Parse(created, CultureInfo.InvariantCulture) - TimeSpan.TicksPerMinute).ToString(CultureInfo.InvariantCulture);
            var desired = JsonSerializer.SerializeToElement(2);
            check(!ProtectedSessions.LauncherMayHave(new RunningProcess(stranger.Id, earlier, ping), desired),
                "A launcher whose process number now belongs to a process the app can't open no longer counts as having set a new game's I/O priority");
            check(ProtectedSessions.LauncherMayHave(new RunningProcess(stranger.Id, created, ping), desired),
                "A launcher the app can't open that is still the same process may still have set a new game's I/O priority");
        }
        finally
        {
            RooIndustriesProcessFixture.RestoreDebug(debug);
            stranger.Kill();
            stranger.WaitForExit(10000);
        }
    }
}
