const
  CREATE_UNICODE_ENVIRONMENT = $00000400;
  CREATE_NO_WINDOW = $08000000;
  STARTF_USESHOWWINDOW = $00000001;
  WAIT_TIMEOUT = 258;
  TimedOutExitCode = 258;

type
  TStartupInfo = record
    cb: DWORD;
    lpReserved: DWORD;
    lpDesktop: DWORD;
    lpTitle: DWORD;
    dwX: DWORD;
    dwY: DWORD;
    dwXSize: DWORD;
    dwYSize: DWORD;
    dwXCountChars: DWORD;
    dwYCountChars: DWORD;
    dwFillAttribute: DWORD;
    dwFlags: DWORD;
    wShowWindow: Word;
    cbReserved2: Word;
    lpReserved2: DWORD;
    hStdInput: THandle;
    hStdOutput: THandle;
    hStdError: THandle;
  end;
  TSecurityAttributes = record
    nLength: DWORD;
    lpSecurityDescriptor: Cardinal;
    bInheritHandle: DWORD;
  end;
  TProcessInformation = record
    hProcess: THandle;
    hThread: THandle;
    dwProcessId: DWORD;
    dwThreadId: DWORD;
  end;
  TWindowMessage = record
    hwnd: HWND;
    message: DWORD;
    wParam: Longint;
    lParam: Longint;
    time: DWORD;
    x: Longint;
    y: Longint;
  end;

function GetCurrentProcess: THandle; external 'GetCurrentProcess@kernel32.dll stdcall';
function OpenProcessToken(Process: THandle; Access: DWORD; var Token: THandle): BOOL; external 'OpenProcessToken@advapi32.dll stdcall';
function GetUserProfileDirectory(Token: THandle; Buffer: String; var Size: DWORD): BOOL; external 'GetUserProfileDirectoryW@userenv.dll stdcall';
function GetUserNameEx(Format: DWORD; Buffer: String; var Size: DWORD): Byte; external 'GetUserNameExW@secur32.dll stdcall';
function GetActiveProcessorCount(Group: Word): DWORD; external 'GetActiveProcessorCount@kernel32.dll stdcall';

function CreateProcessW(ApplicationName: String; CommandLine: String; ProcessAttributes: DWORD; ThreadAttributes: DWORD; InheritHandles: BOOL; CreationFlags: DWORD; Environment: String; CurrentDirectory: String; var StartupInfo: TStartupInfo; var ProcessInformation: TProcessInformation): BOOL; external 'CreateProcessW@kernel32.dll stdcall';
function WaitForSingleObject(Handle: THandle; Milliseconds: DWORD): DWORD; external 'WaitForSingleObject@kernel32.dll stdcall';
function GetExitCodeProcess(Handle: THandle; var ExitCode: DWORD): BOOL; external 'GetExitCodeProcess@kernel32.dll stdcall';
function TerminateProcess(Handle: THandle; ExitCode: DWORD): BOOL; external 'TerminateProcess@kernel32.dll stdcall';
function CloseHandle(Handle: THandle): BOOL; external 'CloseHandle@kernel32.dll stdcall';
function OpenProcess(Access: DWORD; InheritHandle: BOOL; ProcessId: DWORD): THandle; external 'OpenProcess@kernel32.dll stdcall';
function GetTickCount: DWORD; external 'GetTickCount@kernel32.dll stdcall';
function PeekMessage(var Message: TWindowMessage; Window: HWND; FilterMin: DWORD; FilterMax: DWORD; Remove: DWORD): BOOL; external 'PeekMessageW@user32.dll stdcall';
function TranslateMessage(var Message: TWindowMessage): BOOL; external 'TranslateMessage@user32.dll stdcall';
function DispatchMessage(var Message: TWindowMessage): Longint; external 'DispatchMessageW@user32.dll stdcall';

procedure PumpMessages;
var
  Message: TWindowMessage;
begin
  while PeekMessage(Message, 0, 0, 0, 1) do
  begin
    TranslateMessage(Message);
    DispatchMessage(Message);
  end;
end;

procedure WaitForUpdateApp;
var
  ProcessId, WaitResult: DWORD;
  Process: THandle;
