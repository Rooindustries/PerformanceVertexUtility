namespace RooIndustries.Optimizer;

public static class GovernorLog
{
    public const long Limit = 256 * 1024;

    public static void Write(string policyRoot, string message)
    {
        try
        {
            if (!Directory.Exists(policyRoot)) return;
            var path = Path.Combine(policyRoot, "logs", "governor.log");
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            var file = new FileInfo(path);
            if (file.Exists && file.Length > Limit) RooIndustriesFileReplace.Rotate(path, path + ".1");
            File.AppendAllText(path, DateTime.UtcNow.ToString("o") + " " + message + Environment.NewLine);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
}
