using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

public static class RooIndustriesFileReplace
{
    private static readonly TimeSpan Bound = TimeSpan.FromSeconds(2);
    private static readonly TimeSpan Grace = TimeSpan.FromMilliseconds(100);
    private const int SharingViolation = unchecked((int)0x80070020);
    private const int Waiting = 0, AtOnce = 1, Pass = 2, Inherit = 3;
    private static readonly Dictionary<string, Episode> refused = new Dictionary<string, Episode>(StringComparer.OrdinalIgnoreCase);
    private static readonly Dictionary<string, Drain> drains = new Dictionary<string, Drain>(StringComparer.OrdinalIgnoreCase);
    private static bool waitByDefault;
    [ThreadStatic] private static Scope current;

    public sealed class Deferred : IOException
    {
        public Deferred(string message, Exception inner) : base(message, inner) { HResult = SharingViolation; }
    }

    private sealed class Refusal : IOException
    {
        public Refusal(string message, Exception inner) : base(message, inner) { HResult = inner.HResult; }
    }

    private sealed class Episode
    {
        public readonly Stopwatch Held = Stopwatch.StartNew();
        public Exception Last;
    }

    private sealed class Drain
    {
        public Task<string> Tail = Task.FromResult<string>(null);
        public DateTime Deadline = DateTime.MinValue;
        public bool Settling;
        public int Pending;
        public string Failure;
    }

    private sealed class Scope : IDisposable
    {
        public readonly Scope Outer = current;
        public readonly int Mode;
        public readonly DateTime Until;
        public readonly Dictionary<string, Exception> Refused = new Dictionary<string, Exception>(StringComparer.OrdinalIgnoreCase);
        public TimeSpan Waited;
        public Scope(int mode, DateTime until) { Mode = mode; Until = until; current = this; }
        public void Dispose() { current = Outer; }
    }

    public static void WaitByDefault() { waitByDefault = true; }

    public static IDisposable Wait() { return new Scope(Waiting, DateTime.MinValue); }

    public static IDisposable FailAtOnce() { return new Scope(AtOnce, DateTime.MinValue); }

    public static IDisposable Defer() { return new Scope(Pass, DateTime.MinValue); }

    public static IDisposable Attempt() { return new Scope(Inherit, DateTime.MinValue); }

    public static bool Refused(Exception error) { return error is Deferred || error is Refusal; }

    public static void Run(string target, Action replace)
    {
        target = Path.GetFullPath(target);
        for (Scope scope = current; scope != null; scope = scope.Outer)
        {
            Exception earlier;
            if (scope.Refused.TryGetValue(target, out earlier)) throw earlier;
        }
        Scope mode = Mode();
        while (true)
        {
            Episode episode;
            lock (refused) refused.TryGetValue(target, out episode);
            if (episode != null) Expire(target, episode);
            try
            {
                replace();
                return;
            }
            catch (Exception error)
            {
                if (error.HResult != SharingViolation)
                {
                    Published(target);
                    throw;
                }
                if (mode != null ? mode.Mode == AtOnce : !waitByDefault)
                {
                    Remember(target, error);
                    throw;
                }
                lock (refused) if (!refused.TryGetValue(target, out episode)) refused[target] = episode = new Episode();
                episode.Last = error;
                Expire(target, episode);
                if (mode != null && mode.Mode == Pass && mode.Waited >= Grace)
                {
                    Deferred deferred = new Deferred("Another program has " + target + " open, so it is saved again at the next check: " + error.Message, error);
                    Remember(target, deferred);
                    throw deferred;
                }
                Stopwatch slept = Stopwatch.StartNew();
                Thread.Sleep(25);
                if (mode != null) mode.Waited += slept.Elapsed;
            }
        }
    }

    private static Scope Mode()
    {
        for (Scope scope = current; scope != null; scope = scope.Outer)
            if (scope.Mode != Inherit) return scope;
        return null;
    }

    private static void Remember(string target, Exception error)
    {
        for (Scope scope = current; scope != null; scope = scope.Outer)
        {
            if (scope.Mode != Inherit && scope.Mode != Pass) continue;
            scope.Refused[target] = error;
            return;
        }
    }

