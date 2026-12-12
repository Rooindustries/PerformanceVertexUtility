using System.ComponentModel;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;
using RooIndustries.Storage;

static class PublicationAccessChecks
{
    public static void Run(Action<bool, string> check, string folder, string governor)
    {
        var type = Assembly.LoadFrom(governor).GetType("RooIndustries.Storage.Publication", true)!;
        using var user = StandardUser();
        Mutex Secure() => Publication.Open(PolicyRootSecurity.MarkerName(folder));
        Mutex Governor()
        {
            var key = type.GetMethod("Marker")!.Invoke(null, [folder]);
            return (Mutex)type.GetMethod("Open")!.Invoke(null, [key])!;
        }
        Mutex App() => WindowsIdentity.RunImpersonated(user, () =>
        {
            if (PolicyRootSecurity.Elevated()) throw new IOException("The app still has administrator rights.");
            return Publication.Open(Publication.Marker(folder));
        });

        foreach (var (name, open) in new (string, Func<Mutex>)[]
            { ("backend", Secure), ("governor", Governor), ("app", App) })
        {
            check(Contends(Secure, open), $"The {name} opens the mutex created by the folder copy");
            check(Contends(open, Secure), $"The folder copy opens the mutex created by the {name}");
        }

        var path = Path.Combine(folder, "timeout.json");
        File.WriteAllText(path, "old");
        using var held = Secure();
        held.WaitOne();
        try
        {
            var clock = Stopwatch.StartNew();
            var refused = Task.Run(() =>
            {
                try { OperationFiles.WriteBytes(path, "new"u8.ToArray()); return false; }
                catch (IOException error) { return error.Message.Contains("moving its data folder"); }
            }).WaitAsync(TimeSpan.FromSeconds(15)).GetAwaiter().GetResult();
            check(refused && clock.ElapsedMilliseconds >= 5000 && File.ReadAllText(path) == "old",
                "A save blocked by a move times out and leaves the old file intact");
        }
        finally { held.ReleaseMutex(); }
    }

    private static bool Contends(Func<Mutex> first, Func<Mutex> second)
    {
        using var held = first();
        held.WaitOne();
        try
        {
            return Task.Factory.StartNew(() =>
            {
                using var other = second();
                if (!other.WaitOne(0)) return true;
                other.ReleaseMutex();
                return false;
            }, TaskCreationOptions.LongRunning).GetAwaiter().GetResult();
        }
        finally { held.ReleaseMutex(); }
    }

    private static SafeAccessTokenHandle StandardUser()
    {
        using var identity = WindowsIdentity.GetCurrent(TokenAccessLevels.AllAccess);
        using var admins = new Group(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
        if (!CreateRestrictedToken(identity.AccessToken, 1, 1, [admins.Value], 0, IntPtr.Zero, 0, IntPtr.Zero,
            out var token)) throw new Win32Exception();
        using var medium = new Group(new SecurityIdentifier("S-1-16-8192"));
        medium.Value.Attributes = 0x20;
        if (SetTokenInformation(token, 25, ref medium.Value, Marshal.SizeOf<GroupInfo>() + medium.Length)) return token;
        var error = new Win32Exception();
        token.Dispose();
        throw error;
    }

    private sealed class Group : IDisposable
    {
        internal GroupInfo Value;
        internal readonly int Length;

        internal Group(SecurityIdentifier sid)
        {
            Length = sid.BinaryLength;
            var bytes = new byte[Length];
            sid.GetBinaryForm(bytes, 0);
            Value.Sid = Marshal.AllocHGlobal(Length);
            Marshal.Copy(bytes, 0, Value.Sid, Length);
        }

        public void Dispose() => Marshal.FreeHGlobal(Value.Sid);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct GroupInfo { internal IntPtr Sid; internal uint Attributes; }

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool CreateRestrictedToken(SafeAccessTokenHandle token, uint flags, uint count,
        GroupInfo[] disable, uint delete, IntPtr privileges, uint restrict, IntPtr groups,
        out SafeAccessTokenHandle user);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetTokenInformation(SafeAccessTokenHandle token, int kind,
        ref GroupInfo value, int size);
}
