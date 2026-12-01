#nullable enable
using System.Runtime.InteropServices;
using System.Text.Json;

namespace RooIndustries.Optimizer;

static class AudioEndpointControl
{
    private static readonly PropertyKey DisableSysFx = new() { Format = new("1da5d803-d492-4edd-8c23-e0c0ffee7f0e"), Id = 5 };
    public static TweakControlRead Read(ControlAddress address)
    {
        var values = new SortedDictionary<string, uint?>(StringComparer.Ordinal); var present = new List<string>();
        var enumerator = (IDeviceEnumerator)new DeviceEnumerator();
        try
        {
            Marshal.ThrowExceptionForHR(enumerator.EnumAudioEndpoints(Flow(address), 15, out var endpoints));
            try
            {
                Marshal.ThrowExceptionForHR(endpoints.GetCount(out var count));
                for (uint index = 0; index < count; index++)
                {
                    Marshal.ThrowExceptionForHR(endpoints.Item(index, out var device));
                    try
                    {
                        Marshal.ThrowExceptionForHR(device.GetId(out var id));
                        Marshal.ThrowExceptionForHR(device.GetState(out var state));
                        values[id] = Get(device);
                        if (state == 1) present.Add(id);
                    }
                    finally { Marshal.ReleaseComObject(device); }
                }
            }
            finally { Marshal.ReleaseComObject(endpoints); }
        }
        finally { Marshal.ReleaseComObject(enumerator); }
        if (values.Count == 0) throw new InvalidDataException("No devices expose this setting.");
        var identity = address.Kind + ":" + address.Target + ":" + address.Property;
        return new(address, identity, identity + ":" + string.Join('|', values.Keys), ControlValues.From(values), Present: present.Order(StringComparer.Ordinal).ToArray());
    }
    public static void Write(TweakControlRead before, JsonElement after)
    {
        if (after.ValueKind != JsonValueKind.Object || after.EnumerateObject().Any(endpoint => !before.Value.TryGetProperty(endpoint.Name, out _)))
            throw new InvalidDataException("The selected device values are incomplete.");
        var enumerator = (IDeviceEnumerator)new DeviceEnumerator();
        try
        {
            foreach (var endpoint in after.EnumerateObject().Where(endpoint => !ControlValues.Equal(endpoint.Value, before.Value.GetProperty(endpoint.Name))))
            {
                var value = new PropVariant();
                if (endpoint.Value.ValueKind != JsonValueKind.Null) { value.Type = 19; value.Data = (IntPtr)endpoint.Value.GetUInt32(); }
                Marshal.ThrowExceptionForHR(enumerator.GetDevice(endpoint.Name, out var device));
                try
                {
                    Marshal.ThrowExceptionForHR(device.OpenPropertyStore(2, out var store));
                    try
                    {
                        var key = DisableSysFx;
                        Marshal.ThrowExceptionForHR(store.SetValue(ref key, ref value));
                        Marshal.ThrowExceptionForHR(store.Commit());
                    }
                    finally { Marshal.ReleaseComObject(store); }
                }
                finally { Marshal.ReleaseComObject(device); }
            }
        }
        finally { Marshal.ReleaseComObject(enumerator); }
    }
    private static int Flow(ControlAddress address) => address is { Target: "render" or "capture", Property: "disable-sysfx" }
        ? address.Target == "render" ? 0 : 1 : throw new InvalidDataException("An explicit Windows control identity is required.");
    private static uint? Get(IDevice device)
    {
        Marshal.ThrowExceptionForHR(device.OpenPropertyStore(0, out var store));
        var value = new PropVariant();
        try
        {
            var key = DisableSysFx;
            Marshal.ThrowExceptionForHR(store.GetValue(ref key, out value));
            return value.Type switch
            {
                0 => null,
                19 => unchecked((uint)value.Data.ToInt64()),
                _ => throw new InvalidDataException("The selected device values are incomplete."),
            };
        }
        finally { PropVariantClear(ref value); Marshal.ReleaseComObject(store); }
    }
    [StructLayout(LayoutKind.Sequential)] private struct PropertyKey { public Guid Format; public int Id; }
    [StructLayout(LayoutKind.Explicit, Size = 24)] private struct PropVariant { [FieldOffset(0)] public ushort Type; [FieldOffset(8)] public IntPtr Data; }
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] private class DeviceEnumerator;
    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int flow, int stateMask, out IDeviceCollection devices);
        [PreserveSig] int GetDefaultAudioEndpoint(int flow, int role, out IDevice device);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IDevice device);
    }
    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDeviceCollection
    {
        [PreserveSig] int GetCount(out uint count);
        [PreserveSig] int Item(uint index, out IDevice device);
    }
    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDevice
    {
        [PreserveSig] int Activate(ref Guid id, int context, IntPtr parameters, out IntPtr result);
        [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore store);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out int state);
    }
    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPropertyStore
    {
        [PreserveSig] int GetCount(out uint count);
        [PreserveSig] int GetAt(uint index, out PropertyKey key);
        [PreserveSig] int GetValue(ref PropertyKey key, out PropVariant value);
        [PreserveSig] int SetValue(ref PropertyKey key, ref PropVariant value);
        [PreserveSig] int Commit();
    }
    [DllImport("ole32.dll")] private static extern int PropVariantClear(ref PropVariant value);
}
