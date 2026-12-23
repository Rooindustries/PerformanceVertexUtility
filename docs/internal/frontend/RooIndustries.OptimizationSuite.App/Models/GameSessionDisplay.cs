using System;
using System.IO;
using System.Linq;
using RooIndustries.OptimizationSuite.Helpers;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.Models;

public static class GameSessionDisplay
{
    public const string AutomaticSection = "Turns on when the launcher opens";

    public const string BoostOn = "Boost is on";

    public static string TurnOff(string status) => status == BoostOn ? "Turn off and stop boost" : "Turn off and restore";

    public const string Stop = "Stop and restore";
    public const string StoppedEarly = "The boost stopped unexpectedly";
    public const string NotResponding = "The boost isn't responding";
    public const string Unreadable = "The saved boost can't be read";
    public const string Unchecked = "Couldn't check the boost";

    public static string Reason(ProtectedSessionStatus status, string button = Stop) => status is { LauncherOpen: true, State: { } state }
        ? "Close " + Naming.FriendlyName(Path.GetFileName(state.Preview.Launcher.ExecutablePath)) + ", then select " + button + "."
        : status.HostRunning is null && OtherOwner(status.Error) is null ? Reason(status.Error) : AppLog.Refusal(status.Error) ?? "";

    public static string? OtherOwner(string? error) => error is null ? null
        : error.Contains("another Windows account", StringComparison.Ordinal) ? "This boost was started from another Windows account"
        : error.Contains("another PC or Windows user", StringComparison.Ordinal) ? "This boost was started from another PC or Windows account" : null;

    public static string Reason(string? error) => AppLog.Refusal(error) ?? (OtherOwner(error) is { } owner ? owner + "." : error is null || Raw.Any(mark => error.Contains(mark, StringComparison.Ordinal)) ? "" : error);

    private static readonly string[] Raw = ["JSON", "LineNumber:", "Win32", "Exception", "0x", ":\\"];

    public static bool Unresponsive(ProtectedSessionStatus status) => status.HostRunning == true && (status.Error is not null || status.State is { } state && DateTime.UtcNow - state.UpdatedAtUtc > TimeSpan.FromSeconds(15));

    public static bool Restored(ProtectedSessionStatus status) => status.Restored;

    public static bool GameOpen(ProtectedSessionStatus status) => status.HostRunning == true && status.State?.Games.Any(game => !game.Exited) == true;

    public static bool CoresMatch(ProtectedSessionStatus status, string mask)
    {
        if (status.HostRunning != true || status.Error is not null || status.State is not { } state || DateTime.UtcNow - state.UpdatedAtUtc > TimeSpan.FromSeconds(15)) return false;
        var desired = System.Text.Json.JsonSerializer.SerializeToElement(new AffinityState(state.Preview.OriginalAffinity.Group, mask), OperationFiles.Json);
        var games = state.Games.Where(game => !game.Exited).ToArray();
        return ProcessTarget.ParseMask(state.DesiredAffinity.Mask) == ProcessTarget.ParseMask(mask) && games.Length > 0 && games.All(game =>
        {
            var fields = game.Fields.Where(field => field.Name == "affinity").ToArray();
            return fields.Length == 1 && fields[0].Status == "applied" && fields[0].Observed is { Known: true, Error: null, Value: not null } read &&
                ProcessTarget.Equivalent("affinity", read.Require(), desired);
        });
    }

    public const string Stopped = "Stopped · settings restored";

    public static bool NeedsRestart(ProtectedSessionState state) => state.Games.Any(game => !game.Exited && game.Fields.Any(field => field.Status == "restartRequired"));

    public static bool LeftAsSet(ProtectedSessionState state) => state.Games.Any(game => game.Fields.Any(field => field.Error == ProcessControlEngine.LeftAsSet));

    public static string Title(ProtectedSessionStatus status, string? pendingAffinity = null)
    {
        var state = status.State;
        if (state is null) return status.HostRunning == true ? "Preparing the session" : Restored(status) ? "Didn't start · nothing was changed" : OtherOwner(status.Error) ?? (status.Error is not null && Reason(status).Length == 0 ? Unreadable : Unchecked);
        if (status.HostRunning is null) return Unchecked;
        if (Restored(status)) return NeedsRestart(state) ? "Stopped · restart the game to clear launch priorities"
            : LeftAsSet(state) ? "Stopped · some settings were left as another program set them" : Stopped;
        if (status.HostRunning != true) return state.Status == "recoveryRequired" ? "Some settings weren't put back" : StoppedEarly;
        if (Unresponsive(status)) return NotResponding;
        if (state.Preview.Controls.Count == 0 || state.Errors.Count != 0 ||
            state.RegistryStatus != "applied" || state.JobStatus != "applied") return "Session needs attention";
        var games = state.Games.Where(game => !game.Exited).ToArray();
        if (pendingAffinity is not null && !CoresMatch(status, pendingAffinity))
            return games.Length == 0 ? "CPU cores updated · launch the game normally" : "Switching cores · checking the game";
        if (state.Refused is { Count: > 0 }) return "Partly applied · check each setting below";
        if (games.Length == 0) return state.Status == "armed" ? "Ready · launch the game normally" : "Preparing the session";
        var applied = state.Preview.Controls.All(control => games.All(game =>
        {
            var fields = game.Fields.Where(field => field.Name == control.Key).ToArray();
            if (fields.Length != 1 || fields[0].Status != "applied" || fields[0].Observed is not { Known: true, Error: null, Value: not null } observed) return false;
            var desired = control.Key == "affinity" ? System.Text.Json.JsonSerializer.SerializeToElement(state.DesiredAffinity, OperationFiles.Json) : control.Value;
            return ProcessTarget.Equivalent(control.Key, observed.Require(), desired);
        }));
        return state.Status == "active" && applied ? "Active · all settings applied" : "Partly applied · check each setting below";
    }
}
