using System;

namespace RooIndustries.OptimizationSuite.ViewModels;

public sealed record MetricTile(string Label, string Value, string? Caption);

public sealed record StatusLine(string Label, string Value, string State)
{
    public override string ToString() => Label + ": " + Value;
}

public sealed record GameAppRow(string Name, string Role, string Priority, string Cpu, string Ram, string Plan, string PlanState)
{
    public string PlanWithRam => Plan + " / " + Ram;
}

public enum UndoKind { None, GamePriority, BackgroundLimits, BackgroundPriorities, PauseRules, RetryRules, StopGame, ProcessChange, OpenGames, OpenProcesses, OpenWindowsProfile, OpenWindowsRecovery, OpenBios }

public sealed record UndoRow(string Label, string Value, string State, UndoKind Kind = UndoKind.None, string? Target = null, string? Path = null)
{
    public bool HasAction => Kind != UndoKind.None;
    public bool Opens => Kind is UndoKind.OpenGames or UndoKind.OpenProcesses or UndoKind.OpenWindowsProfile or UndoKind.OpenWindowsRecovery or UndoKind.OpenBios;
    public string Action => Kind == UndoKind.OpenWindowsProfile ? "Review undo" : Opens ? "Open" : "Undo";
    public string ActionName => Action + " " + Label + (Path is null ? "" : ", " + Path);
    public string ValueName => Path is null ? Value : Value + ", " + Path;
}

public sealed record AuditRow(
    string Time,
    string Action,
    string ActionState,
    string Target,
    string Change,
    string RestoreText,
    string RestoreState,
    string? Path = null)
{
    public string ChangeName => Path is null ? Change : Change + ", " + Path;
    public string Source => (Target + " ").StartsWith(Action + " ", StringComparison.OrdinalIgnoreCase) ? "" : " · " + Action;
}
