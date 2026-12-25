using System.Collections.Generic;

namespace RooIndustries.OptimizationSuite.Models;

public sealed class IssueModel
{
    public string? Code { get; set; }
    public string? Message { get; set; }
    public string? Severity { get; set; }
    public string? Source { get; set; }
    public string? Target { get; set; }
    public bool Blocking { get; set; }
    public string? RecommendedAction { get; set; }
}

public sealed class RecommendedAction
{
    public string? ActionId { get; set; }
    public string? Label { get; set; }
    public string? Risk { get; set; }
    public bool RequiresElevation { get; set; }
    public bool DryRun { get; set; }
    public string? Reason { get; set; }

    public string DisplayStatus => (Risk ?? string.Empty).ToLowerInvariant() switch
    {
        "medium" => "Review first",
        "safe" or "low" => "Safe check",
        "high" => "Needs attention",
        _ => "Review",
    };
}
