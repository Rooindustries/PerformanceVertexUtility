using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class LoadingWindows
{
    delegate bool Visitor(IntPtr window, IntPtr data);
    [DllImport("user32.dll")] static extern bool EnumWindows(Visitor visit, IntPtr data);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out int pid);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr window, StringBuilder text, int size);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr window, int attribute, out int value, int size);

    public static string[] Describe(int pid)
    {
        var rows = new List<string>();
        EnumWindows(delegate(IntPtr window, IntPtr data) {
            int owner, cloaked;
            GetWindowThreadProcessId(window, out owner);
            if (owner != pid) return true;
            var title = new StringBuilder(512);
            GetWindowText(window, title, title.Capacity);
            string cloak = DwmGetWindowAttribute(window, 14, out cloaked, 4) == 0 ? cloaked.ToString() : "unknown";
            rows.Add(window + " visible=" + IsWindowVisible(window) + " minimized=" + IsIconic(window) + " cloaked=" + cloak + " title=" + title);
            return true;
        }, IntPtr.Zero);
        return rows.ToArray();
    }
}
