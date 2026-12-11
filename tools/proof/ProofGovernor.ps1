if(-not('RooProofSpawn' -as [type])){Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class RooProofSpawn {
  [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)] struct StartupInfo{public int cb;public string reserved,desktop,title;public int x,y,xSize,ySize,xChars,yChars,fill,flags;public short show,reserved2;public IntPtr reserved3,input,output,error;}
  [StructLayout(LayoutKind.Sequential)] struct ProcessInfo{public IntPtr process,thread;public int processId,threadId;}
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool CreateProcessW(string application,System.Text.StringBuilder command,IntPtr pa,IntPtr ta,bool inherit,uint flags,IntPtr env,string dir,ref StartupInfo si,out ProcessInfo pi);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  public static int Start(string application,string command){var si=new StartupInfo();si.cb=Marshal.SizeOf(si);ProcessInfo pi;if(!CreateProcessW(application,new System.Text.StringBuilder(command),IntPtr.Zero,IntPtr.Zero,false,0x08000000,IntPtr.Zero,null,ref si,out pi))throw new System.ComponentModel.Win32Exception();CloseHandle(pi.thread);CloseHandle(pi.process);return pi.processId;}
}
'@}
function Start-ProofProcess([string]$Image,[string]$CommandLine){[RooProofSpawn]::Start($Image,$CommandLine)}
function Start-ProofGovernor([string]$TaskPath,[string]$Policy) {
    $service=New-Object -ComObject Schedule.Service;$service.Connect()
    $action=@(([xml]$service.GetFolder($TaskPath.TrimEnd('\')).GetTask((Get-ProofGovernorName $Policy)).Xml).Task.Actions.Exec)[0]
    $cmd=Join-Path $proofSystem 'cmd.exe';$prefix='--headless "'+$cmd+'" '
    if(-not([string]$action.Arguments).StartsWith($prefix,[StringComparison]::Ordinal)){throw 'Proof governor action is not the console host action'}
    $psi=[Diagnostics.ProcessStartInfo]::new($cmd,([string]$action.Arguments).Substring($prefix.Length));$psi.UseShellExecute=$false;$psi.CreateNoWindow=$true;$psi.WorkingDirectory=[string]$action.WorkingDirectory
    [Diagnostics.Process]::Start($psi).Dispose()
}
function Stop-ProofGovernors([string]$App){foreach($p in @(Get-Process Optimizer.Host -ErrorAction SilentlyContinue|Where-Object {$_.Path -and $_.Path.StartsWith($App+'\',[StringComparison]::OrdinalIgnoreCase)})){$p.Kill();$p.WaitForExit(10000)|Out-Null;$p.Dispose()}}
