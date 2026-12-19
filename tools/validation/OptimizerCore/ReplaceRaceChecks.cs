using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class ReplaceRaceChecks
{
    public static void Run(Action<bool, string> check)
    {
        Race(check, "Read", path => { OperationFiles.Read<Dictionary<string, int>>(path); OperationFiles.HashFile(path); });
        Race(check, "ReadAllText", path => OperationFiles.ReadAllText(path));
        Race(check, "ReadAllBytes", path => OperationFiles.ReadAllBytes(path));
        Mapped(check);
    }

    internal static void InFolder(string parent, string name, Action<string> row)
    {
        var root = Directory.CreateDirectory(Path.Combine(parent, name + "-" + Guid.NewGuid().ToString("N"))).FullName;
        Exception? folderFailure = null;
        try
        {
            row(root);
        }
        catch (Exception error)
        {
            folderFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Directory.Delete(root, true);
            }
            catch (Exception error) when (folderFailure is not null)
            {
                throw new AggregateException("The replace race checks failed and their cleanup was not complete.", folderFailure, error);
            }
        }
    }

    private static void Mapped(Action<bool, string> check)
    {
        var image = File.ReadAllBytes(Environment.ProcessPath!);
        string Replace(string path)
        {
            try { OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = 2 }); return "written"; }
            catch (Exception error) { return $"{error.GetType().Name} 0x{error.HResult:X8}: {error.Message}"; }
        }
        bool Kept(string path, byte[] previous) => File.ReadAllBytes(path).SequenceEqual(previous)
            && !Directory.GetFiles(Path.GetDirectoryName(path)!, "*.tmp").Any();
        const string Denied = "UnauthorizedAccessException 0x80070005";
#if GOVERNOR_TEST_HOOKS
        void Hide(string root, string path, bool on)
        {
            using var identity = WindowsIdentity.GetCurrent();
            var user = identity.User!;
            var list = new FileSystemAccessRule(
                user, FileSystemRights.ListDirectory, AccessControlType.Deny);
            var read = new FileSystemAccessRule(
                user, FileSystemRights.ReadAttributes, AccessControlType.Deny);
            var (folder, file) = (new DirectoryInfo(root), new FileInfo(path));
            var (folderAcl, fileAcl) = (folder.GetAccessControl(), file.GetAccessControl());
            if (on) { folderAcl.AddAccessRule(list); fileAcl.AddAccessRule(read); }
            else { folderAcl.RemoveAccessRule(list); fileAcl.RemoveAccessRule(read); }
            file.SetAccessControl(fileAcl);
            folder.SetAccessControl(folderAcl);
        }
#endif
        var clock = new Stopwatch();
        void Row(Action<string> row) => InFolder(Path.GetTempPath(), "roo-industries-mapped-replace",
            root => row(Path.Combine(root, "state.json")));
        bool Retrying(string path, int thread)
        {
            if (thread == 0 || !Directory.EnumerateFiles(Path.GetDirectoryName(path)!, "*.tmp").Any()) return false;
            using var self = Process.GetCurrentProcess();
            using var writer = self.Threads.Cast<ProcessThread>().FirstOrDefault(item => item.Id == thread);
            return writer is { ThreadState: System.Diagnostics.ThreadState.Wait, WaitReason: ThreadWaitReason.ExecutionDelay };
        }
        Row(path =>
        {
            string outcome;
            bool refused;
            using (var image = Image(path, 0, hold: true))
            {
                var thread = 0;
                var write = Task.Run(() => { Volatile.Write(ref thread, GetCurrentThreadId()); return Replace(path); });
                Exception? mappedRunFailure = null;
                try
                {
                    refused = SpinWait.SpinUntil(() => Retrying(path, Volatile.Read(ref thread)), 10000);
                }
                catch (Exception error)
                {
                    mappedRunFailure = error;
                    throw;
                }
                finally
                {
                    try
                    {
                        image.Release();
                        outcome = write.Result;
                    }
                    catch (Exception error) when (mappedRunFailure is not null)
                    {
                        throw new AggregateException("The replace race checks failed and their cleanup was not complete.", mappedRunFailure, error);
                    }
                }
            }
            check(refused && outcome == "written" && OperationFiles.Read<Dictionary<string, int>>(path)["value"] == 2,
                "A replace waits for an image mapping to close and publishes the new file: " + outcome.Split(':')[0]
                + (refused ? "" : " (the writer never reached its mapped-file retry)"));
        });
        Row(path =>
        {
            string outcome;
            using (Image(path, 8000)) { clock.Restart(); outcome = Replace(path); clock.Stop(); }
            check(outcome.StartsWith(Denied) && clock.Elapsed >= TimeSpan.FromSeconds(5) && Kept(path, image),
                $"An image held past 5 seconds preserves the old file: {outcome.Split(':')[0]} after {clock.ElapsedMilliseconds} ms");
        });