    private static void Expire(string target, Episode episode)
    {
        DateTime until = DateTime.MinValue;
        for (Scope scope = current; scope != null && until == DateTime.MinValue; scope = scope.Outer) until = scope.Until;
        if (episode.Held.Elapsed < Bound && (until == DateTime.MinValue || DateTime.UtcNow < until)) return;
        Published(target);
        string seconds = Math.Round(episode.Held.Elapsed.TotalSeconds, 1).ToString(System.Globalization.CultureInfo.InvariantCulture);
        Refusal refusal = new Refusal("Another program kept " + target + " open for " + seconds + " s, so it could not be replaced: " + episode.Last.Message, episode.Last);
        Remember(target, refusal);
        throw refusal;
    }

    public static void Published(string target)
    {
        lock (refused) refused.Remove(Path.GetFullPath(target));
    }

    public static bool Saved(Action write)
    {
        try
        {
            write();
            return true;
        }
        catch (Deferred)
        {
            return false;
        }
    }

    public static Task<string> Later(string path, Func<string> write)
    {
        string full = Path.GetFullPath(path);
        lock (drains)
        {
            Drain drain;
            if (!drains.TryGetValue(full, out drain)) drains[full] = drain = new Drain();
            drain.Pending++;
            if (drain.Deadline == DateTime.MinValue) drain.Deadline = DateTime.UtcNow + Bound;
            drain.Tail = drain.Tail.ContinueWith(delegate(Task<string> previous) { return Execute(drain, write); }, TaskScheduler.Default);
            return drain.Tail;
        }
    }

    public static Task<string> Settle(string path)
    {
        string full = Path.GetFullPath(path);
        Drain drain;
        Task<string> tail;
        lock (drains)
        {
            if (!drains.TryGetValue(full, out drain) || drain.Pending == 0) return Task.FromResult<string>(null);
            if (!drain.Settling)
            {
                if (drain.Deadline == DateTime.MinValue || drain.Deadline > DateTime.UtcNow + Bound) drain.Deadline = DateTime.UtcNow + Bound;
                drain.Failure = null;
            }
            drain.Settling = true;
            tail = drain.Tail;
        }
        return tail.ContinueWith(delegate(Task<string> done)
        {
            lock (drains)
            {
                string failure = drain.Failure;
                drain.Settling = false;
                drain.Failure = null;
                if (drain.Pending == 0) drain.Deadline = DateTime.MinValue;
                return failure;
            }
        }, TaskScheduler.Default);
    }

    private static string Execute(Drain drain, Func<string> write)
    {
        DateTime deadline;
        lock (drains)
        {
            if (drain.Deadline == DateTime.MinValue) drain.Deadline = DateTime.UtcNow + Bound;
            deadline = drain.Deadline;
        }
        string error;
        using (new Scope(Waiting, deadline)) error = write();
        lock (drains)
        {
            drain.Pending--;
            if (error != null) drain.Failure = error;
            if (!drain.Settling && (error == null || drain.Pending == 0)) drain.Deadline = DateTime.MinValue;
        }
        return error;
    }

    public static void Move(string source, string target)
    {
        using (SafeFileHandle file = Open(source)) Run(target, delegate { Rename(file, target); });
        Published(target);
    }

    public static bool Rotate(string source, string target)
    {
        try
        {
            using (SafeFileHandle file = Open(source)) Rename(file, target);
            return true;
        }
        catch (Exception error)
        {
            if (error.HResult != SharingViolation) throw;
            return false;
        }
    }

    private static SafeFileHandle Open(string source)
    {
        SafeFileHandle file = CreateFile(source, 0x10000, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero, FileMode.Open, 0x200000, IntPtr.Zero);
        if (!file.IsInvalid) return file;
        Exception error = Marshal.GetExceptionForHR(Marshal.GetHRForLastWin32Error());
        throw new Refusal("Could not open " + source + " to move it: " + error.Message, error);
    }

    private static void Rename(SafeFileHandle file, string target)
    {
        byte[] name = System.Text.Encoding.Unicode.GetBytes(Path.GetFullPath(target));
        int offset = IntPtr.Size == 8 ? 20 : 12;
        byte[] rename = new byte[offset + name.Length + 8];
        rename[0] = 3;
        BitConverter.GetBytes(name.Length).CopyTo(rename, offset - 4);
        name.CopyTo(rename, offset);
        if (SetFileInformationByHandle(file, 22, rename, rename.Length)) return;
        int unsupported = Marshal.GetLastWin32Error();
        if (unsupported != 1 && unsupported != 50 && unsupported != 87) Fail();
        rename[0] = 1;
        if (!SetFileInformationByHandle(file, 3, rename, rename.Length)) Fail();
    }

    private static void Fail()
    {
        Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error());
    }

    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(
        string path, int access, FileShare share, IntPtr security, FileMode mode, int flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, byte[] information, int length);
}
