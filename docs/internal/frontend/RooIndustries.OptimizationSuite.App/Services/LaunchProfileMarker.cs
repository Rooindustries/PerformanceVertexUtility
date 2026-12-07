using System;
using System.IO;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.Services;

public static class LaunchProfileMarker
{
    public const string Name = "launch-profile.txt";

    public static string? Read(string sessionRoot)
    {
        var marker = Path.Combine(Path.GetDirectoryName(sessionRoot)!, Name);
        try { return File.Exists(marker) && OperationFiles.ReadAllText(marker).Trim() is var id && Guid.TryParseExact(id, "N", out _) ? id : null; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
    }
}
