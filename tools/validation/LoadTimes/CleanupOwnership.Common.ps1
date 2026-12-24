if(-not ('RooIndustriesValidationOwnership.Native' -as [type])) {
Add-Type @'
using System;
using System.IO;
using System.Text;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;
namespace RooIndustriesValidationOwnership {
 public static class Native {
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool GetProcessTimes(IntPtr h,out long c,out long e,out long k,out long u);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool QueryFullProcessImageName(IntPtr h,int f,StringBuilder p,ref int n);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern SafeFileHandle CreateFileW(string p,uint access,uint share,IntPtr security,uint creation,uint flags,IntPtr template);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern uint GetFullPathNameW(string lpFileName, uint nBufferLength, StringBuilder lpBuffer, IntPtr lpFilePart);
  public static string FullPath(string path) {
   var buffer = new StringBuilder(32768);
   var length = GetFullPathNameW(path, (uint)buffer.Capacity, buffer, IntPtr.Zero);
   if (length == 0 || length >= buffer.Capacity) throw new Win32Exception(Marshal.GetLastWin32Error(), "Windows could not normalize the path: " + path);
   return buffer.ToString();
  }
  public static int StreamOffset(string path){int colon=path.IndexOf(':',path.LastIndexOf('\\')+1);return colon==1&&char.IsLetter(path[0])?path.IndexOf(':',2):colon;}
  public static string Long(string path){if(path.StartsWith(@"\\?\",StringComparison.Ordinal))return path;string p=path.Replace('/', '\\'),stream="";int offset=StreamOffset(p);if(offset>=0){stream=p.Substring(offset);if(!System.Text.RegularExpressions.Regex.IsMatch(stream.Substring(1),@"^[^\\/:*?""<>|]+(:\$DATA)?$"))throw new InvalidOperationException("Invalid stream name; refused: "+path);p=p.Substring(0,offset);}p=FullPath(p);return (p.StartsWith(@"\\",StringComparison.Ordinal)?@"\\?\UNC\"+p.Substring(2):@"\\?\"+p)+stream;}
  public static string Plain(string path){string p=Long(path);return p.StartsWith(@"\\?\UNC\",StringComparison.OrdinalIgnoreCase)?@"\\"+p.Substring(8):p.Substring(4);}
  public static string Tool(string path){string p=Plain(path);if(StreamOffset(p)>=0)throw new InvalidOperationException("stream paths are .NET-only; cmdlets take -Stream separately");if(p.Length>=260)throw new InvalidOperationException("Path reaches the 260-character tool limit; use a shorter frame: "+p);return p;}
  [DllImport("shell32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr CommandLineToArgvW(string command,out int count);
  [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr memory);
  static string Quote(string value){if(value.Length>0&&value.IndexOfAny(new[]{' ', '\t', '"'})<0)return value;var b=new StringBuilder("\"");int slashes=0;foreach(char c in value){if(c=='\\'){slashes++;continue;}if(c=='"'){b.Append('\\',slashes*2+1);b.Append(c);}else{b.Append('\\',slashes);b.Append(c);}slashes=0;}b.Append('\\',slashes*2);return b.Append('"').ToString();}
  public static string[] Arguments(string command){int count;IntPtr memory=CommandLineToArgvW(command,out count);if(memory==IntPtr.Zero)throw new Win32Exception();try{var result=new string[count];for(int i=0;i<count;i++)result[i]=Marshal.PtrToStringUni(Marshal.ReadIntPtr(memory,i*IntPtr.Size));return result;}finally{LocalFree(memory);}}
  public static string ToolArguments(string arguments){int count;IntPtr memory=CommandLineToArgvW("tool "+arguments,out count);if(memory==IntPtr.Zero)throw new Win32Exception();try{bool changed=false;var result=new string[count-1];for(int i=1;i<count;i++){string token=Marshal.PtrToStringUni(Marshal.ReadIntPtr(memory,i*IntPtr.Size));var m=System.Text.RegularExpressions.Regex.Match(token,@"(?:^|=|^/[A-Za-z]+)(?<path>(?:[A-Za-z]:[\\/]|\\\\).*)$");if(m.Success){int offset=m.Groups["path"].Index;string plain=token.Substring(0,offset)+Tool(token.Substring(offset));changed|=plain!=token;token=plain;}else if(token.Contains(@"\\?\"))throw new InvalidOperationException("Extended path inside a tool argument is ambiguous; refused");result[i-1]=Quote(token);}return changed?string.Join(" ",result):arguments;}finally{LocalFree(memory);}}
  public static SafeFileHandle CreateFile(string p,uint access,uint share,IntPtr security,uint creation,uint flags,IntPtr template){return CreateFileW(Long(p),access,share,security,creation,flags,template);}
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool DeviceIoControl(SafeFileHandle h,uint code,IntPtr input,uint inputSize,byte[] output,uint outputSize,out uint written,IntPtr overlapped);
  public static string JunctionTarget(string path){using(var h=CreateFile(path,0,7,IntPtr.Zero,3,0x02200000,IntPtr.Zero)){Check(!h.IsInvalid);var data=new byte[16384];uint size;Check(DeviceIoControl(h,0x900A8,IntPtr.Zero,0,data,(uint)data.Length,out size,IntPtr.Zero));if(size<16||BitConverter.ToUInt32(data,0)!=0xA0000003)throw new InvalidOperationException("Unsupported reparse identity; retained");int offset=16+BitConverter.ToUInt16(data,8),length=BitConverter.ToUInt16(data,10);if(length%2!=0||offset+length>size)throw new InvalidOperationException("Invalid reparse identity; retained");string target=Encoding.Unicode.GetString(data,offset,length);if(target.StartsWith(@"\??\UNC\",StringComparison.OrdinalIgnoreCase))target=@"\\"+target.Substring(8);else if(target.StartsWith(@"\??\"))target=target.Substring(4);return Plain(target);}}
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern uint GetFinalPathNameByHandle(SafeFileHandle h,StringBuilder p,uint n,uint flags);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool GetFileInformationByHandle(SafeFileHandle h,out Info i);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool SetFileInformationByHandle(SafeFileHandle h,int kind,ref byte data,uint size);
  [StructLayout(LayoutKind.Sequential,Pack=4)] struct Info {public uint attrs; public long created; public long accessed; public long written; public uint volume; public uint high;public uint low;public uint links;public uint idHigh;public uint idLow;}
  [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)] struct RenameInfo {public uint flags;public IntPtr root;public uint length;public char fileName;}
  static void Check(bool ok){if(!ok)throw new Win32Exception(Marshal.GetLastWin32Error());}
  public static long Created(IntPtr h){long c,e,k,u;Check(GetProcessTimes(h,out c,out e,out k,out u));return c;}
  public static string Path(SafeFileHandle h){StringBuilder b=new StringBuilder(32768);uint n=GetFinalPathNameByHandle(h,b,(uint)b.Capacity,0);Check(n>0&&n<b.Capacity);return b.ToString();}
  public static string Canonical(string p){using(SafeFileHandle h=CreateFile(p,0,7,IntPtr.Zero,3,0x02000000,IntPtr.Zero)){Check(!h.IsInvalid);return Path(h);}}
  public static string ImagePath(IntPtr h){StringBuilder b=new StringBuilder(32768);int n=b.Capacity;Check(QueryFullProcessImageName(h,0,b,ref n));return b.ToString();}
  public static string Image(IntPtr h){return Canonical(ImagePath(h));}
  public static string FileId(SafeFileHandle h){Info i;Check(GetFileInformationByHandle(h,out i));if((i.attrs&0x400)!=0)throw new InvalidOperationException("Reparse probe refused");return i.volume.ToString("X8")+i.idHigh.ToString("X8")+i.idLow.ToString("X8")+":"+i.created;}
  public static void Delete(SafeFileHandle h){byte yes=1;Check(SetFileInformationByHandle(h,4,ref yes,1));}
  public static void Rename(SafeFileHandle h,string path){byte[] name=Encoding.Unicode.GetBytes(Native.Plain(path));int offset=Marshal.OffsetOf(typeof(RenameInfo),"fileName").ToInt32();byte[] data=new byte[offset+name.Length];Buffer.BlockCopy(BitConverter.GetBytes(name.Length),0,data,Marshal.OffsetOf(typeof(RenameInfo),"length").ToInt32(),4);Buffer.BlockCopy(name,0,data,offset,name.Length);Check(SetFileInformationByHandle(h,3,ref data[0],(uint)data.Length));}
 }
 public sealed class ProbeIdentity {public string path;public string id;public string hash;}
 public sealed class ProbeFile : IDisposable {
  FileStream stream; string movedPath; public ProbeIdentity Identity {get;private set;}
  ProbeFile(string path, ProbeIdentity expected,bool readOnly=false){
   SafeFileHandle h=Native.CreateFile(path,readOnly?0x80000000u:0x80010000u,1,IntPtr.Zero,3,0x00200000,IntPtr.Zero);
   if(h.IsInvalid)throw new Win32Exception(Marshal.GetLastWin32Error());
   try{stream=new FileStream(h,FileAccess.Read);Identity=new ProbeIdentity{path=Native.Plain(path),id=Native.FileId(h),hash=Hash(stream)};if(expected!=null&&(Identity.id!=expected.id||Identity.hash!=expected.hash||!String.Equals(Native.Path(h),Native.Canonical(expected.path),StringComparison.OrdinalIgnoreCase)))throw new InvalidOperationException("Probe file identity changed; retained");}catch{if(stream!=null)stream.Dispose();else h.Dispose();throw;}
  }
  static string Hash(FileStream s){s.Position=0;using(var sha=SHA256.Create()){string h=BitConverter.ToString(sha.ComputeHash(s)).Replace("-","");s.Position=0;return h;}}
  static ProbeFile Create(byte[] bytes,string path){string id;using(var s=new FileStream(Native.Long(path),FileMode.CreateNew,FileAccess.ReadWrite,FileShare.Read)){s.Write(bytes,0,bytes.Length);s.Flush(true);id=Native.FileId(s.SafeFileHandle);}string hash;using(var sha=SHA256.Create()){hash=BitConverter.ToString(sha.ComputeHash(bytes)).Replace("-","");}return new ProbeFile(path,new ProbeIdentity{path=path,id=id,hash=hash});}
  public static ProbeFile Copy(string source,string path){return Create(File.ReadAllBytes(Native.Long(source)),path);}
  public static ProbeFile Text(string path,string text){return Create(new UTF8Encoding(false).GetBytes(text),path);}
  public static ProbeFile Rename(string path,string destination){var receipt=new ProbeFile(path,(ProbeIdentity)null);try{receipt.CheckIdentity();Native.Rename(receipt.stream.SafeFileHandle,destination);receipt.movedPath=Native.Plain(destination);return receipt;}catch{receipt.Dispose();throw;}}
  public static ProbeFile Open(string path,string id,string hash){return new ProbeFile(path,new ProbeIdentity{path=path,id=id,hash=hash});}
  public static ProbeFile OpenRead(string path,string id,string hash){return new ProbeFile(path,new ProbeIdentity{path=path,id=id,hash=hash},true);}
  void CheckIdentity(){if(stream==null)throw new InvalidOperationException("Probe receipt is closed");if(Native.FileId(stream.SafeFileHandle)!=Identity.id||Hash(stream)!=Identity.hash)throw new InvalidOperationException("Probe bytes changed; retained");}
  public void Restore(){CheckIdentity();if(movedPath==null)throw new InvalidOperationException("Rename receipt absent; retained");if(!String.Equals(Native.Path(stream.SafeFileHandle),Native.Canonical(movedPath),StringComparison.OrdinalIgnoreCase))throw new InvalidOperationException("Disabled path identity changed; retained");Native.Rename(stream.SafeFileHandle,Identity.path);CheckIdentity();Dispose();}
  public void Remove(){CheckIdentity();if(movedPath!=null)throw new InvalidOperationException("Disabled original must be restored; retained");Native.Delete(stream.SafeFileHandle);Dispose();}
  public string ReadText(){CheckIdentity();stream.Position=0;using(var reader=new StreamReader(stream,new UTF8Encoding(false),true,4096,true)){return reader.ReadToEnd();}}
  public void Dispose(){if(stream!=null){stream.Dispose();stream=null;}}
 }
 public sealed class AppHelper {public int pid{get;set;}public string creationTimeFileTimeUtc{get;set;}public string imagePath{get;set;}public string commandLine{get;set;}public string commandLineError{get;set;}public string imageName{get;set;}public string error{get;set;}}
 public sealed class AppTree {
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr CreateJobObjectW(IntPtr security,string name);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job,IntPtr process);
  [StructLayout(LayoutKind.Sequential)] struct Limits {public long perProcessTime;public long perJobTime;public uint flags;public UIntPtr minimumWorkingSet;public UIntPtr maximumWorkingSet;public uint activeProcesses;public UIntPtr affinity;public uint priorityClass;public uint schedulingClass;public ulong readOperations;public ulong writeOperations;public ulong otherOperations;public ulong readBytes;public ulong writeBytes;public ulong otherBytes;public UIntPtr processMemory;public UIntPtr jobMemory;public UIntPtr peakProcessMemory;public UIntPtr peakJobMemory;}
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job,int kind,ref Limits info,int size);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool QueryInformationJobObject(IntPtr job,int kind,IntPtr info,int size,IntPtr written);
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool IsProcessInJob(IntPtr process,IntPtr job,out bool member);
  [DllImport("kernel32.dll",SetLastError=true)] static extern IntPtr OpenProcess(uint access,bool inherit,int pid);
  [DllImport("kernel32.dll",SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle,uint milliseconds);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
  [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr process,int kind,IntPtr info,int size,out int needed);
  static string CommandLine(IntPtr h){for(int size=1024;;){IntPtr info=Marshal.AllocHGlobal(size);try{int needed;int status=NtQueryInformationProcess(h,60,info,size,out needed);if(status==0)return Marshal.PtrToStringUni(Marshal.ReadIntPtr(info,IntPtr.Size),(ushort)Marshal.ReadInt16(info,0)/2);if(status!=unchecked((int)0xC0000004)||needed<=size)throw new InvalidOperationException("NtQueryInformationProcess(command line) failed with NTSTATUS 0x"+status.ToString("X8"));size=needed;}finally{Marshal.FreeHGlobal(info);}}}
  readonly IntPtr job; readonly string root;
  public Func<string,int,int> Refusing;
  static Win32Exception Failure(string call,int pid,int error){return new Win32Exception(error,call+" failed for PID "+pid+" with Win32 error "+error+": "+new Win32Exception(error).Message);}
  string Ask(string call,int pid,Action query){int error=Refusing==null?0:Refusing(call,pid);if(error==0)try{query();}catch(Win32Exception failure){error=failure.NativeErrorCode;}return error==0?null:Failure(call,pid,error).Message;}
  static string ImageName(int pid){try{using(var process=System.Diagnostics.Process.GetProcessById(pid))return process.ProcessName;}catch(ArgumentException){return null;}catch(InvalidOperationException){return null;}}
  public AppTree(IntPtr app,string image){string folder=image.Substring(0,image.LastIndexOf('\\'));root=folder.Substring(0,folder.LastIndexOf('\\')+1);job=CreateJobObjectW(IntPtr.Zero,null);if(job==IntPtr.Zero)throw new Win32Exception();var limits=new Limits{flags=0x800};if(!SetInformationJobObject(job,9,ref limits,Marshal.SizeOf(typeof(Limits)))||!AssignProcessToJobObject(job,app)){int error=Marshal.GetLastWin32Error();CloseHandle(job);throw new Win32Exception(error);}}
  ~AppTree(){CloseHandle(job);}
  int[] Members(){for(int count=64;;count*=2){int size=8+count*IntPtr.Size;IntPtr info=Marshal.AllocHGlobal(size);try{if(QueryInformationJobObject(job,3,info,size,IntPtr.Zero)){int listed=Marshal.ReadInt32(info,4);if(listed==Marshal.ReadInt32(info,0)){var ids=new int[listed];for(int i=0;i<listed;i++)ids[i]=Marshal.ReadIntPtr(info,8+i*IntPtr.Size).ToInt32();return ids;}}else{int error=Marshal.GetLastWin32Error();if(error!=234)throw new Win32Exception(error,"QueryInformationJobObject(process list) failed with Win32 error "+error+": "+new Win32Exception(error).Message);}}finally{Marshal.FreeHGlobal(info);}}}
  public int Started(){IntPtr info=Marshal.AllocHGlobal(48);try{if(!QueryInformationJobObject(job,1,info,48,IntPtr.Zero))throw new Win32Exception();return Marshal.ReadInt32(info,36);}finally{Marshal.FreeHGlobal(info);}}
  bool Live(IntPtr h,int pid){uint state=WaitForSingleObject(h,0);if(state==0xFFFFFFFF)throw Failure("WaitForSingleObject",pid,Marshal.GetLastWin32Error());return state!=0;}
  public AppHelper[] Drain(int budget){
   var clock=System.Diagnostics.Stopwatch.StartNew();
   while(true){
    var held=new List<KeyValuePair<IntPtr,AppHelper>>();var refused=new List<AppHelper>();
    try{
     foreach(int id in Members()){
      int error=Refusing==null?0:Refusing("OpenProcess",id);IntPtr h=IntPtr.Zero;
      if(error==0){h=OpenProcess(0x00101000,false,id);if(h==IntPtr.Zero)error=Marshal.GetLastWin32Error();}
      if(error==87)continue;
      if(error!=0){refused.Add(new AppHelper{pid=id,imageName=ImageName(id),error=Failure("OpenProcess",id,error).Message});continue;}
      try{
       bool member=false;string image=null;long created=0;
       string refusal=Ask("IsProcessInJob",id,delegate{if(!IsProcessInJob(h,job,out member))throw new Win32Exception();});
       if(refusal==null){if(!member||!Live(h,id))continue;refusal=Ask("QueryFullProcessImageName",id,delegate{image=Native.ImagePath(h);})??Ask("CreateFile",id,delegate{image=Native.Canonical(image);});}
       if(refusal==null){if(!image.StartsWith(root,StringComparison.OrdinalIgnoreCase))continue;refusal=Ask("GetProcessTimes",id,delegate{created=Native.Created(h);});}
       if(refusal!=null){if(Live(h,id))refused.Add(new AppHelper{pid=id,imageName=ImageName(id),error=refusal});continue;}
       var helper=new AppHelper{pid=id,creationTimeFileTimeUtc=created.ToString(),imagePath=image};
       try{helper.commandLine=CommandLine(h);}catch(Exception failure){helper.commandLineError=failure.Message;}
       held.Add(new KeyValuePair<IntPtr,AppHelper>(h,helper));h=IntPtr.Zero;
      }finally{if(h!=IntPtr.Zero)CloseHandle(h);}
     }
     if(held.Count==0&&refused.Count==0)return new AppHelper[0];
     long left=Math.Max(0L,budget-clock.ElapsedMilliseconds);
     if(refused.Count>0&&left>0){System.Threading.Thread.Sleep((int)Math.Min(100L,left));continue;}
     var retained=new List<AppHelper>(refused);
     foreach(var helper in held){uint state=WaitForSingleObject(helper.Key,(uint)Math.Max(0L,budget-clock.ElapsedMilliseconds));if(state==0xFFFFFFFF)throw Failure("WaitForSingleObject",helper.Value.pid,Marshal.GetLastWin32Error());if(state!=0)retained.Add(helper.Value);}
     if(retained.Count>0)return retained.ToArray();
    }finally{foreach(var helper in held)CloseHandle(helper.Key);}
   }
  }
 }
}
'@
}
function Copy-OwnedProbe([string]$Source,[string]$Path) { [RooIndustriesValidationOwnership.ProbeFile]::Copy($Source,$Path) }
function New-OwnedTextFile([string]$Path,[string]$Text) { [RooIndustriesValidationOwnership.ProbeFile]::Text($Path,$Text) }
function Rename-OwnedFile([string]$Path,[string]$Destination) { [RooIndustriesValidationOwnership.ProbeFile]::Rename($Path,$Destination) }
function Restore-OwnedFile($Receipt) { if($Receipt){$Receipt.Restore()} }
function Open-OwnedProbe($Identity) { [RooIndustriesValidationOwnership.ProbeFile]::Open($Identity.path,$Identity.id,$Identity.hash) }
function Open-OwnedProbeImage($Identity) { [RooIndustriesValidationOwnership.ProbeFile]::OpenRead($Identity.path,$Identity.id,$Identity.hash) }
function Remove-OwnedProbe($Receipt) { if($Receipt){$Receipt.Remove()} }
function New-OwnedProcess($Process) {
    if($Process.HasExited){return $null}
    try {
        $handle=$Process.Handle
        [pscustomobject]@{process=$Process;handle=$handle;Identity=[pscustomobject]@{pid=$Process.Id;creationTimeFileTimeUtc=[RooIndustriesValidationOwnership.Native]::Created($handle).ToString();imagePath=[RooIndustriesValidationOwnership.Native]::Image($handle)}}
    } catch {if($Process.HasExited){return $null};throw}
}

function New-OwnedAppProcess($Process) {
    $receipt=New-OwnedProcess $Process
    if($receipt){$receipt|Add-Member NoteProperty tree ([RooIndustriesValidationOwnership.AppTree]::new($receipt.handle,$receipt.Identity.imagePath))}
    $receipt
}

function Stop-OwnedProcess($Receipt) {
    if($Receipt){Stop-OwnedProcessIdentity $Receipt.Identity}
}
function Stop-OwnedProcessIdentity($Identity,[long]$Precision=1) {
    if(-not$Identity -or -not$Identity.imagePath){throw 'Incomplete process ownership receipt; retained'}
    if(-not (Get-Command Stop-RooIndustriesProcess -ErrorAction SilentlyContinue)){
        $common=Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1'
        if(-not [IO.File]::Exists($common)){$common=Join-Path $PSScriptRoot '..\..\..\backend\scripts\BrandCompatibility.Common.ps1'}
        . $common
    }
    Import-RooIndustriesProcessStop
    $image=[RooIndustriesValidationOwnership.Native]::Plain($Identity.imagePath)
    if((Stop-RooIndustriesProcess ([int]$Identity.pid) $Identity.creationTimeFileTimeUtc $Precision $image 5000) -eq 'Unverified'){throw 'A live process without its creation time was left running'}
}
function Stop-OwnedRow($Row) {
    Stop-OwnedProcessIdentity ([pscustomobject]@{pid=$Row.ProcessId;creationTimeFileTimeUtc=$Row.CreationDate;imagePath=$Row.ExecutablePath}) 10
}
function Get-OwnedRegistryField($Key,[string]$Name) {
    if($Key.GetValueNames() -notcontains $Name){return 'absent'}
    ConvertTo-Json -InputObject ([ordered]@{kind=[int]$Key.GetValueKind($Name);value=$Key.GetValue($Name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)}) -Depth 10 -Compress
}
function New-OwnedRegistryFieldIntent($Key,[string]$Name,$Value,[Microsoft.Win32.RegistryValueKind]$Kind) {
    $before=Get-OwnedRegistryField $Key $Name
    $original=$null;$originalKind=$null
    if($before -ne 'absent') {
        $captured=$before|ConvertFrom-Json;$originalKind=[Microsoft.Win32.RegistryValueKind][int]$captured.kind
        $original=switch($originalKind){
            String {[string]$captured.value}
            ExpandString {[string]$captured.value}
            DWord {[int]$captured.value}
            QWord {[long]$captured.value}
            Binary {,[byte[]]$captured.value}
            None {,[byte[]]$captured.value}
            MultiString {,[string[]]$captured.value}
            default {throw 'Original registry kind cannot round-trip; retained before mutation'}
        }
    }
    if($before -ne 'absent' -and ($originalKind -eq [Microsoft.Win32.RegistryValueKind]::Unknown -or $null -eq $original)){throw 'Original registry kind cannot round-trip; retained before mutation'}
    if((Get-OwnedRegistryField $Key $Name) -cne $before){throw 'Registry field changed before write; retained'}
    $receipt=[pscustomobject]@{key=$Key;name=$Name;before=$before;original=$original;originalKind=$originalKind;after=(ConvertTo-Json -InputObject ([ordered]@{kind=[int]$Kind;value=$Value}) -Depth 10 -Compress)}
    $receipt
}
function Set-OwnedRegistryField($Key,[string]$Name,$Value,[Microsoft.Win32.RegistryValueKind]$Kind) {
    $receipt=New-OwnedRegistryFieldIntent $Key $Name $Value $Kind
    $Key.SetValue($Name,$Value,$Kind);$Key.Flush()
    if((Get-OwnedRegistryField $Key $Name) -cne $receipt.after){throw 'Registry write readback changed; retained'}
    $receipt
}
function Assert-OwnedRegistryFieldCurrent($Receipt) {
    $current=Get-OwnedRegistryField $Receipt.key $Receipt.name
    if($current -cne $Receipt.before -and $current -cne $Receipt.after){throw ('Registry field changed; retained '+$Receipt.name)}
    $current
}
function Restore-OwnedRegistryField($Receipt) {
    if(-not$Receipt){return}
    $current=Assert-OwnedRegistryFieldCurrent $Receipt
    if($current -ceq $Receipt.before){return}
    if($Receipt.before -ceq 'absent'){$Receipt.key.DeleteValue($Receipt.name,$false)}else{$Receipt.key.SetValue($Receipt.name,$Receipt.original,$Receipt.originalKind)}
    $Receipt.key.Flush()
    if((Get-OwnedRegistryField $Receipt.key $Receipt.name) -cne $Receipt.before){throw 'Registry restoration readback differs'}
}
function Get-OwnedTaskFolder([string]$Path) {$service=New-Object -ComObject Schedule.Service;$service.Connect();$service.GetFolder($Path)}
function Assert-OwnedTaskAbsent([string]$Name,[string]$Path='\') {
    $folder=Get-OwnedTaskFolder $Path
    try{$existing=$folder.GetTask($Name)}catch{if($_.Exception.HResult -ne -2147024894){throw};return}
    if($existing){throw ('Task already exists; retained '+$Path+$Name)}
}
function Get-OwnedTaskReceipt([string]$Name,[string]$Path='\') {
    $folder=Get-OwnedTaskFolder $Path;$task=$folder.GetTask($Name)
    [pscustomobject]@{name=$Name;path=$Path;xml=$task.Xml;sddl=$task.GetSecurityDescriptor(7)}
}
function Remove-OwnedTask($Receipt) {
    if(-not$Receipt){return}
    $folder=Get-OwnedTaskFolder $Receipt.path
    try{$task=$folder.GetTask($Receipt.name)}catch{if($_.Exception.HResult -ne -2147024894){throw};return}
    if($task.Xml -cne $Receipt.xml -or $task.GetSecurityDescriptor(7) -cne $Receipt.sddl){throw ('Task definition changed; retained '+$Receipt.path+$Receipt.name)}
    $task.Stop(0)
    if($task.Xml -cne $Receipt.xml -or $task.GetSecurityDescriptor(7) -cne $Receipt.sddl){throw 'Task changed while stopping; retained'}
    $folder.DeleteTask($Receipt.name,0)
}

function Register-OwnedProbeTask([string]$Name,[string]$Execute,[string]$Arguments,[string]$Directory,[string]$UserId,[int]$Minutes,[int]$LogonType=3) {
    $service=New-Object -ComObject Schedule.Service;$service.Connect();$folder=$service.GetFolder('\')
    $definition=$service.NewTask(0)
    $definition.RegistrationInfo.Description='Roo Industries validation ownership '+[Guid]::NewGuid().ToString('N')
    $definition.Principal.UserId=$UserId;$definition.Principal.LogonType=$LogonType;$definition.Principal.RunLevel=1
    $definition.Settings.ExecutionTimeLimit='PT'+$Minutes+'M';$definition.Settings.DisallowStartIfOnBatteries=$false;$definition.Settings.StopIfGoingOnBatteries=$false
    $action=$definition.Actions.Create(0);$action.Path=[RooIndustriesValidationOwnership.Native]::Tool($Execute);$action.Arguments=[RooIndustriesValidationOwnership.Native]::ToolArguments($Arguments);$action.WorkingDirectory=[RooIndustriesValidationOwnership.Native]::Tool($Directory)
    $task=$folder.RegisterTaskDefinition($Name,$definition,2,$UserId,$null,$LogonType,$null)
    [pscustomobject]@{name=$Name;path='\';xml=$task.Xml;sddl=$task.GetSecurityDescriptor(7)}
}
function Assert-OwnedTaskUnchanged($Receipt) {
    if(-not$Receipt){throw 'CLEANUP NEEDED: task has no ownership receipt; retained'}
    $actual=Get-OwnedTaskReceipt $Receipt.name $Receipt.path
    if($actual.xml -cne $Receipt.xml -or $actual.sddl -cne $Receipt.sddl){throw ('CLEANUP NEEDED: task definition changed; retained '+$Receipt.path+$Receipt.name)}
}

function Assert-NoUnownedAppProcess {
    if(@(Get-Process RooIndustries.OptimizationSuite.* -ErrorAction SilentlyContinue|Where-Object {-not $_.HasExited}).Count){throw 'CLEANUP NEEDED: an app process remains without this entry ownership; retained'}
}
function Stop-OwnedValidationApp($Process,$Receipt) {
    if($Process -and -not $Process.HasExited){
        if(-not $Receipt){throw 'CLEANUP NEEDED: app has no ownership receipt; retained'}
        $Process.CloseMainWindow() | Out-Null
        if(-not $Process.WaitForExit(20000)){
            Stop-OwnedProcess $Receipt
            if($Receipt.tree){$retained=$Receipt.tree.Drain(60000);if($retained.Count){throw ('CLEANUP NEEDED: retained app helper after the 60 s drain: '+(ConvertTo-Json -InputObject $retained -Compress))}}
            Assert-NoUnownedAppProcess
            throw 'The app was still running 20 s after its window was closed and was stopped by force'
        }
    }
    if($Receipt.tree){$retained=$Receipt.tree.Drain(60000);if($retained.Count){throw ('CLEANUP NEEDED: retained app helper after the 60 s drain: '+(ConvertTo-Json -InputObject $retained -Compress))}}
    Assert-NoUnownedAppProcess
    if($Process){
        $Process.WaitForExit()
        if($Process.ExitCode -ne 0){throw ('The app ended with exit code 0x'+$Process.ExitCode.ToString('X8')+' instead of 0')}
    }
}
function Restart-ExitedValidationApp {
    if($script:App -and -not $script:App.HasExited){return}
    try{Stop-RooIndustriesApp}catch{$script:Failures++;Log ('FATAL '+($_|Out-String))}
    Start-RooIndustriesApp
}
if(-not ('RooIndustriesValidationOwnership.ProcessImage' -as [type])) {
Add-Type @'
using System;
using System.Text;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace RooIndustriesValidationOwnership {
 public static class ProcessImage {
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool QueryFullProcessImageName(SafeProcessHandle h,int f,StringBuilder p,ref int n);
  static void Check(bool ok){if(!ok)throw new Win32Exception(Marshal.GetLastWin32Error());}
  [DllImport("kernel32.dll",SetLastError=true)] static extern SafeProcessHandle OpenProcess(uint a,bool i,int p);
  public static string Of(int pid){using(SafeProcessHandle h=OpenProcess(0x1000,false,pid)){Check(!h.IsInvalid);StringBuilder b=new StringBuilder(32768);int n=b.Capacity;Check(QueryFullProcessImageName(h,0,b,ref n));return b.ToString();}}
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool OpenProcessToken(IntPtr p,uint a,out SafeAccessTokenHandle t);
  [DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool LookupPrivilegeValue(string s,string n,out long l);
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool GetTokenInformation(SafeAccessTokenHandle t,int c,IntPtr b,int n,out int r);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  public static bool DebugEnabled(){SafeAccessTokenHandle t;Check(OpenProcessToken(GetCurrentProcess(),8,out t));using(t){long l;Check(LookupPrivilegeValue(null,"SeDebugPrivilege",out l));int n;GetTokenInformation(t,3,IntPtr.Zero,0,out n);IntPtr b=Marshal.AllocHGlobal(n);try{Check(GetTokenInformation(t,3,b,n,out n));for(int k=0;k<Marshal.ReadInt32(b);k++){if(Marshal.ReadInt64(b,4+k*12)==l)return (Marshal.ReadInt32(b,12+k*12)&2)!=0;}return false;}finally{Marshal.FreeHGlobal(b);}}}
 }
}
'@
}
function Get-CanonicalFramePath([string]$Path){
 $pending=[Collections.Generic.Stack[string]]::new()
 $cursor=$Path
 if($cursor.StartsWith('\\?\',[StringComparison]::OrdinalIgnoreCase)){$cursor=[RooIndustriesValidationOwnership.Native]::Plain($cursor)}
 $cursor=[RooIndustriesValidationOwnership.Native]::FullPath($cursor)
 $root=[IO.Path]::GetPathRoot($cursor)
 if($cursor.TrimEnd('\') -ine $root.TrimEnd('\')){$cursor=$cursor.TrimEnd('\')}else{$cursor=$root}
 while($true){
  try{$resolved=[RooIndustriesValidationOwnership.Native]::Canonical($cursor);break}
  catch [System.ComponentModel.Win32Exception]{
   if($_.Exception.NativeErrorCode -notin 2,3){throw}
   $plain=[RooIndustriesValidationOwnership.Native]::Plain($cursor).TrimEnd('\')
   if($plain -match '^\\\\[^\\]+\\[^\\]+$'){$resolved=$plain;break}
   $leaf=[IO.Path]::GetFileName($plain)
   $parent=[IO.Path]::GetDirectoryName($plain)
   if(-not$parent -or -not$leaf){throw}
   $pending.Push($leaf)
   $cursor=$parent
  }
 }
 $resolved=[RooIndustriesValidationOwnership.Native]::Plain($resolved)
 while($pending.Count){$leaf=$pending.Pop();if($resolved.EndsWith('\')){$resolved+=$leaf}else{$resolved+='\'+$leaf}}
 return $resolved
}
function New-FrameAwareDirectory([string]$Path,[string]$Purpose='',[string]$Lifetime='run',[switch]$Exclusive){
 if($env:ROO_INDUSTRIES_HARNESS_ROOT){
  if(-not(Get-Command New-HarnessDirectory -ErrorAction SilentlyContinue)){throw 'Harness directory ownership is unavailable.'}
  if(-not$script:Harness -or $script:Harness.Root -ine $env:ROO_INDUSTRIES_HARNESS_ROOT -or $script:Harness.FrameId -cne $env:ROO_INDUSTRIES_HARNESS_FRAME_ID -or $script:Harness.Manifest -cne $env:ROO_INDUSTRIES_HARNESS_MANIFEST_SHA256 -or $script:Harness.Nonce -cne $env:ROO_INDUSTRIES_HARNESS_NONCE){
   Open-HarnessRun $env:ROO_INDUSTRIES_HARNESS_ROOT $env:ROO_INDUSTRIES_HARNESS_FRAME_ID $env:ROO_INDUSTRIES_HARNESS_MANIFEST_SHA256 $env:ROO_INDUSTRIES_HARNESS_NONCE
  }
  if($Exclusive){New-HarnessDirectory $Path $Purpose $Lifetime|Out-Null}else{Ensure-HarnessOutputDirectory $Path};return
 }
 $full=Get-CanonicalFramePath $Path
 $root=$full
 while($root){
  $trimmed=$root.TrimEnd('\')
  $leaf=[IO.Path]::GetFileName($trimmed)
  if($leaf -match '^roo-industries-[A-Za-z0-9_-]+-[a-f0-9]{32}$'){
   foreach($ledger in (Join-Path $trimmed 'ledger.json'),(Join-Path $trimmed 'ledger.json.previous')){
    try{[void][IO.File]::GetAttributes($ledger);throw 'Harness directory ownership is unavailable.'}
    catch [IO.FileNotFoundException]{}
    catch [IO.DirectoryNotFoundException]{}
   }
  }
  $pathRoot=[IO.Path]::GetPathRoot($trimmed)
  if($trimmed -match '^\\\\[^\\]+\\[^\\]+$' -or ($pathRoot -and $trimmed -ieq $pathRoot.TrimEnd('\'))){break}
  $parent=[IO.Path]::GetDirectoryName($trimmed)
  if(-not$parent -or $parent -ceq $trimmed){break}
  $root=$parent
 }
 [IO.Directory]::CreateDirectory($Path)|Out-Null
}
