function Set-TweakSectionLayout($Window){
    $compact=[Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::AutomationIdProperty,'WindowsTweakCompactSection')
    if(-not $Window.FindFirst([Windows.Automation.TreeScope]::Descendants,$compact)){return}
    if(-not ('RooIndustriesSectionWindow' -as [type])){
        Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class RooIndustriesSectionWindow {
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll", SetLastError=true)]
    static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
    public static void Resize(IntPtr window) {
        const int SW_RESTORE = 9;
        const uint SWP_NOZORDER = 4, SWP_NOSENDCHANGING = 0x400;
        ShowWindow(window, SW_RESTORE);
        int dpi = (int)GetDpiForWindow(window);
        if (!SetWindowPos(window, IntPtr.Zero, 0, 0, 1440 * dpi / 96, 1080 * dpi / 96, SWP_NOZORDER | SWP_NOSENDCHANGING))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    }
}
'@
    }
    [RooIndustriesSectionWindow]::Resize([IntPtr]$Window.Current.NativeWindowHandle)
}
