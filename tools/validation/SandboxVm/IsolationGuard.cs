#nullable enable
using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Microsoft.Win32;

static class RooIndustriesIsolationGuard
{
    [ModuleInitializer]
    internal static void Refuse()
    {
        if (!OperatingSystem.IsWindows() || ThrowawayWindows() || HardwareRun()) return;
        Console.Error.WriteLine("This validation code runs only inside the throwaway validation VM, never on this PC. From an administrator PowerShell run: tools\\validation\\SandboxVm\\Invoke-IsolatedValidation.ps1 -Command dotnet,run,--project,<this project>,--,<its arguments>. A suite on tools\\validation\\SandboxVm\\hardware-list.json runs on the PC itself only through tools\\validation\\SandboxVm\\Invoke-HardwareSuite.ps1 after a start with the hypervisor off.");
        Environment.Exit(3);
    }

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
        string? token = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_HARDWARE_TOKEN");
        string lockPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "RooIndustriesHardwareRun.lock");
        if (string.IsNullOrEmpty(token) || !File.Exists(lockPath)) return false;
        try
        {
            using (new FileStream(lockPath, FileMode.Open, FileAccess.Read, FileShare.None)) return false;
        }
        catch (IOException)
        {
        }
        catch (UnauthorizedAccessException)
        {
            return false;
        }
        try
        {
            return File.ReadAllText(lockPath).Trim() == token;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }
}
