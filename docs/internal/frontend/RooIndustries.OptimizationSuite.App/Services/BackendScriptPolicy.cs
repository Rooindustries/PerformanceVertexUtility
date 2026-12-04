using System;
using System.IO;

namespace RooIndustries.OptimizationSuite.Services;

public static class BackendScriptPolicy
{
    private static readonly string[] RemoverScripts = ["Invoke-UninstallCleanupApplyPackage.ps1"];
    public static bool LaunchesRemovers(string scriptPath) => Array.Exists(RemoverScripts, name => string.Equals(name, Path.GetFileName(scriptPath), StringComparison.OrdinalIgnoreCase));
    public static TimeSpan? Timeout(string scriptPath) => LaunchesRemovers(scriptPath) ? null
        : string.Equals(Path.GetFileName(scriptPath), "Apply-ProcessProfile.ps1", StringComparison.OrdinalIgnoreCase) ? TimeSpan.FromMinutes(10)
        : TimeSpan.FromSeconds(45);
    public static bool StopWholeTree(string scriptPath) => !LaunchesRemovers(scriptPath);
#if ROO_INDUSTRIES_TEST_HOOKS
    private static readonly string[] DataScripts =
    [
        "Apply-ProcessProfile.ps1", "Get-GameTuneSessionStatus.ps1", "Get-ProcessClassification.ps1", "Invoke-BulkUninstall.ps1", "Invoke-OptimizerRequest.ps1",
        "Invoke-ProcessCpuSets.ps1", "Invoke-ProtectedGameSession.ps1", "Invoke-RemovalLeftovers.ps1", "Invoke-UninstallCleanupApplyPackage.ps1",
        "New-CleanupDeletionManifest.ps1", "New-UninstallCleanupExecutionPlan.ps1", "Preview-ProcessProfile.ps1", "Restore-ProcessProfileBackup.ps1",
        "Start-GameTuneSession.ps1", "Start-ProcessGovernorSession.ps1", "Stop-GameTuneSession.ps1", "Stop-ProcessGovernorSession.ps1",
    ];
    public static (string Name, object Value)[] WithTestData(string scriptPath, (string Name, object Value)[] parameters)
        => Array.Exists(DataScripts, name => string.Equals(name, Path.GetFileName(scriptPath), StringComparison.OrdinalIgnoreCase))
            ? [.. parameters, ("-FixtureDataRoot", RooIndustries.Optimizer.DataFolder.Root), ("-FixtureMarkerKey", RooIndustries.Optimizer.PolicyRootSecurity.MarkerKey), ("-AllowFixtureExecution", true)]
            : parameters;
#endif
}
