using System.Diagnostics;
using System.Text.Json;
using System.Text.RegularExpressions;
using RooIndustries.Optimizer;

string? root = null;
var startToken = args is ["run", _, var token] ? token : "";
try
{
    RuntimeEnvironment.RequireClean();
    RuntimeEnvironment.Establish();
    if (args is not ["run", _] and not ["run", _, _] and not ["watch", _]) throw new ArgumentException("Provide run/watch and a request file.");
    using var requestLease = OperationsFolder.LeaseContaining(args[1]);
    var request = OperationFiles.Read<SessionRequest>(args[1]);
    if (request.SchemaVersion != 1 || !request.Confirm || !Path.IsPathFullyQualified(request.SessionRoot)) throw new InvalidDataException("Incomplete confirmed session request.");
    if (args[0] == "run" && (request.StartToken ?? "") != startToken) throw new InvalidOperationException("A newer start replaced this one before it changed anything.");
    root = Path.GetFullPath(request.SessionRoot);
    using var protectedRoot = OperationsFolder.LeaseContaining(root);
    var catalog = OperationFiles.Read<JsonElement>(Path.Combine(request.RepoRoot, "backend", "profiles", "protected-processes.json"));
    var excluded = catalog.GetProperty("protectedProcesses").EnumerateArray().SelectMany(item => item.GetProperty("names").EnumerateArray())
        .Select(name => new Regex("^" + Regex.Escape(name.GetString()!).Replace("\\*", ".*").Replace("\\?", ".") + "$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, TimeSpan.FromMilliseconds(100))).ToArray();
    var engine = new ProtectedSessions(process => excluded.Any(pattern => pattern.IsMatch(Path.GetFileName(process.ExecutablePath))));
    if (args[0] == "watch") engine.Watch(root, request.OperationId ?? throw new InvalidDataException("Missing session identity."));
    else if (File.Exists(Path.Combine(root, "session.json")))
    {
        if (engine.Status(root) is { HostRunning: false, State: { } stale })
        {
            var recovered = engine.Recover(root, stale.Preview.OperationId);
            OperationFiles.Write(Path.Combine(root, "recovery-result.json"), recovered);
            if (!ProtectedSessions.IsRestored(recovered)) Environment.ExitCode = 1;
            else ProtectedSessions.RemoveStart(root, startToken, ended: false);
        }
    }
    else
    {
        var result = engine.Run(request.PreviewPath ?? throw new InvalidDataException("Missing preview."), request.ReviewHash ?? throw new InvalidDataException("Missing review hash."), root,
            (directory, operationId) =>
            {
                var path = Path.Combine(directory, "watch-request.json");
                OperationFiles.Write(path, request with { OperationId = operationId });
                var start = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, CreateNoWindow = true };
                RuntimeEnvironment.Apply(start);
                start.ArgumentList.Add("watch"); start.ArgumentList.Add(path);
                using var watcher = Process.Start(start) ?? throw new InvalidOperationException("The recovery watcher did not start.");
            }, CancellationToken.None, startToken: startToken);
        OperationFiles.Write(Path.Combine(root, "worker-result.json"), result);
        if (result.Status == "recoveryRequired") Environment.ExitCode = 1;
    }
}
catch (Exception error)
{
    var note = new { error = error.Message, type = error.GetType().Name, hresult = $"0x{error.HResult:X8}", detail = error.ToString(), startToken };
    try
    {
        if (root is not null && args.FirstOrDefault() == "watch") OperationFiles.Write(Path.Combine(root, "watch-error.json"), note);
        else if (root is null || !ProtectedSessions.RecordFailure(root, startToken, note)) Console.Error.WriteLine(error.Message);
    }
    catch (Exception recording) { Console.Error.WriteLine(error.Message + " Its note could not be saved: " + recording.Message); }
    var startRoot = root ?? (args is ["run", var requestPath, ..] && Path.IsPathFullyQualified(requestPath) ? Path.GetDirectoryName(Path.GetFullPath(requestPath)) : null);
    try { if (startRoot is not null && args.FirstOrDefault() == "run" && !ProtectedSessions.RemoveStart(startRoot, startToken, ended: true)) Console.Error.WriteLine("The session's task was kept: its folder is busy, has a saved session or belongs to another start."); }
    catch (Exception removal) { Console.Error.WriteLine("The session's task could not be removed: " + removal.Message); }
    Environment.ExitCode = 1;
}

sealed record SessionRequest
{
    public required int SchemaVersion { get; init; }
    public required string RepoRoot { get; init; }
    public required string SessionRoot { get; init; }
    public required bool Confirm { get; init; }
    public string? PreviewPath { get; init; }
    public string? ReviewHash { get; init; }
    public string? OperationId { get; init; }
    public string? StartToken { get; init; }
}
