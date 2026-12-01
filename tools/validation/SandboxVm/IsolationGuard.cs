#nullable enable
using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32;

static class RooIndustriesIsolationGuard
{
    [ModuleInitializer]
    internal static void Refuse()
    {
        if (Checked) return;
        Checked = true;
        if (!OperatingSystem.IsWindows() || ThrowawayWindows() || HardwareRun()) return;
        Console.Error.WriteLine("This validation code runs only inside the throwaway validation VM, never on this PC. From an administrator PowerShell run: tools\\validation\\SandboxVm\\Invoke-IsolatedValidation.ps1 -Command dotnet,run,--project,<this project>,--,<its arguments>. A suite on tools\\validation\\SandboxVm\\hardware-list.json runs on the PC itself only through tools\\validation\\SandboxVm\\Invoke-HardwareSuite.ps1 while no validation VM is running.");
        Environment.Exit(3);
    }

    static bool Checked;

    static bool Pretend => Environment.GetEnvironmentVariable("ROO_INDUSTRIES_VALIDATION_PRETEND_HOST") == "1";

    [SupportedOSPlatform("windows")]
    static object? Value(string path, string name)
    {
        using RegistryKey? key = Registry.LocalMachine.OpenSubKey(path);
        return key?.GetValue(name);
    }

    [SupportedOSPlatform("windows")]
    static bool ThrowawayWindows() =>
        !Pretend
        && Value(@"HARDWARE\DESCRIPTION\System\BIOS", "SystemManufacturer") as string == "Microsoft Corporation"
        && Value(@"HARDWARE\DESCRIPTION\System\BIOS", "SystemProductName") as string == "Virtual Machine"
        && (Value(@"SOFTWARE\RooIndustriesValidationGuest", "Guest") is int guest && guest == 1
            || (Environment.GetEnvironmentVariable("ImageOS", EnvironmentVariableTarget.Machine) ?? "").StartsWith("win", StringComparison.Ordinal));

    static bool HardwareRun()
    {
        string? name = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_HARDWARE_JOB");
        if (name is null || !System.Text.RegularExpressions.Regex.IsMatch(name, @"^Global\\RooIndustriesHardwareRun-[0-9a-f]{32}$")) return false;
        IntPtr job = OpenJobObjectW(4, false, name);
        if (job == IntPtr.Zero) return false;
        try { return IsProcessInJob(GetCurrentProcess(), job, out var inside) && inside; }
        finally { CloseHandle(job); }
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr OpenJobObjectW(uint access, bool inherit, string name);
    [DllImport("kernel32.dll")] static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
}
