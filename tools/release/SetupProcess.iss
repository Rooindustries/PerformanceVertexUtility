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

var
  SetupFolderRefusal: String;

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

function SetupEnvironment(const TempFolder, InstallFolder, Values: String): String;
var
  Profile, Drive, Domain, Account, PublicFolder, Architecture: String;
  Token: THandle;
  Size: DWORD;
begin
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
    EnvironmentEntry('APPDATA', SetupUserFolder(Profile, True, InstallFolder)) +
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
    EnvironmentEntry('LOCALAPPDATA', SetupUserFolder(Profile, False, InstallFolder)) +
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
    EnvironmentEntry('TEMP', TempFolder) +
    EnvironmentEntry('TMP', TempFolder) +
    EnvironmentEntry('USERDOMAIN', Domain) +
    EnvironmentEntry('USERNAME', GetUserNameString) +
    EnvironmentEntry('USERPROFILE', Profile) +
    EnvironmentEntry('windir', ExpandConstant('{win}')) + #0;
end;

function RunProcess(const FileName, Parameters, TempFolder, InstallFolder, Values: String; const TimeoutMilliseconds: DWORD; const StopChildren: Boolean; var ExitCode: DWORD): Boolean; forward;

procedure StopProcessTree(const ProcessId: DWORD; const TempFolder, InstallFolder: String);
var
  Ignored: DWORD;
begin
  RunProcess(ExpandConstant('{sys}\taskkill.exe'), '/PID ' + IntToStr(ProcessId) + ' /T /F', TempFolder, InstallFolder, '', 15000, False, Ignored);
end;

function RunProcess(const FileName, Parameters, TempFolder, InstallFolder, Values: String; const TimeoutMilliseconds: DWORD; const StopChildren: Boolean; var ExitCode: DWORD): Boolean;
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
  if not CreateProcessW(NativeFile, Command, 0, 0, False, CREATE_UNICODE_ENVIRONMENT or CREATE_NO_WINDOW, SetupEnvironment(TempFolder, InstallFolder, Values), NativeSystem, Startup, Process) then
    exit;
  CloseHandle(Process.hThread);
  try
    Started := GetTickCount;
    while WaitForSingleObject(Process.hProcess, 200) = WAIT_TIMEOUT do
    begin
      PumpMessages;
      if GetTickCount - Started > TimeoutMilliseconds then
      begin
        if StopChildren then
          StopProcessTree(Process.dwProcessId, TempFolder, InstallFolder);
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

function RunBounded(const FileName, Parameters, TempFolder, InstallFolder: String; const TimeoutMilliseconds: DWORD; var ExitCode: DWORD): Boolean;
begin
  Result := RunProcess(FileName, Parameters, TempFolder, InstallFolder, '', TimeoutMilliseconds, True, ExitCode);
end;

function CloseEnumProcesses(Ids: String; Size: DWORD; var Needed: DWORD): BOOL; external 'K32EnumProcesses@kernel32.dll stdcall';
function CloseImageName(Process: THandle; Flags: DWORD; Buffer: String; var Size: DWORD): BOOL; external 'QueryFullProcessImageNameW@kernel32.dll stdcall';
function CloseCompareOrdinal(First: String; FirstLength: Integer; Second: String; SecondLength: Integer; IgnoreCase: BOOL): Integer; external 'CompareStringOrdinal@kernel32.dll stdcall';
function CloseOpenFile(Path: String; Access, Share, Security, Disposition, Flags, Template: DWORD): Longint; external 'CreateFileW@kernel32.dll stdcall';
function CloseFileInfo(File: Longint; Kind: Integer; Buffer: Longint; Size: DWORD): BOOL; external 'GetFileInformationByHandleEx@kernel32.dll stdcall';
function CloseFinalPath(File: Longint; Buffer: String; Size, Flags: DWORD): DWORD; external 'GetFinalPathNameByHandleW@kernel32.dll stdcall';
function CloseNextWindow(Parent, After: HWND; ClassName, WindowName: Longint): HWND; external 'FindWindowExW@user32.dll stdcall';
function CloseWindowProcess(Window: HWND; var ProcessId: DWORD): DWORD; external 'GetWindowThreadProcessId@user32.dll stdcall';
function CloseWindowVisible(Window: HWND): Boolean; external 'IsWindowVisible@user32.dll stdcall';
function CloseWindowOwner(Window: HWND; Command: DWORD): HWND; external 'GetWindow@user32.dll stdcall';

