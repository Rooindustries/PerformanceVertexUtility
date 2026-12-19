using System.Diagnostics;
using RooIndustries.Optimizer;

static class KilledWriterChecks
{
    private sealed record Generation(int Number, int Check);

    public static void Child(string path)
    {
        for (var number = 1; ; number++)
        {
            OperationFiles.Write(path, new Generation(number, number));
            if (number == 1) Console.WriteLine("ready");
        }
    }

    public static void Run(Action<bool, string> check, string? folder = null)
    {
        var name = "roo-industries-killed-writer-" + Guid.NewGuid().ToString("N");
        var root = Path.Combine(folder ?? Path.GetTempPath(), name);
        var path = Path.Combine(root, "state.json");
        var executable = Environment.ProcessPath ?? throw new InvalidOperationException("No writer executable.");
        var random = new Random();
        int kills = 0, unreadable = 0, samples = 0, absent = 0;
        var failure = "";
        Exception? runFailure = null;
        try
        {
            Directory.CreateDirectory(root);
            OperationFiles.Write(path, new Generation(0, 0));
            var stop = DateTime.UtcNow.AddSeconds(3);
            var writer = Task.Run(() =>
            {
                for (var number = 1; DateTime.UtcNow < stop; number++) OperationFiles.Write(path, new Generation(number, number));
            });
            while (!writer.IsCompleted) { samples++; if (!File.Exists(path)) absent++; }
            writer.Wait();
            for (var attempt = 0; attempt < 100; attempt++)
            {
                var start = new ProcessStartInfo(executable) { RedirectStandardOutput = true, UseShellExecute = false };
                start.ArgumentList.Add("--killed-writer-child");
                start.ArgumentList.Add(path);
                using var child = Process.Start(start) ?? throw new InvalidOperationException("No writer started.");
                Exception? writerFailure = null;
                try
                {
                    RooIndustriesJobChild.Line(child, "The writer", "ready");
                    Thread.Sleep(random.Next(1, 60));
                }
                catch (Exception error) { writerFailure = error; throw; }
                finally { try { child.Kill(); if (!child.WaitForExit(10000)) throw new TimeoutException("The killed writer did not exit 10 s after it was ended (" + RooIndustriesJobChild.Ended(child) + ")"); } catch (Exception error) when (writerFailure is not null) { throw new AggregateException("The killed writer check failed and its cleanup was not complete.", writerFailure, error); } }
                kills++;
                try
                {
                    var saved = OperationFiles.Deserialize<Generation>(File.ReadAllBytes(path));
                    if (saved.Check != saved.Number) throw new InvalidDataException("The saved generation is mixed.");
                }
                catch (Exception error) { unreadable++; failure = error.GetType().Name + ": " + error.Message; }
            }
        }
        catch (Exception error)
        {
            runFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Directory.Delete(root, true);
            }
            catch (Exception error) when (runFailure is not null)
            {
                throw new AggregateException("The killed writer checks failed and their cleanup was not complete.", runFailure, error);
            }
        }
        Console.WriteLine($"Killed writer: samples={samples} absent={absent} kills={kills} unreadable={unreadable} {failure}");
        check(samples > 1000 && absent == 0, "A file being replaced is never missing, even for an instant");
        check(kills == 100 && unreadable == 0, "A writer killed at any point of a replace leaves a whole readable generation");
    }
}
