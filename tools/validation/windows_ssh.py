"""Inspect, stage, and validate a Windows development host directly over SSH."""
from __future__ import annotations
import os, runpy; GUARD = runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'vm_guard.py'))

import argparse
import atexit
import base64
import gzip
import hashlib
import io
import json
from pathlib import Path, PureWindowsPath
import re
import subprocess
import sys
import tarfile
import tempfile
import uuid
import zipfile

HARDWARE = GUARD['pc_driver']()
HARDWARE_JOB = 'Global\\RooIndustriesHardwareRun-' + uuid.uuid4().hex
HARDWARE_JOIN = {'holder': True}
COMMON = (Path(__file__).resolve().parent / 'SandboxVm' / 'SandboxVm.Common.ps1').read_text(encoding='utf-8-sig')
TRANSPORT = {'active': False}
RUNNERS = set()
HARDWARE_STATE = "$guard=Get-CimInstance -Namespace root\\Microsoft\\Windows\\DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction SilentlyContinue;'HARDWARE STATE '+(@{vbsStatus=$guard.VirtualizationBasedSecurityStatus;vbsConfigured=@($guard.SecurityServicesConfigured);vbsRunning=@($guard.SecurityServicesRunning);hyperV=[string](Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -ErrorAction SilentlyContinue).State;hypervisorPresent=(Get-CimInstance Win32_ComputerSystem).HypervisorPresent;vmms=[string](Get-Service vmms -ErrorAction SilentlyContinue).Status}|ConvertTo-Json -Compress)\n"


def only_windows_ssh(event, arguments):
    if event == 'subprocess.Popen' and not TRANSPORT['active']:
        command = arguments[1].split() if isinstance(arguments[1], str) else list(arguments[1] or [])
        program = command[0] if command else arguments[0]
        if Path(str(program)).name.casefold() in ('ssh', 'scp', 'ssh.exe', 'scp.exe'):
            raise RuntimeError('Only windows_ssh.py reaches a PC, and only through the validation VM session: use its invoke, run_transport and fetch_folder.')


sys.addaudithook(only_windows_ssh)
HOST_TOOLS = "(Join-Path $env:ProgramData 'RooIndustriesValidationVm\\host-tools')"
SESSION_TOOLS = ('SandboxVm/Invoke-IsolatedValidation.ps1', 'SandboxVm/New-ValidationBaseVhd.ps1', 'SandboxVm/SandboxVm.Common.ps1', 'SandboxVm/validation-guest-init.ps1', 'requirements.txt')
SESSION = {'name': os.environ.get('ROO_INDUSTRIES_VM_SESSION', ''), 'machine': ''}

SSH_OPTIONS = [
    '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15',
    '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3',
    '-o', 'ConnectionAttempts=1', '-o', 'ControlMaster=no', '-o', 'ControlPath=none',
    '-o', 'ProxyCommand=none', '-o', 'ProxyJump=none',
]
COMMAND_TIMEOUT = 75
TRANSFER_TIMEOUT = 300
SOURCE_TIMEOUT = 300
EVIDENCE_TIMEOUT = 600
CLEANUP_TIMEOUT = 900
# OpenSSH runs commands through Windows PowerShell, which hands a child process only the input that has already
# arrived; piping $input forwards the rest as it comes, so a script sent a moment late still reaches PowerShell.
# Plain ASCII keeps a profile's output encoding from adding a byte order mark to the script.
REMOTE_INPUT = '$OutputEncoding=[Text.Encoding]::ASCII;$input | '
CMD_LOADER = base64.b64encode((
    "$i=[Console]::OpenStandardInput();$b=[IO.MemoryStream]::new();while(($c=$i.ReadByte()) -ne 10){if($c -lt 0){[Console]::Error.WriteLine('SSH bootstrap ended before newline');exit 1};if($c -ne 13){$b.WriteByte($c)}};"
    "& ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([Text.Encoding]::ASCII.GetString($b.ToArray())))))"
).encode('utf-16le')).decode()
SHELLS = {}


class HostUnreachable(subprocess.CalledProcessError):
    def __init__(self, host: str, reason: str):
        super().__init__(255, ['ssh/scp', host], output='', stderr='host unreachable: ' + host + '. ' + reason)


class RemoteTimeout(subprocess.CalledProcessError):
    def __init__(self, host: str, reason: str):
        super().__init__(124, ['ssh/scp', host], output='', stderr=reason)


def run_transport(host: str, program: str, arguments, timeout: float = COMMAND_TIMEOUT, _host: bool = False, **kwargs):
    if program not in ('ssh', 'scp') or not host or host.startswith('-') or any(char.isspace() for char in host):
        raise ValueError('Use a valid SSH hostname or alias and ssh/scp transport.')
    if program == 'ssh' and not _host:
        raise ValueError('Commands reach a PC only through invoke, which runs them in the validation VM session.')
    if program == 'scp' and not _host and not HARDWARE:
        return copy_through_session(host, [str(value) for value in arguments], timeout, kwargs)
    kwargs['env'] = dict(kwargs.get('env') or os.environ, ROO_INDUSTRIES_PC_TRANSPORT='windows_ssh')
    TRANSPORT['active'] = True
    try:
        return subprocess.run([program, *SSH_OPTIONS, *(str(value) for value in arguments)],
                              timeout=timeout, check=True, **kwargs)
    except subprocess.TimeoutExpired:
        raise RemoteTimeout(host, 'The operation did not finish within ' + str(timeout) + ' seconds.') from None
    except subprocess.CalledProcessError as error:
        detail = error.stderr or error.stdout or ''
        if isinstance(detail, bytes):
            detail = detail.decode('utf-8', errors='replace')
        if error.returncode == 255 and any(message in detail.casefold() for message in ('connection timed out', 'connection refused',
                'network is unreachable', 'no route to host', 'could not resolve hostname',
                'connection closed', 'connection reset', 'broken pipe', 'timeout, server',
                'kex_exchange_identification')):
            raise HostUnreachable(host, detail.strip()[-1000:]) from None
        raise
    finally:
        TRANSPORT['active'] = False


def session_name(value: str) -> str:
    if not re.fullmatch('[A-Za-z0-9-]{1,40}', value):
        raise argparse.ArgumentTypeError('A validation VM session name has letters, digits and hyphens only.')
    return value


def require_runner(host: str, machine: str):
    if host in RUNNERS:
        return
    probe = "$b=Get-ItemProperty -LiteralPath 'HKLM:\\HARDWARE\\DESCRIPTION\\System\\BIOS';[string]($b.SystemManufacturer -eq 'Microsoft Corporation' -and $b.SystemProductName -eq 'Virtual Machine' -and [Environment]::GetEnvironmentVariable('ImageOS','Machine') -like 'win*')"
    if _invoke_host(host, machine, probe).stdout.strip() != 'True':
        raise ValueError('This check runs commands on the Windows host itself on purpose, so it runs only against a GitHub-hosted runner, never a PC.')
    RUNNERS.add(host)


def invoke_runner(host: str, machine: str, script: str, capture: bool = True, timeout: float = COMMAND_TIMEOUT):
    require_runner(host, machine)
    return _invoke_host(host, machine, script, capture, timeout)


def start_runner(host: str, machine: str, script: str):
    require_runner(host, machine)
    command = ['ssh', '-T', *SSH_OPTIONS, host, 'powershell.exe -NoProfile -NonInteractive -OutputFormat Text -ExecutionPolicy Bypass -EncodedCommand ' + base64.b64encode(script.encode('utf-16le')).decode()]
    TRANSPORT['active'] = True
    try:
        return command, subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=dict(os.environ, ROO_INDUSTRIES_PC_TRANSPORT='windows_ssh'))
    finally:
        TRANSPORT['active'] = False


