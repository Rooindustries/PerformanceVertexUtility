using System.Text;

public static class RooIndustriesPowerShellText
{
    public static string Literal(string value)
    {
        StringBuilder quoted = new StringBuilder("'");
        foreach (char letter in value)
        {
            if (letter == '\'' || letter == '‘' || letter == '’' || letter == '‚' || letter == '‛') quoted.Append(letter);
            quoted.Append(letter);
        }
        return quoted.Append('\'').ToString();
    }
}
