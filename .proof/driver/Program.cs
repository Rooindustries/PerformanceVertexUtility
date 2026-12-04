using System.Diagnostics;
var read = 0;
foreach (var (label, file, arguments) in new[] { ("a child that exits at once", Path.Combine(Environment.SystemDirectory, "cmd.exe"), "/c exit 0"), ("a child that never loads the .NET runtime", Path.Combine(Environment.SystemDirectory, "PING.EXE"), "-n 30 127.0.0.1") })
{
    var info = new ProcessStartInfo(file, arguments) { UseShellExecute = false, CreateNoWindow = true };
    using var child = Process.Start(info)!;
    if (label.Contains("exits")) child.WaitForExit();
    var clock = Stopwatch.StartNew();
#if BEFORE
    ProcessEnvironmentReader.Running(child);
    var returned = "the wait returned after " + clock.ElapsedMilliseconds + " ms, child exited " + child.HasExited;
    string outcome;
    try { outcome = "read " + ProcessEnvironmentReader.Read(child.Id).Variables.Count + " variables"; } catch (Exception error) { outcome = "read threw " + error.GetType().Name + ": " + error.Message; }
    read++;
    Console.WriteLine("RED " + label + ": " + returned + ", then the caller read the child (" + outcome + ")");
#else
    var seen = ProcessEnvironmentReader.Launched(child);
    Console.WriteLine("GREEN " + label + ": no read of the child, " + seen.Variables.Count + " launch variables in " + clock.ElapsedMilliseconds + " ms");
#endif
    if (!child.HasExited) child.Kill();
}
return read == 0 ? 0 : 1;