#if GOVERNOR_TEST_HOOKS
        Row(path =>
        {
            string outcome;
            using (Image(path, 8000))
            {
                OperationFiles.Writing = (target, _) =>
                {
                    if (target == path) Hide(Path.GetDirectoryName(path)!, path, true);
                };
                Exception? hookFailure = null;
                try
                {
                    clock.Restart();
                    outcome = Replace(path);
                    clock.Stop();
                }
                catch (Exception error)
                {
                    hookFailure = error;
                    throw;
                }
                finally
                {
                    try
                    {
                        OperationFiles.Writing = null;
                        Hide(Path.GetDirectoryName(path)!, path, false);
                    }
                    catch (Exception error) when (hookFailure is not null)
                    {
                        throw new AggregateException("The replace race checks failed and their cleanup was not complete.", hookFailure, error);
                    }
                }
            }
            check(outcome.StartsWith(Denied) && clock.Elapsed >= TimeSpan.FromSeconds(5) && Kept(path, image),
                $"Mapped file kept, temporary removed: {outcome.Split(':')[0]} after {clock.ElapsedMilliseconds} ms");
        });
#endif
        Row(path =>
        {
            Exception? mappedFailure = null;
            try
            {
                OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = 1 });
                var json = File.ReadAllBytes(path);
                File.SetAttributes(path, FileAttributes.ReadOnly);
                clock.Restart();
                var outcome = Replace(path);
                clock.Stop();
                check(outcome.StartsWith(Denied) && clock.Elapsed < TimeSpan.FromMilliseconds(100)
                    && Kept(path, json),
                    $"Read-only file refused immediately: {outcome.Split(':')[0]} after {clock.ElapsedMilliseconds} ms");
            }
            catch (Exception caught)
            {
                mappedFailure = caught;
                throw;
            }
            finally
            {
                try
                {
                    if (File.Exists(path)) File.SetAttributes(path, FileAttributes.Normal);
                }
                catch (Exception caught) when (mappedFailure is not null)
                {
                    throw new AggregateException("The replace race checks failed and their cleanup was not complete.", mappedFailure, caught);
                }
            }
        });
    }

    internal sealed class Holder(Process process) : IDisposable
    {
        public void Release() => process.StandardInput.WriteLine();

        public void Dispose()
        {
            process.StandardInput.Close();
            if (!process.WaitForExit(10000))
            {
                process.Kill();
                if (!process.WaitForExit(5000)) throw new TimeoutException("Image holder did not exit (" + RooIndustriesJobChild.Ended(process) + ").");
            }
            process.Dispose();
        }
    }

    internal static Holder Image(string path, int milliseconds, bool hold = false)
    {
        File.Copy(Environment.ProcessPath!, path, true);
        var start = new ProcessStartInfo(Environment.ProcessPath!)
        {
            RedirectStandardInput = true, RedirectStandardOutput = true, UseShellExecute = false,
            ArgumentList = { "--image-holder", path, milliseconds.ToString() }
        };
        var process = Process.Start(start)!;
        Exception? failure = null;
        try
        {
            RooIndustriesJobChild.Line(process, "The image holder", "mapped");
            var fault = Replaces(path);
            if (fault is not null) throw new InvalidOperationException("Image mapping failed: " + fault);
            var holder = new Holder(process);
            if (!hold) holder.Release();
            return holder;
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            if (failure is not null)
            {
                try { if (!process.HasExited) process.Kill(); if (!process.WaitForExit(5000)) throw new TimeoutException("Image holder did not exit (" + RooIndustriesJobChild.Ended(process) + ")."); }
                catch (Exception cleanup) { throw new AggregateException("The image holder failed and was not ended.", failure, cleanup); }
                finally { process.Dispose(); }
            }
        }
    }

    public static void HoldImage(string path, int milliseconds)
    {
        var image = LoadLibraryEx(path, IntPtr.Zero, Unresolved);
        if (image == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
        Console.WriteLine("mapped");
        Console.ReadLine();
        Thread.Sleep(milliseconds);
        FreeLibrary(image);
    }

    private static string? Replaces(string path)
    {
        var probe = path + ".probe";
        Exception? replacesFailure = null;
        try
        {
            using var file = CreateFile(probe, WriteAndDelete, 0, IntPtr.Zero, CreateNew, 0, IntPtr.Zero);
            if (file.IsInvalid) return "the probe file could not be created: error " + Marshal.GetLastWin32Error();
            var name = Encoding.Unicode.GetBytes(path);
            var offset = IntPtr.Size == 8 ? 20 : 12;
            var rename = new byte[offset + 4 + name.Length];
            rename[0] = ReplacePosix;
            BitConverter.TryWriteBytes(rename.AsSpan(offset - 4), name.Length);
            name.CopyTo(rename, offset);
            if (SetFileInformationByHandle(file, RenameInfoEx, rename, rename.Length)) return "replace succeeded";
            var error = Marshal.GetLastWin32Error();
            return error == 5 ? null : "the replace failed with error " + error + ", not access denied";
        }
        catch (Exception error)
        {
            replacesFailure = error;
            throw;
        }
        finally
        {
            try
            {
                File.Delete(probe);
            }
            catch (Exception error) when (replacesFailure is not null)
            {
                throw new AggregateException("The replace race checks failed and their cleanup was not complete.", replacesFailure, error);
            }
        }
    }

    private const uint WriteAndDelete = 0x40010000, CreateNew = 1;
    private const int RenameInfoEx = 22;
    private const byte ReplacePosix = 3;
    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(
        string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, byte[] data, int size);
    private const uint Unresolved = 1;
    [DllImport("kernel32.dll", EntryPoint = "LoadLibraryExW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr LoadLibraryEx(string path, IntPtr file, uint flags);
    [DllImport("kernel32.dll")]
    private static extern bool FreeLibrary(IntPtr module);
    [DllImport("kernel32.dll")]
    private static extern int GetCurrentThreadId();

    private static void Race(Action<bool, string> check, string name, Action<string> read)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-replace-race-" + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(root, "state.json");
        Exception? raceFailure = null;
        try
        {
            Directory.CreateDirectory(root);
            OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = 0 });
            var stop = DateTime.UtcNow.AddSeconds(3);
            var writes = 0; var writeFailures = 0; var reads = 0; var readFailures = 0; var failure = "";
            var reader = Task.Run(() =>
            {
                while (DateTime.UtcNow < stop)
                {
                    try { read(path); reads++; }
                    catch (IOException error)
                    {
                        if (++readFailures == 1) Console.WriteLine($"First {name} failure: {error.GetType().Name} (0x{error.HResult:X8}) {error.StackTrace}");
                    }
                }
            });
            var writer = Task.Run(() =>
            {
                var value = 0;
                while (DateTime.UtcNow < stop)
                {
                    try { OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = ++value }); writes++; }
                    catch (Exception error) { writeFailures++; failure = error.GetType().Name + ": " + error.Message; }
                }
            });
            Task.WaitAll(reader, writer);
            var counts = $"writes={writes} writeFailures={writeFailures} reads={reads} readFailures={readFailures}";
            Console.WriteLine($"Replace race, {name}: {counts} {failure}");
            check(writes > 100 && reads > 100 && writeFailures == 0 && readFailures == 0,
                $"OperationFiles.{name} never fails or makes a concurrent atomic replace fail");
        }
        catch (Exception error)
        {
            raceFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Directory.Delete(root, true);
            }
            catch (Exception error) when (raceFailure is not null)
            {
                throw new AggregateException("The replace race checks failed and their cleanup was not complete.", raceFailure, error);
            }
        }
    }
}
