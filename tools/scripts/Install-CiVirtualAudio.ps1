$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
    throw 'This script installs the virtual audio driver only on disposable GitHub-hosted runners.'
}
$hardwareId = 'ROOT\VirtualAudioDriver'
$folder = Join-Path $env:RUNNER_TEMP ('virtual-audio-' + [Guid]::NewGuid().ToString('N'))
$zip = Join-Path $folder 'driver.zip'
New-Item -ItemType Directory -Path $folder | Out-Null
gh release download 25.7.14 -R VirtualDrivers/Virtual-Audio-Driver -p 'Virtual.Audio.Driver.Signed.-.25.7.14.zip' -O $zip
if ($LASTEXITCODE -ne 0) { throw 'The virtual audio driver download failed.' }
if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne 'DD10560994DE65A7E587FB8B93C0D7E9838292D9C3566A0976C2786D727292BD') {
    throw 'The virtual audio driver download does not match its pinned hash.'
}
Expand-Archive -LiteralPath $zip -DestinationPath $folder
$driver = Join-Path $folder 'Virtual Audio Driver'
$signature = Get-AuthenticodeSignature -LiteralPath (Join-Path $driver 'virtualaudiodriver.cat')
if ($signature.Status -ne 'Valid') { throw ('The virtual audio driver catalog signature is ' + $signature.Status) }
$publishers = New-Object Security.Cryptography.X509Certificates.X509Store 'TrustedPublisher', 'LocalMachine'
$publishers.Open('ReadWrite')
try {
    $publishers.Add($signature.SignerCertificate)
} finally {
    $publishers.Close()
}
$install = Start-Job -ArgumentList (Join-Path $driver 'VirtualAudioDriver.inf'), $hardwareId -ScriptBlock {
    param($Inf, $HardwareId)
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
public static class RootDevice
{
    [StructLayout(LayoutKind.Sequential)] struct DevInfoData { public int Size; public Guid ClassGuid; public int DevInst; public IntPtr Reserved; }
    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool SetupDiGetINFClass(string inf, out Guid classGuid, StringBuilder className, int size, out int required);
    [DllImport("setupapi.dll", SetLastError = true)] static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid classGuid, IntPtr parent);
    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool SetupDiCreateDeviceInfo(IntPtr set, string name, ref Guid classGuid, string description, IntPtr parent, int flags, ref DevInfoData data);
    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool SetupDiSetDeviceRegistryProperty(IntPtr set, ref DevInfoData data, int property, byte[] buffer, int size);
    [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiCallClassInstaller(int function, IntPtr set, ref DevInfoData data);
    [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
    [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool UpdateDriverForPlugAndPlayDevices(IntPtr parent, string hardwareId, string inf, int flags, out bool reboot);
    public static void Install(string inf, string hardwareId)
    {
        Guid classGuid; int required; var name = new StringBuilder(256);
        if (!SetupDiGetINFClass(inf, out classGuid, name, name.Capacity, out required)) throw new Win32Exception();
        var set = SetupDiCreateDeviceInfoList(ref classGuid, IntPtr.Zero);
        if (set == new IntPtr(-1)) throw new Win32Exception();
        try
        {
            var data = new DevInfoData { Size = Marshal.SizeOf(typeof(DevInfoData)) };
            if (!SetupDiCreateDeviceInfo(set, name.ToString(), ref classGuid, null, IntPtr.Zero, 1, ref data)) throw new Win32Exception();
            var ids = Encoding.Unicode.GetBytes(hardwareId + "\0\0");
            if (!SetupDiSetDeviceRegistryProperty(set, ref data, 1, ids, ids.Length)) throw new Win32Exception();
            if (!SetupDiCallClassInstaller(0x19, set, ref data)) throw new Win32Exception();
        }
        finally { SetupDiDestroyDeviceInfoList(set); }
        bool reboot;
        if (!UpdateDriverForPlugAndPlayDevices(IntPtr.Zero, hardwareId, inf, 1, out reboot)) throw new Win32Exception();
        if (reboot) throw new InvalidOperationException("The virtual audio driver needs a restart.");
    }
}
'@
    [RootDevice]::Install($Inf, $HardwareId)
}
try {
    if (-not (Wait-Job -Job $install -Timeout 180)) { throw 'The virtual audio driver install did not finish within 180 seconds.' }
    Receive-Job -Job $install
} finally { Remove-Job -Job $install -Force }
$adapter = @(Get-PnpDevice -Class MEDIA | Where-Object { $_.HardwareID -contains $hardwareId })
if ($adapter.Count -ne 1) { throw 'The virtual audio driver device was not created.' }
$deadline = [DateTime]::UtcNow.AddSeconds(60)
do {
    $children = (Get-PnpDeviceProperty -InstanceId $adapter[0].InstanceId -KeyName DEVPKEY_Device_Children).Data
    $endpoints = @(Get-PnpDevice -Class AudioEndpoint -PresentOnly -ErrorAction SilentlyContinue)
    $endpoints = @($endpoints | Where-Object { $_.Status -eq 'OK' -and $children -contains $_.InstanceId })
    $speakers = @($endpoints | Where-Object { $_.InstanceId -like 'SWD\MMDEVAPI\{0.0.0.*' })
    $microphones = @($endpoints | Where-Object { $_.InstanceId -like 'SWD\MMDEVAPI\{0.0.1.*' })
    if ($speakers.Count -ge 1 -and $microphones.Count -ge 1) { break }
    Start-Sleep -Milliseconds 200
} while ([DateTime]::UtcNow -lt $deadline)
if ($speakers.Count -lt 1 -or $microphones.Count -lt 1) { throw 'The virtual audio driver did not add its speaker and microphone endpoints.' }
$endpoints | ForEach-Object { Write-Host ('Virtual audio endpoint: ' + $_.FriendlyName) }