def ps_literal(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def vm_session(host: str, machine: str):
    SESSION['machine'] = SESSION['machine'] or machine
    if not SESSION['name']:
        SESSION['name'] = 'session-' + uuid.uuid4().hex[:12]
        start_session(host, machine, SESSION['name'])
        atexit.register(stop_session, host, machine, SESSION['name'])
    return SESSION['name']


def start_session(host: str, machine: str, name: str):
    root = Path(__file__).resolve().parents[2]
    transfer = 'transfer\\' + uuid.uuid4().hex
    mark = transfer + '\\mark.json'
    folders = _invoke_host(host, machine, COMMON + f"\n$t={HOST_TOOLS};$c=Split-Path $t;New-ValidationCache $c;$null=Assert-ShadowRoom $c @($t) 'Starting a validation VM session';"
                           f"foreach($p in $t,(Join-Path $c 'transfer'),(Join-Path $c {ps_literal(transfer)})){{New-OwnedFolder $p}};'{{}}'|Set-Content -LiteralPath (Join-Path $c {ps_literal(mark)});$t").stdout.strip()
    for tool in SESSION_TOOLS:
        run_transport(host, 'scp', [root / 'tools/validation' / tool, host + ':' + folders.replace('\\', '/') + '/' + Path(tool).name], timeout=TRANSFER_TIMEOUT, _host=True, capture_output=True)
    with tempfile.TemporaryDirectory(prefix='roo-industries-session-') as staging:
        archive = Path(staging) / (name + '.zip')
        with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as bundle:
            for relative, content in snapshot_files(True).items():
                bundle.writestr(relative, content)
        folder = folders.rsplit('\\', 1)[0] + '\\' + transfer
        remote = folder + '\\' + archive.name
        run_transport(host, 'scp', [archive, host + ':' + remote.replace('\\', '/')], timeout=TRANSFER_TIMEOUT, _host=True, capture_output=True)
    _invoke_host(host, machine, f". (Join-Path {HOST_TOOLS} 'SandboxVm.Common.ps1');try{{& (Join-Path {HOST_TOOLS} 'Invoke-IsolatedValidation.ps1') -StartSession {ps_literal(name)} -SourceZip {ps_literal(remote)}}}"
                 f"finally{{Remove-OwnedTree {ps_literal(folder)}}}", capture=False, timeout=4 * 3600)


def stop_session(host: str, machine: str, name: str):
    _invoke_host(host, machine, f". (Join-Path {HOST_TOOLS} 'SandboxVm.Common.ps1');Stop-ValidationSession (Join-Path $env:ProgramData 'RooIndustriesValidationVm') {ps_literal(name)}", capture=False)


def copy_through_session(host: str, arguments, timeout, kwargs):
    machine = SESSION['machine']
    if not machine:
        raise ValueError('Run a PC command first so the validation VM session knows the expected Windows computer.')
    name = vm_session(host, machine)
    flags = [value for value in arguments if value.startswith('-')]
    source, target = [value for value in arguments if not value.startswith('-')][-2:]
    common = f". (Join-Path {HOST_TOOLS} 'SandboxVm.Common.ps1');"
    transfer = _invoke_host(host, machine, common + "$t=Join-Path $env:ProgramData ('RooIndustriesValidationVm\\transfer\\'+[Guid]::NewGuid().ToString('N'));New-OwnedFolder $t;'{}'|Set-Content -LiteralPath (Join-Path $t 'mark.json');New-OwnedFolder (Join-Path $t 'in');$t").stdout.strip()
    inbox = transfer + '\\in'
    try:
        if target.startswith(host + ':'):
            run_transport(host, 'scp', [*flags, source, host + ':' + inbox.replace('\\', '/') + '/'], timeout, _host=True, **kwargs)
            return _invoke_host(host, machine, common + f"Copy-IntoValidationSession {ps_literal(name)} {ps_literal(inbox)} {ps_literal(target[len(host) + 1:])}", timeout=timeout)
        remote = source[len(host) + 1:]
        _invoke_host(host, machine, common + f"Copy-FromValidationSession {ps_literal(name)} {ps_literal(remote)} {ps_literal(transfer)}", timeout=timeout)
        leaf = PureWindowsPath(remote.replace('/', '\\').rstrip('\\')).name
        return run_transport(host, 'scp', [*flags, host + ':' + (transfer + '\\out\\' + leaf).replace('\\', '/'), target], timeout, _host=True, **kwargs)
    finally:
        _invoke_host(host, machine, common + f"Remove-OwnedTree {ps_literal(transfer)}")


def invoke(host: str, machine: str, script: str, capture: bool = True, timeout: float = COMMAND_TIMEOUT):
    if len(script.encode('utf-8')) > 65536:
        raise ValueError('Inline Windows SSH scripts are limited to 65536 UTF-8 bytes; transfer bulk data to a protected file and invoke its verified path.')
    guarded = f"$ErrorActionPreference='Stop'; $ProgressPreference='SilentlyContinue'\nif ($env:COMPUTERNAME -ine {ps_literal(machine)}) {{throw 'Unexpected Windows computer'}}\n" + script
    if HARDWARE:
        return _invoke_host(host, machine, script, capture, timeout)
    name = vm_session(host, machine)
    packed = base64.b64encode(gzip.compress(guarded.encode('utf-8'))).decode()
    return _invoke_host(host, machine, f". (Join-Path {HOST_TOOLS} 'SandboxVm.Common.ps1');Invoke-InValidationSession {ps_literal(name)} '{packed}'", capture, timeout)


def _invoke_host(host: str, machine: str, script: str, capture: bool = True, timeout: float = COMMAND_TIMEOUT):
    guarded = (
        "$ErrorActionPreference='Stop'; $ProgressPreference='SilentlyContinue'\n"
        f"if ($env:COMPUTERNAME -ine {ps_literal(machine)}) {{throw 'Unexpected Windows computer'}}\n"
        + (COMMON + f"\nEnter-HardwareRun -Name '{HARDWARE_JOB}'" + (' -Join' if HARDWARE_JOIN['holder'] else '') + "\n" + HARDWARE_STATE if HARDWARE else '')
        + script
    )
    payload = guarded.encode('utf-8')
    if len(payload) > 131072:
        raise ValueError('The script and what windows_ssh.py adds around it exceed the 131072-byte SSH payload limit.')
    bootstrap = (
        "$ErrorActionPreference='Stop';[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false);$OutputEncoding=[Console]::OutputEncoding;try{"
        "$a=[AppDomain]::CurrentDomain.DefineDynamicAssembly([Reflection.AssemblyName]::new('S'),1);$b=$a.DefineDynamicModule('S').DefineType('RooIndustriesSshLifetime',385);$ready=$b.DefineField('Ready',[bool],22);"
        "$m=$b.DefinePInvokeMethod('Info','ntdll.dll','NtQueryInformationProcess',8214,1,[int],[type[]]@([IntPtr],[int],[IntPtr],[int],[int].MakeByRefType()),1,3);$m.SetImplementationFlags(128);"
        "$d=[Diagnostics.Process];$m=$b.DefineMethod('Watch',22,[void],[type[]]@($d));$il=$m.GetILGenerator();$loop=$il.DefineLabel();$quit=$il.DefineLabel();$count=$il.DeclareLocal([int]);$o=[Reflection.Emit.OpCodes];$il.Emit($o::Ldc_I4,20);$il.Emit($o::Stloc_0);$il.MarkLabel($loop);"
        "$il.Emit($o::Ldarg_0);$il.Emit($o::Ldc_I4,250);$il.Emit($o::Callvirt,$d.GetMethod('WaitForExit',[type[]]@([int])));$il.Emit($o::Brtrue,$quit);$il.Emit($o::Volatile);$il.Emit($o::Ldsfld,$ready);$il.Emit($o::Brtrue,$loop);"
        "$il.Emit($o::Ldloc_0);$il.Emit($o::Ldc_I4_1);$il.Emit($o::Sub);$il.Emit($o::Stloc_0);$il.Emit($o::Ldloc_0);$il.Emit($o::Ldc_I4_0);$il.Emit($o::Bgt,$loop);"
        "$il.Emit($o::Call,[Console].GetProperty('Error').GetGetMethod());$il.Emit($o::Ldstr,'SSH payload did not arrive within 5 seconds of PowerShell starting');$il.Emit($o::Callvirt,[IO.TextWriter].GetMethod('WriteLine',[type[]]@([string])));$il.MarkLabel($quit);"
        "$il.Emit($o::Ldc_I4_1);$il.Emit($o::Call,[Environment].GetMethod('Exit',[type[]]@([int])));$il.Emit($o::Ret);$native=$b.CreateType();"
        "$child=$d::GetCurrentProcess();$ssh=$null;$size=[IntPtr]::Size*6;$z=[Runtime.InteropServices.Marshal];$buf=$z::AllocHGlobal($size);"
        "try{for($i=0;$i -lt 12;$i++){[int]$written=0;if([RooIndustriesSshLifetime]::Info($child.Handle,0,$buf,$size,[ref]$written) -ne 0 -or $written -ne $size){throw 'SSH ancestry unavailable'};"
        "$parent=$d::GetProcessById($z::ReadIntPtr($buf,[IntPtr]::Size*5).ToInt32());$held=$parent.Handle;if($parent.StartTime -gt $child.StartTime){throw 'SSH ancestor identity changed'};"
        "if([IO.Path]::GetFileName($parent.MainModule.FileName) -in 'sshd.exe','sshd-session.exe'){$ssh=$parent;break};$child=$parent}}finally{$z::FreeHGlobal($buf)};"
        "if(-not$ssh){throw 'SSH session ancestor missing'};$watch=[Threading.Thread]::new([Delegate]::CreateDelegate([Threading.ThreadStart],$ssh,$native.GetMethod('Watch')));$watch.IsBackground=$true;$watch.Start();"
        "$inputStream=[IO.BufferedStream]::new([Console]::OpenStandardInput(),4096);$line=[Text.StringBuilder]::new();"
        "while($true){$c=$inputStream.ReadByte();if($c -lt 0){throw 'SSH payload ended before newline'};if($c -eq 10){break};if($c -eq 13){continue};if($line.Length -ge 174764){throw 'SSH payload exceeds 131072 bytes'};[void]$line.Append([char]$c)};"
        "$native.GetField('Ready').SetValue($null,$true);$bytes=[Convert]::FromBase64String($line.ToString());if($bytes.Length -gt 131072){throw 'SSH payload exceeds 131072 bytes'};$s=[Text.Encoding]::UTF8.GetString($bytes);& ([scriptblock]::Create($s));if(-not$?){exit 1};exit 0"
        "}catch{[Console]::Error.WriteLine($_.Exception.Message.Substring(0,[Math]::Min(2048,$_.Exception.Message.Length)));exit 1}"
    )
    powershell = 'powershell.exe -NoProfile -NonInteractive -OutputFormat Text -ExecutionPolicy Bypass -EncodedCommand '
    if remote_shell_is_cmd(host):
        command, first = powershell + CMD_LOADER, base64.b64encode(bootstrap.encode('utf-8')).decode() + '\n'
    else:
        command, first = REMOTE_INPUT + powershell + base64.b64encode(bootstrap.encode('utf-16le')).decode(), ''
    result = run_transport(host, 'ssh', ['-T', host, command], timeout=timeout, _host=True,
                          input=first + base64.b64encode(payload).decode() + '\n',
                          capture_output=capture, text=True, encoding='utf-8')
    return result


def remote_shell_is_cmd(host: str):
    if host not in SHELLS:
        probe = run_transport(host, 'ssh', ['-T', host, 'echo %COMSPEC%'], _host=True, input='', capture_output=True, text=True, encoding='utf-8')
        SHELLS[host] = probe.stdout.strip().casefold().endswith('cmd.exe')
    return SHELLS[host]



def fetch_folder(host: str, machine: str, remote: str, local):
    invoke(host, machine, harness_tree_helpers() + f"\n$null=@(Get-HarnessTree {ps_literal(remote)})")
    return run_transport(host, 'scp', ['-r', host + ':' + remote.replace('\\', '/'), str(local)], timeout=TRANSFER_TIMEOUT, capture_output=True)


def inspect(host: str, machine: str):
    script = (
        "$identity=[Security.Principal.WindowsIdentity]::GetCurrent(); "
        "@{machine=$env:COMPUTERNAME;user=$identity.Name;temp=[IO.Path]::GetTempPath();"
        "admin=[Security.Principal.WindowsPrincipal]::new($identity).IsInRole("
        "[Security.Principal.WindowsBuiltInRole]::Administrator)}|ConvertTo-Json -Compress"
    )
    return json.loads(invoke(host, machine, script).stdout)


def harness_tree_helpers():
    root = Path(__file__).resolve().parents[2]
    native = (root / 'tools/validation/LoadTimes/CleanupOwnership.Common.ps1').read_text()
    native = native[native.index('\n') + 1:] if native.startswith('using module') else native
    native = native.split('function Copy-OwnedProbe(')[0]
    text = (root / 'tools/validation/Update/Harness.Common.ps1').read_text()
    return native + text[text.index('function Get-HarnessLongPath('):text.index('function Test-HarnessVisiblePath(')]


REMOTE_GUARDS = harness_tree_helpers() + r"""
function Assert-PlainAncestry([string]$Path) {
 $p=(Get-HarnessPlainPath $Path)
 while($p){if([IO.File]::GetAttributes((Get-HarnessLongPath $p)) -band [IO.FileAttributes]::ReparsePoint){throw ('Reparse ancestry: '+$p)};$p=[IO.Path]::GetDirectoryName($p)}
}
function Assert-ProtectedFrame([string]$Path) {
 Assert-PlainAncestry $Path
 $acl=Get-Acl -LiteralPath (Get-HarnessToolPath $Path)
 if($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin 'S-1-5-18','S-1-5-32-544'){throw 'Source frame owner is not admin'}
 foreach($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])){if($ace.AccessControlType -eq 'Allow' -and $ace.IdentityReference.Value -notin 'S-1-5-18','S-1-5-32-544' -and ([long]$ace.FileSystemRights -band 0x500D0156)){throw ('Source frame writable by '+$ace.IdentityReference.Value)}}
}
function New-ProtectedFrame([string]$Path,[string]$ReadSid) {
 if($PSBoundParameters.ContainsKey('ReadSid') -and $ReadSid -cne [Security.Principal.WindowsIdentity]::GetCurrent().User.Value){throw 'Source reader SID is not the current test user'}
 if(Test-HarnessPath $Path){throw 'Existing source frame retained; allocate another GUID'}
 Assert-ProtectedFrame ([IO.Path]::GetDirectoryName($Path))
 $acl=[Security.AccessControl.DirectorySecurity]::new();$acl.SetAccessRuleProtection($true,$false);$acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
 foreach($sid in 'S-1-5-18','S-1-5-32-544'){$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
 $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-3-4'),'ReadAndExecute','ContainerInherit,ObjectInherit','None','Allow'))
 if($PSBoundParameters.ContainsKey('ReadSid')){$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($ReadSid),'ReadAndExecute','ContainerInherit,ObjectInherit','None','Allow'))}
 [IO.Directory]::CreateDirectory((Get-HarnessLongPath $Path),$acl)|Out-Null
 Assert-ProtectedFrame $Path
}
function Assert-SourceSnapshot([string]$Source,[string]$Expected,[switch]$ExactFileSet) {
 Assert-ProtectedFrame $Source
 $manifestPath=Join-Path $Source 'source-verification.json'
 if((Get-HarnessFileSha256 $manifestPath) -ine $Expected){throw 'Source manifest receipt changed'}
 $m=[IO.File]::ReadAllText((Get-HarnessLongPath $manifestPath))|ConvertFrom-Json
 if($m.protocol -cne 'roo-industries-source-snapshot/v2' -or $m.machine -ine $env:COMPUTERNAME -or $m.sid -cne [Security.Principal.WindowsIdentity]::GetCurrent().User.Value){throw 'Source scope changed'}
 if(-not$m.files -or @($m.files.PSObject.Properties).Count -eq 0){throw 'Empty source manifest'}
 if($ExactFileSet){
 $actual=@(Get-HarnessTree $Source -FilesOnly|ForEach-Object {$n=$_.FullName.Substring($Source.TrimEnd('\').Length+1).Replace('\','/');if($n -ne 'source-verification.json' -and ($m.files.PSObject.Properties[$n] -or $n -notmatch '(^|/)(bin|obj|artifacts|\.git)(/|$)')){$n}})
 $wanted=@($m.files.PSObject.Properties.Name)
 if(@(Compare-Object $actual $wanted -CaseSensitive).Count){throw 'Staged source file set differs; stage a fresh frame.'}
 }
 foreach($f in $m.files.PSObject.Properties){$p=(Get-HarnessPlainPath (Join-Path $Source $f.Name));if(-not$p.StartsWith($Source.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'Manifest traversal'};Assert-PlainAncestry $p;if((Get-HarnessFileSha256 $p) -ine $f.Value){throw ('Staged bytes changed: '+$f.Name)}}
 return $m
}
"""

REMOTE_GUARDS += "\nfunction Assert-FrameSourceSnapshot([string]$Source,[string]$Expected){Assert-SourceSnapshot $Source $Expected -ExactFileSet}\n"


def validate_receipt(machine: str, receipt: dict):
    fields = ('machine', 'sid', 'frameId', 'runRoot', 'stagingPath', 'manifestSha256')
    if not isinstance(receipt, dict) or any(not isinstance(receipt.get(key), str) or not receipt[key] for key in fields):
        raise ValueError('Incomplete source frame receipt.')
    if receipt['machine'].casefold() != machine.casefold() or not re.fullmatch('[0-9a-f]{32}', receipt['frameId']) or not re.fullmatch('[0-9a-fA-F]{64}', receipt['manifestSha256']):
        raise ValueError('Source receipt identity differs.')
    source, frame = PureWindowsPath(receipt['stagingPath']), PureWindowsPath(receipt['runRoot'])
    if source.parent != frame or source.name != 'source' or not frame.name.endswith('-' + receipt['frameId']) or not frame.name.startswith('roo-industries-'):
        raise ValueError('Source paths are outside their retained GUID frame.')


def verify_frame_source(host: str, machine: str, receipt: dict):
    validate_receipt(machine, receipt)
    try:
        invoke(host, machine, REMOTE_GUARDS + f"\n$m=Assert-FrameSourceSnapshot {ps_literal(receipt['stagingPath'])} {ps_literal(receipt['manifestSha256'])}; 'source verified'", timeout=SOURCE_TIMEOUT)
    except subprocess.CalledProcessError as error:
        raise ValueError((error.stdout or '') + (error.stderr or '')) from None


def is_pkcs12(data: bytes):
    def tlv(offset):
        if offset + 2 > len(data):
            raise ValueError()
        tag, length = data[offset], data[offset + 1]
        start = offset + 2
        if length & 128:
            count = length & 127
            if not 1 <= count <= 4 or start + count > len(data):
                raise ValueError()
            length = int.from_bytes(data[start:start + count], 'big')
            start += count
        end = start + length
        if end > len(data):
            raise ValueError()
        return tag, start, end
    try:
        tag, start, end = tlv(0)
        if tag != 48 or end != len(data):
            return False
        tag, integer, next_item = tlv(start)
        if tag != 2 or data[integer:next_item] != b'\x03':
            return False
        tag, content, _ = tlv(next_item)
        if tag != 48:
            return False
        tag, oid, oid_end = tlv(content)
        return tag == 6 and data[oid:oid_end] in (bytes.fromhex('2a864886f70d010701'), bytes.fromhex('2a864886f70d010702'))
    except ValueError:
        return False


def snapshot_files(include_frontend: bool = True, root: Path | None = None):
    root = root or Path(__file__).resolve().parents[2]
    names = subprocess.check_output(['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard'], cwd=root).decode().split('\0')
    files = sorted(set(name for name in names if name and (include_frontend or not name.startswith('docs/internal/frontend/')) and (root / name).is_file()))
    for name in files:
        if Path(name).suffix.casefold() in ('.pem', '.key', '.pfx', '.p12', '.snk'):
            raise ValueError('Private signing material cannot be staged: ' + name)
        if (root / name).is_symlink() or '..' in Path(name).parts or Path(name).is_absolute():
            raise ValueError('Unsafe snapshot source: ' + name)
    contents = {name: (root / name).read_bytes() for name in files}
    for name, data in contents.items():
        if b'PRIVATE ' + b'KEY-----' in data or is_pkcs12(data):
            raise ValueError('Private signing material cannot be staged: ' + name)
    return contents


def local_manifest(include_frontend: bool = True):
    return {name: hashlib.sha256(data).hexdigest() for name, data in snapshot_files(include_frontend).items()}


def assert_external_signing_key(path: Path):
    root = Path(__file__).resolve().parents[2]
    common = Path(subprocess.check_output(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'], cwd=root, text=True).strip()).parent
    key = path.resolve()
    if any(key.is_relative_to(folder.resolve()) for folder in (root, common)):
        raise ValueError('--signing-key must resolve outside the repository and its worktrees.')


def verify_local_source(host: str, machine: str, receipt: dict):
    current = local_manifest(receipt.get('frontendIncluded', True))
    validate_receipt(machine, receipt)
    raw = invoke(host, machine, REMOTE_GUARDS + f"\n$m=Assert-FrameSourceSnapshot {ps_literal(receipt['stagingPath'])} {ps_literal(receipt['manifestSha256'])};$m.files|ConvertTo-Json -Depth 5 -Compress", timeout=SOURCE_TIMEOUT).stdout
    staged = json.loads(raw)
    if staged != current:
        raise ValueError('Local files differ from the source manifest; stage a fresh frame.')
    return hashlib.sha256(json.dumps(current, sort_keys=True).encode()).hexdigest()


def upload_frame(host: str, machine: str, directory: str, include_frontend: bool = False,
           parent: str | None = None):
    if not re.fullmatch(r'roo-industries-[a-z0-9-]{1,70}', directory):
        raise ValueError('Use a roo-industries- prefixed source frame name.')
    if not parent:
        raise ValueError('Specify an existing verified admin-protected staging parent.')
    contents = snapshot_files(include_frontend)
    root = Path(__file__).resolve().parents[2]
    identity = inspect(host, machine)
    if not identity['admin']:
        raise ValueError('Protected staging requires an administrator token.')
    scope = json.loads(invoke(host, machine, "$i=[Security.Principal.WindowsIdentity]::GetCurrent();@{sid=$i.User.Value;system=[Environment]::SystemDirectory}|ConvertTo-Json -Compress").stdout)
    frame_id = uuid.uuid4().hex
    remote_root = parent.rstrip('\\/') + '\\' + directory + '-' + frame_id
    remote_source = remote_root + '\\source'
    manifest = {
        'protocol': 'roo-industries-source-snapshot/v2', 'machine': identity['machine'],
        'sid': scope['sid'], 'frameId': frame_id,
        'commit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root).decode().strip(),
        'files': {name: hashlib.sha256(data).hexdigest() for name, data in contents.items()},
    }
    data = json.dumps(manifest, sort_keys=True).encode()
    receipt = {'machine': identity['machine'], 'sid': scope['sid'], 'frameId': frame_id,
               'runRoot': remote_root, 'stagingPath': remote_source,
               'manifestSha256': hashlib.sha256(data).hexdigest(),
               'sourceCommit': manifest['commit'], 'sourceFileCount': len(contents),
               'frontendIncluded': include_frontend}
    ledger_scope = base64.b64encode(json.dumps(dict(receipt, nonce=frame_id)).encode()).decode()
    create = REMOTE_GUARDS + f"\n$r={ps_literal(remote_root)};$s={ps_literal(remote_source)};New-ProtectedFrame $r;"
    create += f"$scope=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{ledger_scope}'))|ConvertFrom-Json;"
    create += r"""
$item=Get-HarnessItem $r
$entries=@(@{id=[Guid]::NewGuid().ToString('N');nonce=$scope.nonce;kind='folder';identity=@{path=$r;creationTimeFileTimeUtc=$item.CreationTimeUtc.ToFileTimeUtc().ToString()};purpose='source-frame';lifetime='frame';state='active';metadata=$null;cleanupError=$null})
$l=@{protocol='roo-harness-ledger/v1';machine=$env:COMPUTERNAME;frameId=$scope.frameId;manifestSha256=$scope.manifestSha256;entries=$entries;invocations=@()}
$bytes=[Text.UTF8Encoding]::new($false).GetBytes(($l|ConvertTo-Json -Depth 30));$f=[IO.FileStream]::new((Get-HarnessLongPath (Join-Path $r 'ledger.json')),[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None);try{$f.Write($bytes,0,$bytes.Length);$f.Flush($true)}finally{$f.Dispose()}
"""
    create += f"New-ProtectedFrame $s {ps_literal(scope['sid'])};"
    create += r"""
$item=Get-HarnessItem $s
$l.entries+=@(@{id=[Guid]::NewGuid().ToString('N');nonce=$scope.nonce;kind='folder';identity=@{path=$s;creationTimeFileTimeUtc=$item.CreationTimeUtc.ToFileTimeUtc().ToString()};purpose='source-frame';lifetime='frame';state='active';metadata=$null;cleanupError=$null})
$bytes=[Text.UTF8Encoding]::new($false).GetBytes(($l|ConvertTo-Json -Depth 30));$f=[IO.FileStream]::new((Get-HarnessLongPath (Join-Path $r 'ledger.json')),[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None);try{$f.SetLength(0);$f.Write($bytes,0,$bytes.Length);$f.Flush($true)}finally{$f.Dispose()}
"""
    invoke(host, machine, create)
    retained = Path(tempfile.gettempdir()) / ('roo-windows-frame-' + frame_id + '.json')
    with retained.open('x') as output:
        json.dump(receipt, output, indent=2)
    with tempfile.TemporaryDirectory(prefix='roo-industries-source-upload-') as staging:
        archive = Path(staging) / 'source.tar.gz'
        with tarfile.open(archive, 'w:gz') as bundle:
            for name, content in contents.items():
                entry = tarfile.TarInfo(name); entry.size = len(content)
                bundle.addfile(entry, io.BytesIO(content))
            entry = tarfile.TarInfo('source-verification.json'); entry.size = len(data)
            bundle.addfile(entry, io.BytesIO(data))
        destination = host + ':' + remote_root.replace('\\', '/') + '/source.tar.gz'
        run_transport(host, 'scp', [str(archive), destination], timeout=TRANSFER_TIMEOUT, capture_output=True)
        record = harness_tree_helpers() + f"$r={ps_literal(remote_root)};$archive={ps_literal(remote_root + '/source.tar.gz')};"
        record += r"""
$item=Get-HarnessItem $archive
$f=[IO.FileStream]::new((Get-HarnessLongPath (Join-Path $r 'ledger.json')),[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
try{$reader=[IO.StreamReader]::new($f,[Text.Encoding]::UTF8,$true,4096,$true);try{$l=$reader.ReadToEnd()|ConvertFrom-Json}finally{$reader.Dispose()}
$l.entries=@($l.entries)+@(@{id=[Guid]::NewGuid().ToString('N');nonce=$l.frameId;kind='file';identity=@{path=$item.FullName;creationTimeFileTimeUtc=$item.CreationTimeUtc.ToFileTimeUtc().ToString();hash=(Get-HarnessFileSha256 $archive)};purpose='source-archive';lifetime='frame';state='active';metadata=$null;cleanupError=$null})
$bytes=[Text.UTF8Encoding]::new($false).GetBytes(($l|ConvertTo-Json -Depth 30));$f.Position=0;$f.SetLength(0);$f.Write($bytes,0,$bytes.Length);$f.Flush($true)}finally{$f.Dispose()}
"""
        invoke(host, machine, record)
        invoke(host, machine, REMOTE_GUARDS + f"\n$source={ps_literal(remote_source)};Set-Location -LiteralPath (Get-HarnessToolPath $source);& (Get-HarnessToolPath (Join-Path ([Environment]::SystemDirectory) 'tar.exe')) -xzf (Get-HarnessToolPath {ps_literal(remote_root + '/source.tar.gz')});if($LASTEXITCODE -ne 0){{throw 'Source extraction failed'}};$m=Assert-FrameSourceSnapshot $source {ps_literal(receipt['manifestSha256'])};'source verified'", timeout=SOURCE_TIMEOUT)
    return receipt


def enter_host_lease(host, machine, receipt):
    validate_receipt(machine, receipt)
    body = ". " + ps_literal(receipt['stagingPath'] + '/tools/validation/Update/Harness.Common.ps1') + ";Open-HarnessRun " + " ".join(ps_literal(receipt[k]) for k in ('runRoot', 'frameId', 'manifestSha256')) + " " + ps_literal(receipt['frameId']) + ";Enter-HarnessHostLease"
    return invoke(host, machine, body)


def safe_archive_path(name):
    normalized = name.replace('\\', '/')
    path = Path(normalized)
    if name.startswith(('\\\\', '\\\\?\\')) or ':' in name or '..' in name or path.is_absolute():
        raise ValueError('Unsafe archive member: ' + name)
    return path


def completion(output: str):
    for line in reversed(output.splitlines()):
        if line.startswith('{'):
            value = json.loads(line)
            if 'completion' in value and 'nonce' in value:
                return value
    raise ValueError('Interactive completion is missing its invocation nonce.')


def read_result(host: str, machine: str, receipt: dict, name: str, nonce: str):
    validate_receipt(machine, receipt)
    if not re.fullmatch('[0-9a-f]{32}', nonce):
        raise ValueError('Result nonce is invalid.')
    script = f". {ps_literal(receipt['stagingPath'] + '/tools/validation/Update/Harness.Common.ps1')};Open-HarnessRun {ps_literal(receipt['runRoot'])} {ps_literal(receipt['frameId'])} {ps_literal(receipt['manifestSha256'])} {ps_literal(nonce)} -ReadOnly;Read-HarnessLatestResult {ps_literal(name)} -Nonce {ps_literal(nonce)}|ConvertTo-Json -Depth 60 -Compress"
    return json.loads(invoke(host, machine, script).stdout)


def interactive_frame(host: str, machine: str, receipt: dict, script: str, arguments: dict,
                minutes: float, task_name: str | None = None, logon_type: int = 3):
    validate_receipt(machine, receipt)
    relative = Path(script.replace('\\', '/'))
    if relative.is_absolute() or '..' in relative.parts:
        raise ValueError('Script must be relative to the verified source.')
    if minutes <= 0 or minutes > 240 or logon_type not in (3, 5):
        raise ValueError('Invalid bounded task duration or logon type.')
    if not all(re.fullmatch('[A-Za-z][A-Za-z0-9]*', key) for key in arguments):
        raise ValueError('Invalid parameter name.')
    if 'Source' in arguments and PureWindowsPath(arguments['Source']) != PureWindowsPath(receipt['stagingPath']):
        raise ValueError('Source argument differs from the verified frame; stage a fresh frame.')
    task_name = task_name or 'RooIndustries_Verify_' + uuid.uuid4().hex
    if not re.fullmatch('[A-Za-z0-9_-]{1,120}', task_name):
        raise ValueError('Invalid private task name.')
    nonce = uuid.uuid4().hex
    run = receipt['runRoot'] + '\\execution-' + nonce
    payload = base64.b64encode(json.dumps(arguments).encode()).decode()
    context = base64.b64encode(json.dumps(dict(protocol='roo-industries-verification-invocation/v2', run=run, taskName=task_name, nonce=nonce, frame=receipt)).encode()).decode()
    common = ps_literal(receipt['stagingPath'] + '/tools/validation/Update/Harness.Common.ps1')
    scope = f"Open-HarnessRun {ps_literal(receipt['runRoot'])} {ps_literal(receipt['frameId'])} {ps_literal(receipt['manifestSha256'])} '{nonce}'"
    child = (f". {ps_literal(receipt['stagingPath'] + '/tools/validation/SandboxVm/SandboxVm.Common.ps1')};Join-HardwareRun '{HARDWARE_JOB}';" if HARDWARE else '') + f"$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false);$OutputEncoding=[Console]::OutputEncoding;try{{$global:RooIndustriesVerificationInvocationContext=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{context}'))|ConvertFrom-Json;. {common};{scope};$deadline=[DateTime]::UtcNow.AddSeconds(15);while(-not(Get-HarnessProcess $PID)){{if([DateTime]::UtcNow -gt $deadline){{throw 'Child creation was not recorded'}};Start-Sleep -Milliseconds 50}};$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{payload}'))|ConvertFrom-Json;$scope=if($p.OutRoot){{$p.OutRoot}}elseif($p.OutputRoot){{$p.OutputRoot}}else{{$run}};Initialize-HarnessInvocation {ps_literal(relative.stem)} $scope|Out-Null;$env:ROO_HARNESS_NONCE='{nonce}';if($scope -ne $run){{Ensure-HarnessOutputDirectory $scope}};$a=@{{}};foreach($v in $p.PSObject.Properties){{$a[$v.Name]=$v.Value}};& (Get-HarnessToolPath {ps_literal(receipt['stagingPath'] + '/' + str(relative))}) @a;if(-not$?){{exit 1}};exit 0}}catch{{Write-Output ('FAIL child exception :: '+$_.Exception.Message+' :: '+$_.ScriptStackTrace);exit 1}}"
    child_encoded = base64.b64encode(child.encode('utf-16le')).decode()
    wrapper = "\n".join([
        "$ErrorActionPreference='Stop'", f". {common}", scope,
        f"$run={ps_literal(run)};$deadline=[DateTime]::UtcNow.AddSeconds(15)",
        "while(-not(Test-OwnedDescendant $PID)){if([DateTime]::UtcNow -gt $deadline){throw 'Wrapper is not a descendant of the owned scheduled action'};Start-Sleep -Milliseconds 50}",
        "$self=Get-HarnessProcess $PID;Invoke-HarnessLedger {param($ledger) $entry=@($ledger.entries|Where-Object id -CEQ $self.LedgerId)[0];$entry.lifetime='runner';$entry.purpose='interactive-wrapper'}|Out-Null",
        "$p=$null;$r=$null;$exit=1;$status='failed'",
        "try{",
        f"$p=Start-Process -FilePath (Get-HarnessToolPath (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\\v1.0\\powershell.exe')) -ArgumentList '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand {child_encoded}' -WindowStyle Hidden -RedirectStandardOutput (Get-HarnessToolPath (Join-Path $run 'child.log')) -RedirectStandardError (Get-HarnessToolPath (Join-Path $run 'child-error.log')) -PassThru",
        "$r=Register-HarnessStartedProcess $p 'interactive-child' 'runner'",
        f"if(-not$p.WaitForExit({int(minutes * 60000)})){{Remove-HarnessEntry (@(Get-HarnessEntries|Where-Object id -CEQ $r.LedgerId)[0]);throw 'Child timeout'}}",
        "$p.Refresh();$exit=$p.ExitCode;if($exit -eq 0){$status='completed'}",
        "}catch{Write-HarnessResult $run 'wrapper-error.json' @{error=$_.Exception.ToString()}|Out-Null}finally{",
        "if($r -and -not$p.HasExited){Remove-HarnessEntry (@(Get-HarnessEntries|Where-Object id -CEQ $r.LedgerId)[0])}",
        "$final=if($exit -eq 0){'pass'}else{'fail'};try{$final=Complete-HarnessInvocation $final -Cleanup;if($final -ne 'pass'){$status='failed';$exit=1}}catch{$status='failed';$exit=1;Write-HarnessResult $run 'cleanup-error.json' @{error=$_.Exception.Message}|Out-Null}",
        f"Write-HarnessResult $run 'done.json' @{{nonce='{nonce}';status=$status;childExit=$exit;childIdentity=$(if($r){{$r.Identity}}else{{$null}})}}|Out-Null",
        "}", "exit $exit",
    ])
    wrapper_path = run + '\\wrapper-' + nonce + '.ps1'
    args = '--headless "SYSTEM_POWERSHELL" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + wrapper_path + '"'
    setup = REMOTE_GUARDS + f"\n$m=Assert-FrameSourceSnapshot {ps_literal(receipt['stagingPath'])} {ps_literal(receipt['manifestSha256'])};if($m.frameId -cne {ps_literal(receipt['frameId'])} -or $m.sid -cne {ps_literal(receipt['sid'])}){{throw 'Source run receipt scope differs'}};. {common};{scope};New-HarnessDirectory {ps_literal(run)} 'interactive-output'|Out-Null;"
    setup += f"New-HarnessText (Get-HarnessToolPath {ps_literal(wrapper_path)}) {ps_literal(wrapper)} 'interactive-wrapper-script' 'runner'|Out-Null;\n"
    setup += f"$name={ps_literal(task_name)};$run={ps_literal(run)};$taskReceipt=$null;$completed=$null;$action=$null\n"
    setup += "$user=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value;$system=[Environment]::SystemDirectory\n"
    setup += f"$arguments={ps_literal(args)}.Replace('SYSTEM_POWERSHELL',(Join-Path $system 'WindowsPowerShell\\v1.0\\powershell.exe'))\n"
    setup += "try{\n"
    setup += f"$taskReceipt=Register-OwnedProbeTask $name (Join-Path $system 'conhost.exe') $arguments $run $(if({logon_type} -eq 5){{'S-1-5-18'}}else{{$user}}) {max(1,int(minutes)+2)} {logon_type};$taskEntry=Add-HarnessEntry 'task' $taskReceipt 'interactive-task' 'runner';Write-HarnessResult $run 'task.json' $taskReceipt|Out-Null;Assert-OwnedTaskUnchanged $taskReceipt\n"
    setup += "$trigger=[DateTime]::UtcNow;$running=(Get-OwnedTaskFolder '\\').GetTask($name).Run($null);$deadline=[DateTime]::UtcNow.AddSeconds(15);do{$matches=@(Get-CimInstance Win32_Process -Filter \"Name='conhost.exe'\"|Where-Object {$_.CreationDate.ToUniversalTime() -ge $trigger -and $_.CommandLine -and $_.CommandLine.IndexOf($arguments,[StringComparison]::Ordinal) -ge 0});if($matches.Count -gt 1){throw 'Scheduled action identity is ambiguous'};if($matches.Count -eq 1){$actionId=[int]$matches[0].ProcessId;break};Start-Sleep -Milliseconds 50}while([DateTime]::UtcNow -lt $deadline);if(-not$actionId){throw 'Exact scheduled action PID unavailable'};Assert-OwnedTaskUnchanged $taskReceipt;$action=Register-HarnessStartedProcess (Get-Process -Id $actionId) 'interactive-action' 'runner'\n"
    setup += f"$deadline=[DateTime]::UtcNow.AddMinutes({minutes+1});while([DateTime]::UtcNow -lt $deadline){{try{{$completed=Read-HarnessLatestResult 'done.json' -Nonce '{nonce}'}}catch{{$completed=$null}};if($completed){{break}};Start-Sleep -Milliseconds 250}}\n"
    setup += "}finally{if($taskReceipt){Assert-OwnedTaskUnchanged $taskReceipt;$items=@(Get-HarnessEntries|Where-Object {$_.nonce -ceq $script:Harness.Nonce -and $_.lifetime -eq 'runner' -and $_.state -eq 'active'});[array]::Reverse($items);foreach($item in $items){Remove-HarnessEntry $item}}}\n"
    setup += "foreach($f in 'child.log','child-error.log'){$p=Join-Path $run $f;if(Test-HarnessPath $p){[IO.File]::ReadAllLines((Get-HarnessLongPath $p),[Text.Encoding]::UTF8)}}\n"
    setup += f"$errors=@(Get-HarnessEntries|Where-Object {{$_.nonce -ceq '{nonce}' -and $_.state -eq 'error'}});$ok=$completed -and $completed.nonce -ceq '{nonce}' -and $completed.status -ceq 'completed' -and $completed.childExit -eq 0 -and -not$errors.Count;@{{run=$run;nonce='{nonce}';frameId={ps_literal(receipt['frameId'])};task=$name;completion=$completed;passed=[bool]$ok}}|ConvertTo-Json -Depth 15 -Compress\nif(-not$ok){{exit 1}}"
    return invoke(host, machine, setup, timeout=(minutes + 2) * 60)


def upload(host: str, machine: str, directory: str, include_frontend: bool = False,
           parent: str | None = None):
    if not re.fullmatch(r'roo-industries-[a-z0-9-]{1,70}', directory):
        raise ValueError('Use a roo-industries- prefixed source frame name.')
    if not parent:
        raise ValueError('Specify an existing verified admin-protected staging parent.')
    contents = snapshot_files(include_frontend)
    identity = inspect(host, machine)
    if not identity['admin']:
        raise ValueError('Protected staging requires an administrator token.')
    scope = json.loads(invoke(host, machine, "$i=[Security.Principal.WindowsIdentity]::GetCurrent();@{sid=$i.User.Value;system=[Environment]::SystemDirectory}|ConvertTo-Json -Compress").stdout)
    frame_id = uuid.uuid4().hex
    remote_root = parent.rstrip('\\/') + '\\' + directory + '-' + frame_id
    remote_source = remote_root + '\\source'
    root = Path(__file__).resolve().parents[2]
    manifest = {
        'protocol': 'roo-industries-source-snapshot/v2', 'machine': identity['machine'],
        'sid': scope['sid'], 'frameId': frame_id,
        'commit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root).decode().strip(),
        'files': {name: hashlib.sha256(data).hexdigest() for name, data in contents.items()},
    }
    data = json.dumps(manifest, sort_keys=True).encode()
    receipt = {'machine': identity['machine'], 'sid': scope['sid'], 'frameId': frame_id,
               'runRoot': remote_root, 'stagingPath': remote_source,
               'manifestSha256': hashlib.sha256(data).hexdigest(),
               'sourceCommit': manifest['commit'], 'sourceFileCount': len(contents),
               'frontendIncluded': include_frontend}
    invoke(host, machine, REMOTE_GUARDS + f"\nNew-ProtectedFrame {ps_literal(remote_root)};New-ProtectedFrame {ps_literal(remote_source)} {ps_literal(scope['sid'])}")
    with tempfile.TemporaryDirectory(prefix='roo-industries-source-upload-') as staging:
        archive = Path(staging) / 'source.tar.gz'
        with tarfile.open(archive, 'w:gz') as bundle:
            for name, content in contents.items():
                entry = tarfile.TarInfo(name); entry.size = len(content)
                bundle.addfile(entry, io.BytesIO(content))
            entry = tarfile.TarInfo('source-verification.json'); entry.size = len(data)
            bundle.addfile(entry, io.BytesIO(data))
        destination = host + ':' + remote_root.replace('\\', '/') + '/source.tar.gz'
        run_transport(host, 'scp', [str(archive), destination], timeout=TRANSFER_TIMEOUT, capture_output=True)
        invoke(host, machine, REMOTE_GUARDS + f"\n$source={ps_literal(remote_source)};Set-Location -LiteralPath (Get-HarnessToolPath $source);& (Get-HarnessToolPath (Join-Path ([Environment]::SystemDirectory) 'tar.exe')) -xzf (Get-HarnessToolPath {ps_literal(remote_root + '/source.tar.gz')});if($LASTEXITCODE -ne 0){{throw 'Source extraction failed'}};$m=Assert-SourceSnapshot $source {ps_literal(receipt['manifestSha256'])};'source verified'", timeout=SOURCE_TIMEOUT)
    return receipt

def verify_source(host: str, machine: str, receipt: dict):
    validate_receipt(machine, receipt)
    invoke(host, machine, REMOTE_GUARDS + f"\n$m=Assert-SourceSnapshot {ps_literal(receipt['stagingPath'])} {ps_literal(receipt['manifestSha256'])}; 'source verified'", timeout=SOURCE_TIMEOUT)

def interactive(host: str, machine: str, receipt: dict, script: str, arguments: dict,
                minutes: float, task_name: str | None = None, logon_type: int = 3):
    validate_receipt(machine, receipt)
    relative = Path(script.replace('\\', '/'))
    if relative.is_absolute() or '..' in relative.parts:
        raise ValueError('Script must be relative to the verified source.')
    if minutes <= 0 or minutes > 240 or logon_type not in (3, 5):
        raise ValueError('Invalid bounded task duration or logon type.')
    if not all(re.fullmatch('[A-Za-z][A-Za-z0-9]*', key) for key in arguments):
        raise ValueError('Invalid parameter name.')
    task_name = task_name or 'RooIndustries_Verify_' + uuid.uuid4().hex
    if not re.fullmatch('[A-Za-z0-9_-]{1,120}', task_name):
        raise ValueError('Invalid private task name.')
    run = receipt['runRoot'] + '\\execution-' + uuid.uuid4().hex
    payload = base64.b64encode(json.dumps(arguments).encode()).decode()
    helpers = 'function Get-HarnessLongPath([string]$Path){[RooIndustriesValidationOwnership.Native]::Long($Path)}\nfunction Get-HarnessPlainPath([string]$Path){[RooIndustriesValidationOwnership.Native]::Plain($Path)}\nfunction Get-HarnessToolPath([string]$Path){[RooIndustriesValidationOwnership.Native]::Tool($Path)}\n'
    functions = harness_tree_helpers()
    helpers += functions[functions.index('function Test-HarnessPath('):functions.index('function Get-HarnessItem(')]
    native = functions[:functions.index('function Get-HarnessLongPath(')] + '. ' + ps_literal(receipt['stagingPath'] + '/tools/validation/LoadTimes/CleanupOwnership.Common.ps1') + ';'
    child = (f". {ps_literal(receipt['stagingPath'] + '/tools/validation/SandboxVm/SandboxVm.Common.ps1')};Join-HardwareRun '{HARDWARE_JOB}';" if HARDWARE else '') + f"{native}{helpers}$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false);$OutputEncoding=[Console]::OutputEncoding;try{{$run={ps_literal(run)};$global:RooIndustriesVerificationInvocationContext=[pscustomobject]@{{protocol='roo-industries-verification-invocation/v1';run=$run;taskName={ps_literal(task_name)};task=([IO.File]::ReadAllText((Get-HarnessLongPath (Join-Path $run 'task.json')))|ConvertFrom-Json);wrapper=([IO.File]::ReadAllText((Get-HarnessLongPath (Join-Path $run 'wrapper.json')))|ConvertFrom-Json)}};$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{payload}'))|ConvertFrom-Json;$a=@{{}};foreach($v in $p.PSObject.Properties){{$a[$v.Name]=$v.Value}};& (Get-HarnessToolPath {ps_literal(receipt['stagingPath'] + '/' + str(relative))}) @a;if(-not$?){{exit 1}};exit 0}}catch{{Write-Output ('FAIL child exception :: '+$_.Exception.Message+' :: '+$_.ScriptStackTrace);exit 1}}"
    child_path = run + '\\child.ps1'
    wrapper = "\n".join([
        "$ErrorActionPreference='Stop'",
        native,
        helpers,
        f"$run={ps_literal(run)}",
        "$self=New-OwnedProcess (Get-Process -Id $PID);[IO.File]::WriteAllText((Get-HarnessLongPath (Join-Path $run 'wrapper.json')),($self.Identity|ConvertTo-Json),[Text.UTF8Encoding]::new($false))",
        "$p=$null;$r=$null;$exit=1;$status='failed'",
        "try{",
        f"$p=Start-Process -FilePath (Get-HarnessToolPath (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\\v1.0\\powershell.exe')) -ArgumentList '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"{child_path}\"' -WindowStyle Hidden -RedirectStandardOutput (Get-HarnessToolPath (Join-Path $run 'child.log')) -RedirectStandardError (Get-HarnessToolPath (Join-Path $run 'child-error.log')) -PassThru",
        "$r=New-OwnedProcess $p;if($r){[IO.File]::WriteAllText((Get-HarnessLongPath (Join-Path $run 'child.json')),($r.Identity|ConvertTo-Json),[Text.UTF8Encoding]::new($false))}",
        f"if(-not$p.WaitForExit({int(minutes * 60000)})){{Stop-OwnedProcess $r;throw 'Child timeout'}}",
        "$p.Refresh();$exit=$p.ExitCode;if($exit -eq 0){$status='completed'}",
        "}catch{[IO.File]::WriteAllText((Get-HarnessLongPath (Join-Path $run 'wrapper-error.log')),($_|Out-String),[Text.UTF8Encoding]::new($false))}finally{",
        "if($r -and -not$p.HasExited){Stop-OwnedProcess $r}",
        "[IO.File]::WriteAllText((Get-HarnessLongPath (Join-Path $run 'done.json.pending')),(@{status=$status;childExit=$exit;childIdentity=$(if($r){$r.Identity}else{$null})}|ConvertTo-Json -Depth 10),[Text.UTF8Encoding]::new($false))",
        "[IO.File]::Move((Get-HarnessLongPath (Join-Path $run 'done.json.pending')),(Get-HarnessLongPath (Join-Path $run 'done.json')))",
        "}",
        "exit $exit",
    ])
    wrapper_path = run + '\\wrapper.ps1'
    args = '--headless "SYSTEM_POWERSHELL" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + wrapper_path + '"'
    setup = REMOTE_GUARDS + f"\n$m=Assert-SourceSnapshot {ps_literal(receipt['stagingPath'])} {ps_literal(receipt['manifestSha256'])};if($m.frameId -cne {ps_literal(receipt['frameId'])} -or $m.sid -cne {ps_literal(receipt['sid'])}){{throw 'Source run receipt scope differs'}};New-ProtectedFrame {ps_literal(run)};"
    for path, text in ((wrapper_path, wrapper), (child_path, child)):
        data = base64.b64encode(text.encode('utf-8-sig')).decode()
        setup += f"$path=Get-HarnessLongPath {ps_literal(path)};$bytes=[Convert]::FromBase64String('{data}');$f=[IO.FileStream]::new($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None);try{{$f.Write($bytes,0,$bytes.Length);$f.Flush($true)}}finally{{$f.Dispose()}};Get-HarnessToolPath {ps_literal(path)}|Out-Null;\n"
    setup += f"\n. {ps_literal(receipt['stagingPath'] + '/tools/validation/LoadTimes/CleanupOwnership.Common.ps1')}\n"
    setup += f"$name={ps_literal(task_name)};$run={ps_literal(run)};$receipt=$null;$completed=$null\n"
    setup += "$user=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value;$system=[Environment]::SystemDirectory\n"
    setup += f"$arguments={ps_literal(args)}.Replace('SYSTEM_POWERSHELL',(Join-Path $system 'WindowsPowerShell\\v1.0\\powershell.exe'))\n"
    setup += "try{\n"
    setup += f"$receipt=Register-OwnedProbeTask $name (Join-Path $system 'conhost.exe') $arguments $run $(if({logon_type} -eq 5){{'S-1-5-18'}}else{{$user}}) {max(1,int(minutes)+2)} {logon_type};[IO.File]::WriteAllText((Get-HarnessLongPath (Join-Path $run 'task.json')),($receipt|ConvertTo-Json -Depth 10),[Text.UTF8Encoding]::new($false));Assert-OwnedTaskUnchanged $receipt\n"
    setup += "[void](Get-OwnedTaskFolder '\\').GetTask($name).Run($null)\n"
    setup += f"$deadline=[DateTime]::UtcNow.AddMinutes({minutes+1});while([DateTime]::UtcNow -lt $deadline -and -not(Test-HarnessPath (Join-Path $run 'done.json'))){{Start-Sleep -Milliseconds 250}}\n"
    setup += "if(Test-HarnessPath (Join-Path $run 'done.json')){$completed=[IO.File]::ReadAllText((Get-HarnessLongPath (Join-Path $run 'done.json')))|ConvertFrom-Json}\n"
    setup += "}finally{if($receipt){$taskError=$null;try{Assert-OwnedTaskUnchanged $receipt}catch{$taskError=$_};foreach($f in 'child.json','wrapper.json'){$p=Join-Path $run $f;if(Test-HarnessPath $p){Stop-OwnedProcessIdentity ([IO.File]::ReadAllText((Get-HarnessLongPath $p))|ConvertFrom-Json)}};if($taskError){throw $taskError};Remove-OwnedTask $receipt}}\n"
    setup += "foreach($f in 'child.log','child-error.log','wrapper-error.log'){$p=Join-Path $run $f;if(Test-HarnessPath $p){[IO.File]::ReadAllLines((Get-HarnessLongPath $p),[Text.Encoding]::UTF8)}}\n"
    setup += "$ok=$completed -and $completed.status -ceq 'completed' -and $completed.childExit -eq 0;@{run=$run;task=$name;completion=$completed;passed=[bool]$ok}|ConvertTo-Json -Depth 15 -Compress\nif(-not$ok){exit 1}"
    return invoke(host, machine, setup, timeout=(minutes + 2) * 60)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', required=True, help='An SSH alias with direct Windows authentication')
    parser.add_argument('--expected-machine', required=True, help='The Windows COMPUTERNAME to verify')
    commands = parser.add_subparsers(dest='action', required=True)
    commands.add_parser('inspect')
    stage = commands.add_parser('upload')
    stage.add_argument('--directory', default='roo-industries-backend-validation')
    stage.add_argument('--parent', required=True, help='Existing admin-protected staging parent')
    stage.add_argument('--include-frontend', action='store_true', help='Include desktop sources for an authorized UI validation run')
    run = commands.add_parser('run')
    run.add_argument('script', type=Path, help='A trusted local PowerShell validation script')
    run.add_argument('--timeout', type=float, default=COMMAND_TIMEOUT)
    frame_stage = commands.add_parser('upload-frame')
    frame_stage.add_argument('--directory', default='roo-industries-backend-validation')
    frame_stage.add_argument('--parent', required=True)
    frame_stage.add_argument('--include-frontend', action='store_true')
    frame_task = commands.add_parser('interactive-frame')
    frame_task.add_argument('--receipt', type=Path, required=True)
    frame_task.add_argument('--script', required=True)
    frame_task.add_argument('--arguments', default='{}')
    frame_task.add_argument('--minutes', type=float, default=45)
    frame_task.add_argument('--task')
    task = commands.add_parser('interactive')
    task.add_argument('--receipt', type=Path, required=True)
    task.add_argument('--script', required=True)
    task.add_argument('--arguments', default='{}')
    task.add_argument('--minutes', type=float, default=45)
    task.add_argument('--task')
    commands.add_parser('vm-start')
    commands.add_parser('vm-stop').add_argument('--name', required=True, type=session_name)
    fetch = commands.add_parser('fetch')
    fetch.add_argument('remote', help='A folder on the PC that holds no link')
    fetch.add_argument('local', type=Path, help='The local folder that receives it')
    args = parser.parse_args()
    if args.host.startswith('-') or any(char.isspace() for char in args.host):
        parser.error('Use an SSH hostname or alias; configure usernames with spaces in SSH config.')
    global HARDWARE
    if args.action in ('run', 'interactive', 'interactive-frame'):
        target = Path(args.script).resolve() if args.action == 'run' else Path(__file__).resolve().parents[2] / args.script.replace('\\', '/')
        relative = target.relative_to(Path(__file__).resolve().parents[2]).as_posix() if target.is_relative_to(Path(__file__).resolve().parents[2]) else ''
        HARDWARE = HARDWARE or (relative and GUARD['hardware_entry'](relative))
        HARDWARE_JOIN['holder'] = args.action == 'run'
    try:
        if args.action == 'vm-start':
            name = 'session-' + uuid.uuid4().hex[:12]
            start_session(args.host, args.expected_machine, name)
            print('Validation VM session ' + name + ' is running. Set ROO_INDUSTRIES_VM_SESSION=' + name + ' for the commands that use it, then run vm-stop --name ' + name + '.')
        elif args.action == 'vm-stop':
            stop_session(args.host, args.expected_machine, args.name)
        elif args.action == 'inspect':
            print(json.dumps(inspect(args.host, args.expected_machine), indent=2))
        elif args.action in ('upload', 'upload-frame'):
            print(json.dumps((upload_frame if args.action == 'upload-frame' else upload)(args.host, args.expected_machine, args.directory, args.include_frontend, args.parent), indent=2))
        elif args.action == 'fetch':
            args.local.mkdir(parents=True, exist_ok=True)
            fetch_folder(args.host, args.expected_machine, args.remote, args.local)
        elif args.action in ('interactive', 'interactive-frame'):
            result = (interactive_frame if args.action == 'interactive-frame' else interactive)(args.host, args.expected_machine, json.loads(args.receipt.read_text()), args.script, json.loads(args.arguments), args.minutes, args.task)
            print(result.stdout, end='')
        else:
            invoke(args.host, args.expected_machine, args.script.read_text(encoding='utf-8-sig'), capture=False, timeout=args.timeout)
    except subprocess.CalledProcessError as error:
        if error.stdout:
            print(error.stdout.strip())
        if error.stderr:
            print(error.stderr.strip())
        raise SystemExit(error.returncode)


if __name__ == '__main__':
    main()
