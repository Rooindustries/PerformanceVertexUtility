using System;
using System.Runtime.InteropServices;

public static class RooIndustriesStandbyMemoryHelper
{
    [DllImport("ntdll.dll")]
    private static extern int NtSetSystemInformation(
        int systemInformationClass,
        ref int command,
        int commandLength);

    public static int Main(string[] args)
    {
        if (args.Length != 1 || !String.Equals(args[0], "--purge-standby-list", StringComparison.OrdinalIgnoreCase))
        {
            Console.Error.WriteLine("Usage: RooIndustriesStandbyMemoryHelper --purge-standby-list");
            return 64;
        }

        const int purgeStandbyList = 4;
        int command = purgeStandbyList;
        int status = NtSetSystemInformation(80, ref command, sizeof(int));
        Console.WriteLine("NtSetSystemInformation(SystemMemoryListInformation) status=0x" + status.ToString("X8"));
        return status == 0 ? 0 : 1;
    }
}