begin
  ProcessId := StrToIntDef(ExpandConstant('{param:ROOWAITPID|0}'), 0);
  if ProcessId = 0 then exit;
  Process := OpenProcess($100000, False, ProcessId);
  if Process = 0 then
  begin
    Log('Update app PID ' + IntToStr(ProcessId) + ' is already gone or cannot be opened.');
    exit;
  end;
  try
    WaitResult := WaitForSingleObject(Process, 60000);
    Log('Wait for update app PID ' + IntToStr(ProcessId) + ' returned ' + IntToStr(WaitResult) + '. Continuing setup.');
  finally
    CloseHandle(Process);
  end;
end;

function EnvironmentEntry(const Name, Value: String): String;
begin
  Result := Name + '=' + Value + #0;
end;

function MachineEnvironment(const Name, Default: String): String;
begin
  if not RegQueryStringValue(HKLM64, 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment', Name, Result) then
    Result := Default;
end;

function FolderAttributes(Path: String): DWORD; external 'GetFileAttributesW@kernel32.dll stdcall';
function FolderDriveType(Path: String): DWORD; external 'GetDriveTypeW@kernel32.dll stdcall';
function FolderFullPath(Path: String; Size: DWORD; Buffer: String; Part: DWORD): DWORD; external 'GetFullPathNameW@kernel32.dll stdcall';
function FolderLongPath(Path: String; Buffer: String; Size: DWORD): DWORD; external 'GetLongPathNameW@kernel32.dll stdcall';
function CreateDirectoryW(Path: String; var Attributes: TSecurityAttributes): BOOL; external 'CreateDirectoryW@kernel32.dll stdcall';
function MoveFileEx(Existing, New: String; Flags: DWORD): Boolean; external 'MoveFileExW@kernel32.dll stdcall';

var
  SetupFolderRefusal: String;
  TempRefusal: String;

procedure RefuseSetupUserFolder;
begin
  SetupFolderRefusal := 'The app needs this Windows user''s AppData folder on a local fixed drive, in an existing folder that is not a link and is outside Windows and the app''s install folder. Restore the AppData folder setting, then run setup again.';
  Log(SetupFolderRefusal);
  RaiseException(SetupFolderRefusal);
end;

function SetupUserFolder(const Profile: String; const Roaming: Boolean; const InstallFolder: String): String;
var
  Raw, Name, Key, Full, Ancestor, Blocked: String;
  Index, Size: Integer;
  Attributes: DWORD;
  Parts: TArrayOfString;
begin
  Key := 'Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders';
  Name := 'Local AppData';
  if Roaming then Name := 'AppData';
  if RegValueExists(HKCU, Key, Name) then
  begin
    if not RegQueryStringValue(HKCU, Key, Name, Raw) then RefuseSetupUserFolder;
  end
  else
  begin
    Raw := Profile + '\AppData\Local';
    if Roaming then Raw := Profile + '\AppData\Roaming';
  end;
  Result := '';
  Index := 1;
  while Index <= Length(Raw) do
  begin
    if CompareText(Copy(Raw, Index, 13), '%USERPROFILE%') = 0 then
    begin
      Result := Result + Profile;
      Index := Index + 13;
    end
    else
    begin
      Result := Result + Copy(Raw, Index, 1);
      Index := Index + 1;
    end;
  end;
  Index := Pos('%', Result);
  if (Result = '') or ((Index > 0) and (Pos('%', Copy(Result, Index + 1, Length(Result))) > 0)) or (Pos('/', Result) > 0) then RefuseSetupUserFolder;
  for Index := 1 to Length(Result) do
    if (Ord(Result[Index]) < 32) or (Pos(Result[Index], '<>"|?*') > 0) then RefuseSetupUserFolder;
  while (Length(Result) > 3) and (Copy(Result, Length(Result), 1) = '\') do Delete(Result, Length(Result), 1);
  if Roaming and (Copy(Result, 1, 2) = '\\') then
  begin
    Raw := Copy(Result, 3, Length(Result));
    if (Pos('\', Raw) < 2) or (Pos('\', Raw) = Length(Raw)) or (Pos(':', Raw) > 0) or (Pos('\\', Raw) > 0) or (Pos('\.\', '\' + Raw + '\') > 0) or (Pos('\..\', '\' + Raw + '\') > 0) then RefuseSetupUserFolder;
    exit;
  end;
  if (Length(Result) < 4) or (Pos(Uppercase(Copy(Result, 1, 1)), 'ABCDEFGHIJKLMNOPQRSTUVWXYZ') = 0) or (Copy(Result, 2, 2) <> ':\') or (Pos(':', Copy(Result, 3, Length(Result))) > 0) then RefuseSetupUserFolder;
  SetLength(Full, 32768);
  Size := FolderFullPath(Result, 32768, Full, 0);
  if (Size = 0) or (Size >= 32768) then RefuseSetupUserFolder;
  SetLength(Full, Size);
  if CompareText(Full, Result) <> 0 then RefuseSetupUserFolder;
  if not Roaming then
  begin
    if (FolderDriveType(ExtractFileDrive(Result) + '\') <> 3) or not DirExists(Result) then RefuseSetupUserFolder;
    SetLength(Full, 32768);
    Size := FolderLongPath(Result, Full, 32768);
    if (Size = 0) or (Size >= 32768) then RefuseSetupUserFolder;
    SetLength(Full, Size);
    Result := Full;
    Ancestor := Result;
    while Length(Ancestor) > 3 do
    begin
      Attributes := FolderAttributes(Ancestor);
      if (Attributes = $FFFFFFFF) or ((Attributes and $400) <> 0) then RefuseSetupUserFolder;
      Ancestor := RemoveBackslashUnlessRoot(ExtractFileDir(Ancestor));
    end;
    Parts := [ExpandConstant('{win}'), ExpandConstant('{commonpf64}'), ExpandConstant('{commonpf32}'), InstallFolder];
    for Index := 0 to GetArrayLength(Parts) - 1 do
    begin
      Blocked := RemoveBackslashUnlessRoot(Parts[Index]);
      SetLength(Full, 32768);
      Size := FolderLongPath(Blocked, Full, 32768);
      if (Size > 0) and (Size < 32768) then begin SetLength(Full, Size); Blocked := Full; end;
      if (CompareText(Result, Blocked) = 0) or (CompareText(Copy(Result, 1, Length(Blocked) + 1), Blocked + '\') = 0) then RefuseSetupUserFolder;
    end;
  end;
end;

function HelperTemp: String; forward;

function SetupEnvironment(const TempFolder, Values: String): String;
var
  Profile, Drive, Domain, Account, PublicFolder, Architecture, Temp: String;
  Token: THandle;
  Size: DWORD;
begin
  Temp := HelperTemp;
  Token := 0;
  if not OpenProcessToken(GetCurrentProcess, 8, Token) then
    RaiseException('Windows could not read the setup user token.');
  try
    Size := 32768;
    SetLength(Profile, Size);
    if not GetUserProfileDirectory(Token, Profile, Size) then
      RaiseException('Windows could not read the setup user profile.');
    SetLength(Profile, Pos(#0, Profile) - 1);
  finally
    CloseHandle(Token);
  end;
  Drive := ExtractFileDrive(Profile);
  Domain := GetComputerNameString;
  Size := 32768;
  SetLength(Account, Size);
  if GetUserNameEx(2, Account, Size) <> 0 then
  begin
    SetLength(Account, Size);
    if Pos('\', Account) > 0 then Domain := Copy(Account, 1, Pos('\', Account) - 1);
  end;
  if not RegQueryStringValue(HKLM64, 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList', 'Public', PublicFolder) then
    RaiseException('Windows could not read the public profile folder.');
  StringChangeEx(PublicFolder, '%SystemDrive%', ExtractFileDrive(ExpandConstant('{win}')), True);
  Architecture := 'AMD64';
  if ProcessorArchitecture = paArm64 then Architecture := 'ARM64';
  if ProcessorArchitecture = paX86 then Architecture := 'x86';
  Result :=
    EnvironmentEntry('ALLUSERSPROFILE', ExpandConstant('{commonappdata}')) +
    EnvironmentEntry('APPDATA', SetupUserFolder(Profile, True, ExtractFileDir(RemoveBackslashUnlessRoot(TempFolder)))) +
    EnvironmentEntry('CommonProgramFiles', ExpandConstant('{commoncf64}')) +
    EnvironmentEntry('CommonProgramFiles(x86)', ExpandConstant('{commoncf32}')) +
    EnvironmentEntry('CommonProgramW6432', ExpandConstant('{commoncf64}')) +
    EnvironmentEntry('COMPlus_EnableDiagnostics', '0') +
    EnvironmentEntry('COMPlus_EnableDiagnostics_Debugger', '0') +
    EnvironmentEntry('COMPlus_EnableDiagnostics_IPC', '0') +
    EnvironmentEntry('COMPlus_EnableDiagnostics_Profiler', '0') +
    EnvironmentEntry('COMPUTERNAME', GetComputerNameString) +
    EnvironmentEntry('ComSpec', ExpandConstant('{sys}\cmd.exe')) +
    EnvironmentEntry('DOTNET_EnableDiagnostics', '0') +
    EnvironmentEntry('DOTNET_EnableDiagnostics_Debugger', '0') +
    EnvironmentEntry('DOTNET_EnableDiagnostics_IPC', '0') +
    EnvironmentEntry('DOTNET_EnableDiagnostics_Profiler', '0') +
    EnvironmentEntry('DriverData', ExpandConstant('{sys}\Drivers\DriverData')) +
    EnvironmentEntry('HOMEDRIVE', Drive) +
    EnvironmentEntry('HOMEPATH', Copy(Profile, Length(Drive) + 1, Length(Profile))) +
    EnvironmentEntry('LOCALAPPDATA', SetupUserFolder(Profile, False, ExtractFileDir(RemoveBackslashUnlessRoot(TempFolder)))) +
    EnvironmentEntry('NUMBER_OF_PROCESSORS', MachineEnvironment('NUMBER_OF_PROCESSORS', IntToStr(GetActiveProcessorCount($FFFF)))) +
    EnvironmentEntry('OS', MachineEnvironment('OS', 'Windows_NT')) +
    EnvironmentEntry('PATH', ExpandConstant('{sys};{win};{sys}\Wbem;{sys}\WindowsPowerShell\v1.0')) +
    EnvironmentEntry('PATHEXT', '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC') +
    EnvironmentEntry('PROCESSOR_ARCHITECTURE', Architecture) +
    EnvironmentEntry('PROCESSOR_IDENTIFIER', MachineEnvironment('PROCESSOR_IDENTIFIER', '')) +
    EnvironmentEntry('PROCESSOR_LEVEL', MachineEnvironment('PROCESSOR_LEVEL', '')) +
    EnvironmentEntry('PROCESSOR_REVISION', MachineEnvironment('PROCESSOR_REVISION', '')) +
    EnvironmentEntry('ProgramData', ExpandConstant('{commonappdata}')) +
    EnvironmentEntry('ProgramFiles', ExpandConstant('{commonpf64}')) +
    EnvironmentEntry('ProgramFiles(x86)', ExpandConstant('{commonpf32}')) +
    EnvironmentEntry('ProgramW6432', ExpandConstant('{commonpf64}')) +
    EnvironmentEntry('PSModulePath', ExpandConstant('{commonpf64}\WindowsPowerShell\Modules;{sys}\WindowsPowerShell\v1.0\Modules')) +
    EnvironmentEntry('PUBLIC', PublicFolder) +
    Values +
    EnvironmentEntry('SystemDrive', ExtractFileDrive(ExpandConstant('{win}'))) +
    EnvironmentEntry('SystemRoot', ExpandConstant('{win}')) +
    EnvironmentEntry('TEMP', Temp) +
    EnvironmentEntry('TMP', Temp) +
    EnvironmentEntry('USERDOMAIN', Domain) +
    EnvironmentEntry('USERNAME', GetUserNameString) +
    EnvironmentEntry('USERPROFILE', Profile) +
    EnvironmentEntry('windir', ExpandConstant('{win}')) + #0;
end;

function RunProcess(const FileName, Parameters, TempFolder, Values: String; const TimeoutMilliseconds: DWORD; const StopChildren: Boolean; var ExitCode: DWORD): Boolean; forward;

procedure StopProcessTree(const ProcessId: DWORD; const TempFolder: String);
var
  Ignored: DWORD;
begin
  RunProcess(ExpandConstant('{sys}\taskkill.exe'), '/PID ' + IntToStr(ProcessId) + ' /T /F', TempFolder, '', 15000, False, Ignored);
end;

function RunProcess(const FileName, Parameters, TempFolder, Values: String; const TimeoutMilliseconds: DWORD; const StopChildren: Boolean; var ExitCode: DWORD): Boolean;
var
  Startup: TStartupInfo;
  Process: TProcessInformation;
  Command, NativeFile, NativeSystem: String;
  Started: DWORD;
begin
  Result := False;
  ExitCode := 1;
  NativeFile := FileName;
  NativeSystem := ExpandConstant('{sys}');
  if IsWin64 then
  begin
    if CompareText(Copy(FileName, 1, Length(NativeSystem) + 1), NativeSystem + '\') = 0 then
      NativeFile := ExpandConstant('{sysnative}') + Copy(FileName, Length(NativeSystem) + 1, Length(FileName));
  end;
  Command := '"' + NativeFile + '" ' + Parameters;
  Startup.cb := 68;
  Startup.lpReserved := 0;
  Startup.lpDesktop := 0;
  Startup.lpTitle := 0;
  Startup.dwX := 0;
  Startup.dwY := 0;
  Startup.dwXSize := 0;
  Startup.dwYSize := 0;
  Startup.dwXCountChars := 0;
  Startup.dwYCountChars := 0;
  Startup.dwFillAttribute := 0;
  Startup.dwFlags := STARTF_USESHOWWINDOW;
  Startup.wShowWindow := SW_HIDE;
  Startup.cbReserved2 := 0;
  Startup.lpReserved2 := 0;
  Startup.hStdInput := 0;
  Startup.hStdOutput := 0;
  Startup.hStdError := 0;
  Process.hProcess := 0;
  Process.hThread := 0;
  Process.dwProcessId := 0;
  Process.dwThreadId := 0;
  if not CreateProcessW(NativeFile, Command, 0, 0, False, CREATE_UNICODE_ENVIRONMENT or CREATE_NO_WINDOW, SetupEnvironment(TempFolder, Values), NativeSystem, Startup, Process) then
  begin
    Log(ExtractFileName(FileName) + ' could not start: ' + SysErrorMessage(DLLGetLastError));
    exit;
  end;
  CloseHandle(Process.hThread);
  try
    Started := GetTickCount;
    while WaitForSingleObject(Process.hProcess, 200) = WAIT_TIMEOUT do
    begin
      PumpMessages;
      if GetTickCount - Started > TimeoutMilliseconds then
      begin
        if StopChildren then
          StopProcessTree(Process.dwProcessId, TempFolder);
        TerminateProcess(Process.hProcess, TimedOutExitCode);
        WaitForSingleObject(Process.hProcess, 5000);
        ExitCode := TimedOutExitCode;
        Log('Stopped ' + ExtractFileName(FileName) + ' after ' + IntToStr(TimeoutMilliseconds div 1000) + ' seconds.');
        exit;
      end;
    end;
    Result := GetExitCodeProcess(Process.hProcess, ExitCode);
  finally
    CloseHandle(Process.hProcess);
  end;
end;

function RunBounded(const FileName, Parameters, TempFolder: String; const TimeoutMilliseconds: DWORD; var ExitCode: DWORD): Boolean;
begin
  Result := RunProcess(FileName, Parameters, TempFolder, '', TimeoutMilliseconds, True, ExitCode);
end;

function RunBoundedWith(const FileName, Parameters, TempFolder, Values: String; const TimeoutMilliseconds: DWORD; var ExitCode: DWORD): Boolean;
begin
  Result := RunProcess(FileName, Parameters, TempFolder, Values, TimeoutMilliseconds, True, ExitCode);
end;

function lstrlenW(Text: Cardinal): Integer; external 'lstrlenW@kernel32.dll stdcall';
function lstrcpynW(Target: String; Text: Cardinal; Count: Integer): Cardinal; external 'lstrcpynW@kernel32.dll stdcall';
function GetNamedSecurityInfo(Path: String; ObjectType, Information: DWORD; var Owner: Cardinal; Group: Cardinal; var Dacl: Cardinal; Sacl: Cardinal; var Descriptor: Cardinal): DWORD; external 'GetNamedSecurityInfoW@advapi32.dll stdcall';
function SetNamedSecurityInfo(Path: String; ObjectType, Information: DWORD; Owner, Group, Dacl, Sacl: Cardinal): DWORD; external 'SetNamedSecurityInfoW@advapi32.dll stdcall';
function ConvertStringSecurityDescriptor(Text: String; Revision: DWORD; var Descriptor: Cardinal; Size: Cardinal): BOOL; external 'ConvertStringSecurityDescriptorToSecurityDescriptorW@advapi32.dll stdcall';
function GetSecurityDescriptorOwner(Descriptor: Cardinal; var Owner: Cardinal; var Defaulted: BOOL): BOOL; external 'GetSecurityDescriptorOwner@advapi32.dll stdcall';
function GetSecurityDescriptorDacl(Descriptor: Cardinal; var Present: BOOL; var Dacl: Cardinal; var Defaulted: BOOL): BOOL; external 'GetSecurityDescriptorDacl@advapi32.dll stdcall';
function GetAce(Acl: Cardinal; Index: DWORD; var Ace: Cardinal): BOOL; external 'GetAce@advapi32.dll stdcall';
function ConvertSidToStringSid(Sid: Cardinal; var Text: Cardinal): BOOL; external 'ConvertSidToStringSidW@advapi32.dll stdcall';
function ConvertSecurityDescriptorToString(Descriptor: Cardinal; Revision, Information: DWORD; var Text: Cardinal; Size: Cardinal): BOOL; external 'ConvertSecurityDescriptorToStringSecurityDescriptorW@advapi32.dll stdcall';
function LocalFree(Memory: Cardinal): Cardinal; external 'LocalFree@kernel32.dll stdcall';
procedure ReadDword(var Value: DWORD; Source: Cardinal; Size: Cardinal); external 'RtlMoveMemory@kernel32.dll stdcall';

var
  ScriptRefusal: String;

const
  HelperDescriptor = 'O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)';

function LocalText(const Text: Cardinal): String;
var
  Size: Integer;
begin
  Size := lstrlenW(Text);
  SetLength(Result, Size + 1);
  lstrcpynW(Result, Text, Size + 1);
  SetLength(Result, Size);
  LocalFree(Text);
end;

function SidText(const Sid: Cardinal): String;
var
  Text: Cardinal;
begin
  Result := '';
  if ConvertSidToStringSid(Sid, Text) then
    Result := LocalText(Text);
end;

function TrustedSid(const Sid: String): Boolean;
begin
  Result := (Sid = 'S-1-5-18') or (Sid = 'S-1-5-32-544') or (Sid = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464');
end;

function TrustedEntry(const Path: String; const Above, Root: Boolean): Boolean;
var
  Owner, Dacl, Descriptor, Ace: Cardinal;
  Count, Header, Mask, Kind: DWORD;
  Index: Integer;
  Sid: String;
  InheritOnly: Boolean;
begin
  Result := False;
  if (FolderAttributes(Path) = $FFFFFFFF) or ((FolderAttributes(Path) and $400) <> 0) then
    exit;
  if GetNamedSecurityInfo(Path, 1, 5, Owner, 0, Dacl, 0, Descriptor) <> 0 then
    exit;
  try
    if (Dacl = 0) or not TrustedSid(SidText(Owner)) then
      exit;
    ReadDword(Count, Dacl + 4, 4);
    for Index := 0 to Integer(Count and $FFFF) - 1 do
    begin
      if not GetAce(Dacl, Index, Ace) then
        exit;
      ReadDword(Header, Ace, 4);
      ReadDword(Mask, Ace + 4, 4);
      Kind := Header and $FF;
      InheritOnly := (Header and $800) <> 0;
      Sid := '';
      if (Kind = 0) or (Kind = 9) then
        Sid := SidText(Ace + 8);
      if not ((Kind = 1) or (Kind = 6) or (Kind = 10) or (Kind = 12) or TrustedSid(Sid)) then
      begin
        if Above and not InheritOnly and ((Mask and $100D0040) <> 0) then
          exit;
        if not Above and not (InheritOnly and (Sid = 'S-1-3-0')) and ((Mask and $500D0156) <> 0) then
          exit;
      end;
    end;
    Result := True;
  finally
    LocalFree(Descriptor);
  end;
end;

procedure RefuseScriptFolder(const Path: String);
begin
  ScriptRefusal := 'Standard users can change ' + Path + ', so setup did not run its helper from there.';
  Log(ScriptRefusal);
end;

function TrustedChain(Path: String): Boolean;
var
  Parent: String;
  Above, Root: Boolean;
begin
  Above := False;
  repeat
    Parent := ExtractFileDir(Path);
    Root := Length(Parent) >= Length(Path);
    Result := TrustedEntry(Path, Above or Root, Root);
    if not Result then
      RefuseScriptFolder(Path);
    if not Result or Root then
      exit;
    Path := Parent;
    Above := True;
  until False;
end;

function TrustedFolder(const Folder: String): Boolean;
var
  Find: TFindRec;
begin
  Result := TrustedChain(Folder);
  if Result and FindFirst(Folder + '\*', Find) then
  try
    repeat
      if (Find.Name <> '.') and (Find.Name <> '..') and not TrustedEntry(Folder + '\' + Find.Name, False, False) then
      begin
        RefuseScriptFolder(Folder + '\' + Find.Name);
        Result := False;
      end;
    until not Result or not FindNext(Find);
  finally
    FindClose(Find);
  end;
end;

function ProtectFolder(const Folder: String): Boolean;
var
  Descriptor, Owner, Dacl: Cardinal;
  Present, Defaulted: BOOL;
begin
  Result := False;
  if not ForceDirectories(ExtractFileDir(Folder)) or not TrustedChain(ExtractFileDir(Folder)) or not ForceDirectories(Folder) then
    exit;
  if (FolderAttributes(Folder) and $400) <> 0 then
  begin
    RefuseScriptFolder(Folder);
    exit;
  end;
  if not ConvertStringSecurityDescriptor(HelperDescriptor, 1, Descriptor, 0) then
    exit;
  try
    if GetSecurityDescriptorOwner(Descriptor, Owner, Defaulted) and GetSecurityDescriptorDacl(Descriptor, Present, Dacl, Defaulted) then
      Result := SetNamedSecurityInfo(Folder, 1, $80000005, Owner, 0, Dacl, 0) = 0;
  finally
    LocalFree(Descriptor);
  end;
  Result := Result and TrustedFolder(Folder);
end;

function HelperTemp: String;
var
  Attributes: TSecurityAttributes;
  Descriptor: Cardinal;
begin
  Result := ExpandConstant('{commonappdata}\RooIndustriesOptimizationSuite\temp');
  if ConvertStringSecurityDescriptor(HelperDescriptor, 1, Descriptor, 0) then
  try
    Attributes.nLength := 12;
    Attributes.lpSecurityDescriptor := Descriptor;
    Attributes.bInheritHandle := 0;
    CreateDirectoryW(ExtractFileDir(Result), Attributes);
    CreateDirectoryW(Result, Attributes);
  finally
    LocalFree(Descriptor);
  end;
  if not TrustedFolder(Result) then
  begin
    TempRefusal := 'Another account created or can change ' + Result + ', so setup did not use it for its helpers'' temporary files. Delete that folder, then try again.';
    Log(TempRefusal);
    RaiseException(TempRefusal);
  end;
end;

function MadeBySetup(const Folder: String): Boolean;
var
  Owner, Dacl, Descriptor, Text: Cardinal;
  Sddl: String;
begin
  Result := False;
  if (FolderAttributes(Folder) = $FFFFFFFF) or ((FolderAttributes(Folder) and $400) <> 0) or (GetNamedSecurityInfo(Folder, 1, 5, Owner, 0, Dacl, 0, Descriptor) <> 0) then
    exit;
  try
    if ConvertSecurityDescriptorToString(Descriptor, 1, 5, Text, 0) then
    begin
      Sddl := LocalText(Text);
      StringChangeEx(Sddl, 'D:PAI(', 'D:P(', True);
      Result := Sddl = HelperDescriptor;
    end;
  finally
    LocalFree(Descriptor);
  end;
end;

procedure RemoveHelperTemp;
var
  Folder: String;
begin
  Folder := ExpandConstant('{commonappdata}\RooIndustriesOptimizationSuite\temp');
  if MadeBySetup(Folder) then
    RemoveDir(Folder);
  if MadeBySetup(ExtractFileDir(Folder)) then
    RemoveDir(ExtractFileDir(Folder));
end;

procedure RemoveSetupFolder(const Folder: String);
var
  Code: DWORD;
begin
  try
    if not RunBounded(ExpandConstant('{sys}\schtasks.exe'), '/Query /TN "\RooIndustriesOptimizationSuite.GovernorSetupWatchdog"', Folder, 15000, Code) then
      Log('Kept ' + Folder + ' because the governor setup watchdog check did not finish.')
    else if Code = 0 then
      Log('Kept ' + Folder + ' because setup recovery still runs the governor setup script from there.')
    else
      DelTree(Folder, True, True, True);
  except
    Log('Kept ' + Folder + ' because the governor setup watchdog check did not run: ' + GetExceptionMessage);
  end;
end;

function CopyVerified(const Folder, Name, Hash: String): Boolean;
var
  Target, Staged: String;
begin
  Target := Folder + '\' + Name;
  Result := FileExists(Target) and (CompareText(GetSHA256OfFile(Target), Hash) = 0);
  if Result then
    exit;
  ExtractTemporaryFile(Name);
  Staged := Target + '.new';
  DeleteFile(Staged);
  Result := FileCopy(ExpandConstant('{tmp}\') + Name, Staged, False) and (CompareText(GetSHA256OfFile(Staged), Hash) = 0) and
    MoveFileEx(Staged, Target, 1) and (CompareText(GetSHA256OfFile(Target), Hash) = 0);
  if not Result then
  begin
    DeleteFile(Staged);
    Log('The copied ' + Name + ' did not match the installer, so setup kept the one already in ' + Folder + '.');
  end;
end;

function RunPowerShellFile(const Script, Arguments, TempFolder, Values: String; const TimeoutMilliseconds: DWORD; var ExitCode: DWORD): Boolean;
begin
  if not TrustedFolder(ExtractFileDir(Script)) then
    RaiseException(ScriptRefusal);
  Result := RunProcess(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
    '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + Script + '" ' + Arguments, TempFolder, Values, TimeoutMilliseconds, True, ExitCode);
end;

function CloseWindowlessCopy(const AppPath, SetupScript: String): Boolean;
var
  Code: DWORD;
begin
  Result := False;
  if not FileExists(AppPath) then exit;
  Code := 0;
  try
    RunPowerShellFile(SetupScript, '-Action CloseSavedSettings -AppRoot "' + ExtractFileDir(ExtractFileDir(AppPath)) + '"', ExtractFileDir(SetupScript),
      EnvironmentEntry('ROO_INDUSTRIES_SETUP_APP', AppPath) + EnvironmentEntry('ROO_INDUSTRIES_SETUP_STOP', ExtractFileDir(SetupScript) + '\RooIndustriesProcessStop.cs'),
      60000, Code);
  except
    Log('The app running for saved launch settings could not be checked: ' + GetExceptionMessage);
  end;
  Result := Code = 4097;
end;

function SetEnvironmentVariable(Name: String; Value: String): Boolean; external 'SetEnvironmentVariableW@kernel32.dll stdcall';
function RemoveEnvironmentVariable(Name: String; Value: Cardinal): Boolean; external 'SetEnvironmentVariableW@kernel32.dll stdcall';
function GetEnvironmentStringsW: Cardinal; external 'GetEnvironmentStringsW@kernel32.dll stdcall';
function FreeEnvironmentStringsW(Block: Cardinal): Boolean; external 'FreeEnvironmentStringsW@kernel32.dll stdcall';

function HasClearedPrefix(const Name: String): Boolean;
var
  Prefixes: TArrayOfString;
  Index: Integer;
begin
  Prefixes := ['DOTNET_', 'COMPlus_', 'CORECLR_', 'COR_', 'COREHOST_'];
  Result := False;
  for Index := 0 to GetArrayLength(Prefixes) - 1 do
    if CompareText(Copy(Name, 1, Length(Prefixes[Index])), Prefixes[Index]) = 0 then
      Result := True;
end;

function PrefixedNames: TArrayOfString;
var
  Block, Cursor: Cardinal;
  Size, Split, Count: Integer;
  Entry, Name: String;
begin
  SetArrayLength(Result, 0);
  Block := GetEnvironmentStringsW;
  if Block = 0 then
    exit;
  try
    Cursor := Block;
    Size := lstrlenW(Cursor);
    while Size > 0 do
    begin
      SetLength(Entry, Size + 1);
      lstrcpynW(Entry, Cursor, Size + 1);
      SetLength(Entry, Size);
      Split := Pos('=', Copy(Entry, 2, Size)) + 1;
      if Split > 1 then
      begin
        Name := Copy(Entry, 1, Split - 1);
        if HasClearedPrefix(Name) then
        begin
          Count := GetArrayLength(Result);
          SetArrayLength(Result, Count + 1);
          Result[Count] := Name;
        end;
      end;
      Cursor := Cursor + Cardinal((Size + 1) * 2);
      Size := lstrlenW(Cursor);
    end;
  finally
    FreeEnvironmentStringsW(Block);
  end;
end;

procedure ClearCodeLoading;
var
  Names: TArrayOfString;
  Index: Integer;
begin
  Names := PrefixedNames;
  for Index := 0 to GetArrayLength(Names) - 1 do
    RemoveEnvironmentVariable(Names[Index], 0);
  Names := ['DOTNET_EnableDiagnostics', 'COMPlus_EnableDiagnostics', 'DOTNET_EnableDiagnostics_IPC', 'COMPlus_EnableDiagnostics_IPC',
    'DOTNET_EnableDiagnostics_Debugger', 'COMPlus_EnableDiagnostics_Debugger', 'DOTNET_EnableDiagnostics_Profiler', 'COMPlus_EnableDiagnostics_Profiler'];
  for Index := 0 to GetArrayLength(Names) - 1 do
    SetEnvironmentVariable(Names[Index], '0');
  SetEnvironmentVariable('PSModulePath', ExpandConstant('{commonpf64}\WindowsPowerShell\Modules;{sys}\WindowsPowerShell\v1.0\Modules'));
end;
