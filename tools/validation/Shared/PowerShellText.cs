using System.Text;

public static class RooIndustriesPowerShellText
{
    public static string Literal(string value)
    {
        StringBuilder quoted = new StringBuilder("'");
        foreach (char letter in value)
        {
            if (letter == '\'' || letter == '\u2018' || letter == '\u2019' || letter == '\u201A' || letter == '\u201B') quoted.Append(letter);
            quoted.Append(letter);
        }
        return quoted.Append('\'').ToString();
    }
}
