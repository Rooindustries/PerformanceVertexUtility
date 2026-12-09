using System.Text;

public static class RooIndustriesEarlierTimerScript
{
    public static string Text(string assembly, string launcher, bool bundled, string root, bool quoteOnly, Func<string, string> digest)
    {
        string Literal(string value) => quoteOnly || value.All(char.IsAscii) ? "'" + value.Replace("'", "''", StringComparison.Ordinal) + "'"
            : "([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" + Convert.ToBase64String(Encoding.UTF8.GetBytes(value)) + "')))";
        string Verify(string file) => "if((Get-FileHash -LiteralPath " + Literal(file) + " -Algorithm SHA256).Hash -cne " + digest(file) + "){throw 'The timer helper changed; review its startup registration again.'}\n";
        return "$ErrorActionPreference='Stop'\n" + Verify(assembly) + (bundled ? Verify(launcher) : "") + "& " + Literal(launcher) + (bundled ? "" : " " + Literal(assembly)) + " '--timer-autostart' " + Literal(root) + "\nexit $LASTEXITCODE\n";
    }
}