function SameOrdinal(const First, Second: String): Boolean;
begin
  Result := CloseCompareOrdinal(First, Length(First), Second, Length(Second), True) = 2;
end;

function FileIdentity(const Path: String; var Identity: String): Boolean;
var
  File, Address, Offset: Longint;
  Info, Name: String;
  Size: DWORD;
begin
  Result := False;
  File := CloseOpenFile(Path, 0, 7, 0, 3, 0, 0);
  if File = -1 then exit;
  try
    SetLength(Info, 16);
    Address := CastStringToInteger(Info);
    Offset := (8 - (Address and 7)) and 7;
    if not CloseFileInfo(File, 18, Address + Offset, 24) then exit;
    Info := Copy(Info, Offset div 2 + 5, 8);
    if Info = StringOfChar(#0, 8) then exit;
    SetLength(Name, 32768);
    Size := CloseFinalPath(File, Name, 32768, 1);
    if (Size = 0) or (Size >= 32768) then exit;
    Name := Copy(Name, 1, Size);
    Size := Pos('\', Copy(Name, 5, Length(Name)));
    if Size > 0 then Name := Copy(Name, 1, Size + 3);
    Identity := Name + #0 + Info;
    Result := True;
  finally
    CloseHandle(File);
  end;
end;

function HasMainWindow(const ProcessId: DWORD): Boolean;
var
  Window: HWND;
  Owner: DWORD;
begin
  Result := False;
  Window := CloseNextWindow(0, 0, 0, 0);
  while Window <> 0 do
  begin
    Owner := 0;
    CloseWindowProcess(Window, Owner);
    if (Owner = ProcessId) and CloseWindowVisible(Window) and (CloseWindowOwner(Window, 4) = 0) then
    begin
      Result := True;
      exit;
    end;
    Window := CloseNextWindow(0, Window, 0, 0);
  end;
end;

function StopWindowlessCopy(const ProcessId: DWORD; const AppPath: String; var AppIdentity: String): Boolean;
var
  Process: THandle;
  Image, Identity: String;
  Size, Started: DWORD;
begin
  Result := False;
  Process := OpenProcess($101001, False, ProcessId);
  if Process = 0 then exit;
  try
    if WaitForSingleObject(Process, 0) = 0 then exit;
    Size := 32768;
    SetLength(Image, Size);
    if not CloseImageName(Process, 0, Image, Size) then exit;
    Image := Copy(Image, 1, Size);
    if not SameOrdinal(ChangeFileExt(ExtractFileName(Image), ''), ChangeFileExt(ExtractFileName(AppPath), '')) then exit;
    if not SameOrdinal(Image, AppPath) then
    begin
      if (AppIdentity = '') and not FileIdentity(AppPath, AppIdentity) then exit;
      if not FileIdentity(Image, Identity) or (Identity <> AppIdentity) then exit;
    end;
    if HasMainWindow(ProcessId) then exit;
    if not TerminateProcess(Process, 1) then
    begin
      Result := WaitForSingleObject(Process, 0) = 0;
      exit;
    end;
    Started := GetTickCount;
    repeat
      Size := WaitForSingleObject(Process, 200);
      PumpMessages;
    until (Size <> WAIT_TIMEOUT) or (GetTickCount - Started > 15000);
    Result := Size = 0;
  finally
    CloseHandle(Process);
  end;
end;

function CloseWindowlessCopy(const AppPath: String): Boolean;
var
  Ids, AppIdentity: String;
  Needed: DWORD;
  Index: Integer;
begin
  Result := False;
  if not FileExists(AppPath) then exit;
  SetLength(Ids, 32768);
  if not CloseEnumProcesses(Ids, 65536, Needed) then
  begin
    Log('The app running for saved launch settings could not be checked: error ' + IntToStr(DLLGetLastError));
    exit;
  end;
  for Index := 0 to Needed div 4 - 1 do
    if StopWindowlessCopy(Ord(Ids[Index * 2 + 1]) + Ord(Ids[Index * 2 + 2]) * 65536, AppPath, AppIdentity) then
      Result := True;
end;

function SetEnvironmentVariable(Name: String; Value: String): Boolean; external 'SetEnvironmentVariableW@kernel32.dll stdcall';
function RemoveEnvironmentVariable(Name: String; Value: Cardinal): Boolean; external 'SetEnvironmentVariableW@kernel32.dll stdcall';
function GetEnvironmentStringsW: Cardinal; external 'GetEnvironmentStringsW@kernel32.dll stdcall';
function FreeEnvironmentStringsW(Block: Cardinal): Boolean; external 'FreeEnvironmentStringsW@kernel32.dll stdcall';
function lstrlenW(Text: Cardinal): Integer; external 'lstrlenW@kernel32.dll stdcall';
function lstrcpynW(Target: String; Text: Cardinal; Count: Integer): Cardinal; external 'lstrcpynW@kernel32.dll stdcall';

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

type
  TFileInformation = record
    Attributes: DWORD;
    CreationLow, CreationHigh, AccessLow, AccessHigh, WriteLow, WriteHigh: DWORD;
    VolumeSerial: DWORD;
    SizeHigh, SizeLow: DWORD;
    Links: DWORD;
    IndexHigh, IndexLow: DWORD;
  end;
  TAclSize = record
    AceCount, BytesInUse, BytesFree: DWORD;
  end;
  TAceStart = record
    Header, Mask: DWORD;
  end;

function OpenEntry(Name: String; Access, Share, Security, Disposition, Flags, Template: DWORD): DWORD; external 'CreateFileW@kernel32.dll stdcall';
function ReadEntry(Handle: DWORD; var Information: TFileInformation): BOOL; external 'GetFileInformationByHandle@kernel32.dll stdcall';
function CloseEntry(Handle: DWORD): BOOL; external 'CloseHandle@kernel32.dll stdcall';
function EntryDriveType(Root: String): DWORD; external 'GetDriveTypeW@kernel32.dll stdcall';
function EntrySecurity(Handle, Kind, Wanted: DWORD; var Owner, Group, Dacl, Sacl, Descriptor: DWORD): DWORD; external 'GetSecurityInfo@advapi32.dll stdcall';
function EntryAclSize(Acl: DWORD; var Size: TAclSize; Length, Kind: DWORD): BOOL; external 'GetAclInformation@advapi32.dll stdcall';
function EntryAce(Acl, Index: DWORD; var Ace: DWORD): BOOL; external 'GetAce@advapi32.dll stdcall';
procedure EntryAceStart(var Target: TAceStart; Source, Size: DWORD); external 'RtlMoveMemory@kernel32.dll stdcall';
function EntrySidText(Sid: DWORD; var Text: DWORD): BOOL; external 'ConvertSidToStringSidW@advapi32.dll stdcall';
function EntryFree(Memory: DWORD): DWORD; external 'LocalFree@kernel32.dll stdcall';
function FindEntryFirst(Pattern: String; Data: String): DWORD; external 'FindFirstFileW@kernel32.dll stdcall';
function FindEntryNext(Handle: DWORD; Data: String): BOOL; external 'FindNextFileW@kernel32.dll stdcall';
function FindEntryClose(Handle: DWORD): BOOL; external 'FindClose@kernel32.dll stdcall';

#ifndef ListNextEntry
  #define ListNextEntry "FindEntryNext"
#endif

function EntrySid(const Sid: DWORD): String;
var
  Text: DWORD;
  Size: Integer;
begin
  Result := '';
  if Sid = 0 then
    exit;
  if not EntrySidText(Sid, Text) then
    exit;
  try
    Size := lstrlenW(Text);
    SetLength(Result, Size + 1);
    lstrcpynW(Result, Text, Size + 1);
    SetLength(Result, Size);
  finally
    EntryFree(Text);
  end;
end;

function TrustedSid(const Sid: String): Boolean;
begin
  Result := (Sid = 'S-1-5-18') or (Sid = 'S-1-5-32-544') or (Sid = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464');
end;

function EntryProblem(const Prefix, Path: String; const Rights: DWORD; const PassedOn: Boolean; var Found: Boolean; var Information: TFileInformation): String;
var
  Handle, Owner, Group, Dacl, Sacl, Descriptor, Ace: DWORD;
  Size: TAclSize;
  Start: TAceStart;
  Index: DWORD;
  Sid: String;
begin
  Found := False;
  Result := Path + ' could not be checked';
  Handle := OpenEntry(Prefix + Path, $20080, 7, 0, 3, $02200000, 0);
  if Handle = $FFFFFFFF then
  begin
    if (DLLGetLastError = 2) or (DLLGetLastError = 3) then
      Result := '';
    exit;
  end;
  Found := True;
  try
    if not ReadEntry(Handle, Information) then
      exit;
    if (Information.Attributes and $400) <> 0 then
    begin
      Result := Path + ' is a link';
      exit;
    end;
    if ((Information.Attributes and $10) = 0) and (Information.Links <> 1) then
    begin
      Result := Path + ' has another hard link';
      exit;
    end;
    Descriptor := 0;
    if EntrySecurity(Handle, 1, 5, Owner, Group, Dacl, Sacl, Descriptor) <> 0 then
      exit;
    try
      Sid := EntrySid(Owner);
      if not TrustedSid(Sid) then
      begin
        Result := Path + ' is owned by ' + Sid;
        exit;
      end;
      if Dacl = 0 then
      begin
        Result := Path + ' has no permission list';
        exit;
      end;
      if not EntryAclSize(Dacl, Size, 12, 2) then
      begin
        Result := Path + ' has no permission list';
        exit;
      end;
      Index := 0;
      while Index < Size.AceCount do
      begin
        if not EntryAce(Dacl, Index, Ace) then
          exit;
        Index := Index + 1;
        EntryAceStart(Start, Ace, 8);
        if (((Start.Header and $FF) <> 0) and ((Start.Header and $FF) <> 9)) or ((Start.Mask and Rights) = 0) then
          continue;
        Sid := EntrySid(Ace + 8);
        if TrustedSid(Sid) or (((Start.Header and $800) <> 0) and (not PassedOn or (Sid = 'S-1-3-0'))) then
          continue;
        Result := Sid + ' can change ' + Path;
        exit;
      end;
      Result := '';
    finally
      EntryFree(Descriptor);
    end;
  finally
    CloseEntry(Handle);
  end;
end;

function EntriesProblem(const Top: String): String;
var
  Information: TFileInformation;
  Exists: Boolean;
  Handle: DWORD;
  Pending: TArrayOfString;
  Count: Integer;
  Data, Folder, Name, Path: String;
begin
  Result := '';
  SetLength(Data, 296);
  SetArrayLength(Pending, 1);
  Pending[0] := Top;
  Count := 1;
  while Count > 0 do
  begin
    Count := Count - 1;
    Folder := Pending[Count];
    Result := Folder + ' could not be listed';
    Handle := FindEntryFirst('\\?\' + AddBackslash(Folder) + '*', Data);
    if Handle = $FFFFFFFF then
      exit;
    try
      repeat
        Name := Copy(Data, 23, 260);
        if Pos(#0, Name) < 2 then
        begin
          Result := Folder + ' could not be listed';
          exit;
        end;
        Name := Copy(Name, 1, Pos(#0, Name) - 1);
        Result := '';
        if (Name <> '.') and (Name <> '..') then
        begin
          Path := AddBackslash(Folder) + Name;
          Result := EntryProblem('\\?\', Path, $500D0156, True, Exists, Information);
          if (Result = '') and not Exists then
            Result := Path + ' could not be checked';
          if Result <> '' then
            exit;
          if (Information.Attributes and $10) <> 0 then
          begin
            if Count = GetArrayLength(Pending) then
              SetArrayLength(Pending, Count * 2);
            Pending[Count] := Path;
            Count := Count + 1;
          end;
        end;
        if not {#ListNextEntry}(Handle, Data) then
        begin
          if DLLGetLastError <> 18 then
          begin
            Result := Folder + ' could not be listed';
            exit;
          end;
          break;
        end;
      until False;
    finally
      FindEntryClose(Handle);
    end;
  end;
end;

function AppFolderProblem(const Folder: String): String;
var
  Path, Parent, Top: String;
  Information: TFileInformation;
  Found: Boolean;
  Rights: DWORD;
begin
  if (Copy(Folder, 2, 2) <> ':\') or (EntryDriveType(Copy(Folder, 1, 3)) <> 3) then
  begin
    Result := Folder + ' is not on a local fixed drive';
    exit;
  end;
  Path := RemoveBackslashUnlessRoot(Folder);
  Top := '';
  Rights := $500D0156;
  repeat
    Result := EntryProblem('', Path, Rights, Top = '', Found, Information);
    if Result <> '' then
      exit;
    if not Found and (Top <> '') then
    begin
      Result := Path + ' could not be checked';
      exit;
    end;
    if Found and (Top = '') then
    begin
      Top := Path;
      Rights := $100D0040;
    end;
    Parent := ExtractFileDir(Path);
    if Parent = Path then
      break;
    Path := Parent;
  until False;
  if Top = '' then
    Result := Folder + ' could not be found on its drive'
  else if Top = RemoveBackslashUnlessRoot(Folder) then
    Result := EntriesProblem(Top);
end;
