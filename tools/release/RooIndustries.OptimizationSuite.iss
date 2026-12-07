#ifndef AppVersion
  #error Build the installer with tools\scripts\Build-Release.ps1
#endif
#ifndef GovernorSetupHash
  #error Build the installer with tools\scripts\Build-Release.ps1
#endif
#ifndef GovernorSetupCommonHash
  #error Build the installer with tools\scripts\Build-Release.ps1
#endif
#ifndef ProcessStopHash
  #error Build the installer with tools\scripts\Build-Release.ps1
#endif

#ifndef TaskScheduler
  #define TaskScheduler "{sys}\schtasks.exe"
#endif
#ifdef FixtureMarkerKey
  #define FixtureArgument " -FixtureMarkerKey " + FixtureMarkerKey
#else
  #define FixtureArgument ""
#endif

#define AppName "Performance Vertex Utility"
#define AppExe "RooIndustries.OptimizationSuite.App.exe"
#define TaskFamilies "RooIndustriesOptimizationSuite.ProcessRules.|RooOptimizationSuite.ProcessRules.|RooIndustriesOptimizationSuite.GovernorSetupWatchdog|Performance Vertex Utility Saved Launch Settings |Roo Industries Protected Session |Roo Protected Session |RooIndustries.Timer."

[Setup]
#ifdef SignInstaller
SignTool=roosign
SignedUninstaller=yes
#endif
AppId={{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher=Performance Vertex Utility
AppCopyright=Roo Industries
VersionInfoVersion={#AppNumericVersion}
VersionInfoProductVersion={#AppNumericVersion}
VersionInfoProductTextVersion={#AppVersion}
VersionInfoDescription={#AppName} Setup
DefaultDirName={autopf}\Roo Industries\Optimization Suite
DefaultGroupName=Performance Vertex Utility
DisableProgramGroupPage=yes
UsePreviousGroup=no
DisableDirPage=yes
InfoBeforeFile={#SourceDir}\LICENSE.txt
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
OutputDir={#OutputDir}
OutputBaseFilename={#OutputName}
SetupIconFile={#SourceDir}\assets\brand\roo-industries\favicon.ico
UninstallDisplayIcon={app}\app\{#AppExe}
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
RestartApplications=no

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Shortcuts:"; Flags: unchecked

[Dirs]
Name: "{app}"; BeforeInstall: SetAsideOldProgram

[Files]
Source: "{#SourceDir}\backend\scripts\Invoke-GovernorSetup.ps1"; Flags: dontcopy
Source: "{#SourceDir}\backend\scripts\BrandCompatibility.Common.ps1"; Flags: dontcopy
Source: "{#SourceDir}\backend\native\ProcessOutput\RooIndustriesProcessStop.cs"; Flags: dontcopy
Source: "{#SourceDir}\backend\bin\optimizer\*"; DestDir: "{app}\backend\bin\optimizer"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#SourceDir}\*"; Excludes: "\backend\bin\optimizer\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\app\{#AppExe}"; WorkingDir: "{app}\app"
Name: "{group}\Beta tester guide"; Filename: "{app}\README-BETA.txt"
Name: "{group}\Uninstall {#AppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\app\{#AppExe}"; WorkingDir: "{app}\app"; Tasks: desktopicon

[Run]
Filename: "{sys}\notepad.exe"; Parameters: """{app}\README-BETA.txt"""; Description: "Read the beta tester guide"; Flags: postinstall skipifsilent runasoriginaluser nowait
Filename: "{app}\app\{#AppExe}"; Description: "Open {#AppName}"; Flags: postinstall skipifsilent nowait unchecked runascurrentuser; Check: PayloadReady

[UninstallDelete]
Type: files; Name: "{app}\backend\bin\RooIndustriesProcessGovernor.exe"
Type: dirifempty; Name: "{app}\backend\bin"
Type: dirifempty; Name: "{app}\backend"
Type: dirifempty; Name: "{app}"
Type: dirifempty; Name: "{autopf}\Roo Industries"

[Code]
#include "SetupProcess.iss"

const
  GovernorSetupTimeout = 300000;

type
  TByHandleInfo = record
    Attributes, CreatedLow, CreatedHigh, AccessedLow, AccessedHigh, WrittenLow, WrittenHigh, Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow: DWORD;
  end;
  TMandatoryLabel = record
    Sid, Attributes: DWORD;
  end;
  TLuid = record
    Low, High: DWORD;
  end;
  TPrivilegeChange = record
    Count, Low, High, Attributes: DWORD;
  end;
  THandles = array of THandle;

var
  GovernorSuspended: Boolean;
  GovernorResumed: Boolean;
  SetupFolder: String;
  SavedSettingsCopyClosed: Boolean;
  InstallFolderTrusted: Boolean;
  InstallFolderClean: Boolean;
  PayloadInstalled: Boolean;
  InstallPins: THandles;
  SetAside: TArrayOfString;
  PayloadExtracted: Boolean;
  OldInstallFolder: String;
  MovedFrom: String;

function GetCurrentProcessId: Cardinal; external 'GetCurrentProcessId@kernel32.dll stdcall';
function CreateFile(Name: String; Access, Share, Security, Disposition, Flags, Template: DWORD): Integer; external 'CreateFileW@kernel32.dll stdcall';
function GetFinalPathNameByHandle(Handle: Integer; Buffer: String; Size, Flags: DWORD): DWORD; external 'GetFinalPathNameByHandleW@kernel32.dll stdcall';
function GetFileInformationByHandle(Handle: Integer; var Info: TByHandleInfo): BOOL; external 'GetFileInformationByHandle@kernel32.dll stdcall';
function SetFileInformationByHandle(Handle: Integer; InfoClass: Integer; var Info: DWORD; Size: DWORD): BOOL; external 'SetFileInformationByHandle@kernel32.dll stdcall';
function ReadFile(Handle: Integer; Buffer: AnsiString; Size: DWORD; var Done: DWORD; Overlapped: DWORD): BOOL; external 'ReadFile@kernel32.dll stdcall';
function SaferCreateLevel(Scope, Level, Flags: DWORD; var Handle: THandle; Reserved: DWORD): BOOL; external 'SaferCreateLevel@advapi32.dll stdcall';
function SaferComputeTokenFromLevel(Level, InToken: THandle; var OutToken: THandle; Flags, Reserved: DWORD): BOOL; external 'SaferComputeTokenFromLevel@advapi32.dll stdcall';
function SaferCloseLevel(Level: THandle): BOOL; external 'SaferCloseLevel@advapi32.dll stdcall';
function ImpersonateLoggedOnUser(Token: THandle): BOOL; external 'ImpersonateLoggedOnUser@advapi32.dll stdcall';
function RevertToSelf: BOOL; external 'RevertToSelf@advapi32.dll stdcall';
function ConvertStringSidToSid(Text: String; var Sid: DWORD): BOOL; external 'ConvertStringSidToSidW@advapi32.dll stdcall';
function LocalFree(Memory: DWORD): DWORD; external 'LocalFree@kernel32.dll stdcall';
function SetTokenLabel(Token: THandle; InfoClass: Integer; var Info: TMandatoryLabel; Size: DWORD): BOOL; external 'SetTokenInformation@advapi32.dll stdcall';
function LookupPrivilegeValue(System, Name: String; var Luid: TLuid): BOOL; external 'LookupPrivilegeValueW@advapi32.dll stdcall';
function AdjustTokenPrivileges(Token: THandle; DisableAll: BOOL; var State: TPrivilegeChange; Size, Previous, Needed: DWORD): BOOL; external 'AdjustTokenPrivileges@advapi32.dll stdcall';

function CompareVersionParts(var Left, Right: String): Integer;
var
  LeftPart, RightPart: Integer;
begin
  LeftPart := 0;
  RightPart := 0;
  while (Length(Left) > 0) and (Left[1] >= '0') and (Left[1] <= '9') do
  begin
    LeftPart := LeftPart * 10 + Ord(Left[1]) - Ord('0');
    Delete(Left, 1, 1);
  end;
  while (Length(Right) > 0) and (Right[1] >= '0') and (Right[1] <= '9') do
  begin
    RightPart := RightPart * 10 + Ord(Right[1]) - Ord('0');
    Delete(Right, 1, 1);
  end;
  if (Length(Left) > 0) and (Left[1] = '.') then
    Delete(Left, 1, 1)
  else
    Left := '';
  if (Length(Right) > 0) and (Right[1] = '.') then
    Delete(Right, 1, 1)
  else
    Right := '';
  if LeftPart > RightPart then
    Result := 1
  else if LeftPart < RightPart then
    Result := -1
  else
    Result := 0;
end;

function CompareVersions(Left, Right: String): Integer;
var
  Index: Integer;
begin
  Result := 0;
  for Index := 1 to 3 do
  begin
    Result := CompareVersionParts(Left, Right);
    if Result <> 0 then
      exit;
  end;
end;

procedure LogInstallKind;
var
  Previous: String;
begin
  if not RegQueryStringValue(HKLM, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1', 'DisplayVersion', Previous) then
    Log('Installing {#AppName} {#AppVersion}.')
  else if CompareVersions('{#AppVersion}', Previous) > 0 then
    Log('Upgrading {#AppName} from ' + Previous + ' to {#AppVersion}.')
  else if CompareVersions('{#AppVersion}', Previous) = 0 then
    Log('Reinstalling {#AppName} {#AppVersion}.')
  else
    Log('Installing {#AppName} {#AppVersion} over the newer ' + Previous + '.');
end;

function InitializeSetup(): Boolean;
begin
  ClearCodeLoading;
  LogInstallKind;
  WaitForUpdateApp;
  Result := True;
end;

function InitializeUninstall(): Boolean;
begin
  ClearCodeLoading;
  Result := True;
end;

function CheckInstallFolder(const HostExe, Folder, Option: String; var Problem: String): Boolean;
var
  Code: DWORD;
  Arguments, Report: String;
  Text: AnsiString;
  Passed: Boolean;
begin
  Report := ExpandConstant('{tmp}\install-folder.txt');
  DeleteFile(Report);
  Arguments := '--install-folder "' + Folder + '" "' + Report + '"' + Option;
  Code := 1;
  try
    Passed := RunBounded(HostExe, Arguments, ExpandConstant('{tmp}'), GovernorSetupTimeout, Code) and (Code = 0);
  except
    Log('The install folder check could not start: ' + GetExceptionMessage);
    Passed := False;
  end;
  if not LoadStringFromFile(Report, Text) then
    Text := '';
  Result := Passed and (Copy(Text, 1, 5) = 'pass' + #10);
  if Result then
    Problem := String(Copy(Text, 6, Length(Text)))
  else if (Text = '') or (Copy(Text, 1, 5) = 'pass' + #10) then
    Problem := 'setup could not check it'
  else
    Problem := String(Text);
end;

function HandlePath(Handle: Integer): String;
var
  Size: DWORD;
begin
  SetLength(Result, 32768);
  Size := GetFinalPathNameByHandle(Handle, Result, 32768, 0);
  if (Size = 0) or (Size >= 32768) then
    Result := ''
  else
    SetLength(Result, Size);
end;

function PlainPath(const Path: String): String;
begin
  Result := Path;
  if Copy(Result, 1, 8) = '\\?\UNC\' then
    Result := '\' + Copy(Result, 8, Length(Result))
  else if Copy(Result, 1, 4) = '\\?\' then
    Result := Copy(Result, 5, Length(Result));
end;

function IsPlainEntry(Handle: Integer; const Path: String): Boolean;
var
  Info: TByHandleInfo;
begin
  Result := GetFileInformationByHandle(Handle, Info);
  Result := Result and ((Info.Attributes and $400) = 0) and (CompareText(PlainPath(HandlePath(Handle)), Path) = 0);
end;

function HoldFolder(Path: String; Plain: Boolean; var Pins: THandles; var Problem: String): Boolean;
var
  Handle: Integer;
begin
  Result := True;
  while Result and (ExtractFileDir(Path) <> Path) do
  begin
    Handle := CreateFile(Path, $81, 3, 0, 3, $02200000, 0);
    Result := Handle <> -1;
    if Result then
    begin
      SetArrayLength(Pins, GetArrayLength(Pins) + 1);
      Pins[GetArrayLength(Pins) - 1] := Handle;
      Result := not Plain or IsPlainEntry(Handle, Path);
      if not Result then
        Problem := Path + ' is a link or resolves to another path';
    end
    else
      Problem := 'setup could not hold ' + Path + ' open: ' + SysErrorMessage(DLLGetLastError);
    Path := ExtractFileDir(Path);
  end;
end;

procedure ReleaseFolder(var Pins: THandles);
var
  Index: Integer;
begin
  for Index := 0 to GetArrayLength(Pins) - 1 do
    CloseHandle(Pins[Index]);
  SetArrayLength(Pins, 0);
end;

function PinInstallFolder: Boolean;
var
  Problem: String;
begin
  Result := HoldFolder(ExpandConstant('{app}'), False, InstallPins, Problem);
  if not Result then
    Log('Could not hold the install folder: ' + Problem + '.');
end;

procedure UnpinInstallFolder;
begin
  ReleaseFolder(InstallPins);
end;

function PayloadRoot: String;
begin
  Result := ExpandConstant('{tmp}\') + '{app}';
end;

function ExtractPayloadHost: Boolean;
var
  Started: DWORD;
begin
  Result := PayloadExtracted;
  if Result then exit;
  Started := GetTickCount;
  try
    ExtractTemporaryFiles('{app}\backend\bin\optimizer\*');
    ExtractTemporaryFiles('{app}\backend\profiles\protected-processes.json');
    ExtractTemporaryFiles('{app}\backend\scripts\*');
    Result := True;
    PayloadExtracted := True;
  except
    Log('Setup could not unpack its helper: ' + GetExceptionMessage);
    Result := False;
  end;
  Log('Setup unpacked its helper in ' + IntToStr(GetTickCount - Started) + ' ms.');
end;

procedure LogOldState(const Path: String);
var
  Find: TFindRec;
begin
  if not FindFirst(Path + '\*', Find) then
    exit;
  try
    repeat
      if (Find.Attributes and FILE_ATTRIBUTE_DIRECTORY) = 0 then
        Log('Setup dropped ' + Path + '\' + Find.Name + ' unread, because the install folder was not protected when setup started.')
      else if (Find.Name <> '.') and (Find.Name <> '..') and ((Find.Attributes and $400) = 0) then
        LogOldState(Path + '\' + Find.Name);
    until not FindNext(Find);
  finally
    FindClose(Find);
  end;
end;

function DropOldState(const Root: String): Boolean;
var
  State: String;
begin
  State := Root + '\backend\state';
  Result := not DirExists(State);
  if Result then
    exit;
  LogOldState(State);
  Result := DelTree(State + '\*', False, True, True);
  if not Result then
    Log('Setup could not drop the old records in ' + State + '.');
end;

function ListRootTasks(var Names: TArrayOfString; var Code: Integer): Boolean;
var
  Index: Integer;
  Listing, Name: String;
  Rows: TArrayOfString;
begin
  Listing := ExpandConstant('{tmp}\scheduled-tasks.csv');
  DeleteFile(Listing);
  Result := Exec(ExpandConstant('{sys}\cmd.exe'), '/d /c ""' + ExpandConstant('{#TaskScheduler}') + '" /Query /FO CSV /NH > "' + Listing + '""', '', SW_HIDE, ewWaitUntilTerminated, Code) and (Code = 0);
  if not LoadStringsFromFile(Listing, Rows) then
    Result := False;
  SetArrayLength(Names, 0);
  for Index := 0 to GetArrayLength(Rows) - 1 do
  begin
    Name := Copy(Rows[Index], 3, Pos('","', Rows[Index]) - 3);
    if (Copy(Rows[Index], 1, 2) = '"\') and (Name <> '') and (Pos('\', Name) = 0) then
    begin
      SetArrayLength(Names, GetArrayLength(Names) + 1);
      Names[GetArrayLength(Names) - 1] := Name;
    end;
  end;
end;

procedure DisarmRecovery;
var
  Code, Index: Integer;
  Task: String;
  Names: TArrayOfString;
begin
  Task := ' /TN "\RooIndustriesOptimizationSuite.GovernorSetupWatchdog"';
  if ListRootTasks(Names, Code) then
  begin
    Index := GetArrayLength(Names) - 1;
    while (Index >= 0) and (CompareText(Names[Index], 'RooIndustriesOptimizationSuite.GovernorSetupWatchdog') <> 0) do
      Index := Index - 1;
    if Index < 0 then
      exit;
  end;
  Exec(ExpandConstant('{#TaskScheduler}'), '/End' + Task, '', SW_HIDE, ewWaitUntilTerminated, Code);
  if Exec(ExpandConstant('{#TaskScheduler}'), '/Delete' + Task + ' /F', '', SW_HIDE, ewWaitUntilTerminated, Code) and (Code = 0) then
    Log('Setup removed its Governor recovery task, so nothing turns the old Governor back on.')
  else
    Log('Setup could not remove its Governor recovery task (exit ' + IntToStr(Code) + '). Delete RooIndustriesOptimizationSuite.GovernorSetupWatchdog in Task Scheduler.');
end;

function ProtectInstallFolder: Boolean;
var
  HostExe, Problem: String;
  Clean: Boolean;
begin
  Problem := 'setup could not check it';
  HostExe := PayloadRoot + '\backend\bin\optimizer\Optimizer.Host.exe';
  Result := CheckInstallFolder(HostExe, ExpandConstant('{app}'), ' --protect', Problem);
  Clean := Result and (Problem = '');
  if Result and not Clean then
    Log('Setup protected ' + ExpandConstant('{app}') + ' and runs none of its old files, because ' + Problem + '.');
  Result := Result and PinInstallFolder and CheckInstallFolder(HostExe, ExpandConstant('{app}'), '', Problem) and (Clean or DropOldState(ExpandConstant('{app}')));
  InstallFolderTrusted := Result;
  InstallFolderClean := Result and Clean and (MovedFrom = '');
  if Result or (SetupFolderRefusal <> '') then exit;
  SetupFolderRefusal := 'Setup will not use the install folder ' + ExpandConstant('{app}') + ' because it is not protected (' + Problem + '), so programs without administrator rights could have changed it.';
  Log(SetupFolderRefusal);
end;

function PrepareSetupFolder: Boolean;
var
  Script: String;
begin
  SetupFolder := ExpandConstant('{tmp}\governor');
  if DirExists(SetupFolder) then
    DelTree(SetupFolder, True, True, True);
  Result := ForceDirectories(SetupFolder);
  if not Result then
    exit;
  ExtractTemporaryFile('Invoke-GovernorSetup.ps1');
  Script := SetupFolder + '\Invoke-GovernorSetup.ps1';
  Result := FileCopy(ExpandConstant('{tmp}\Invoke-GovernorSetup.ps1'), Script, False) and (CompareText(GetSHA256OfFile(Script), '{#GovernorSetupHash}') = 0);
  if not Result then
  begin
    Log('The copied Governor setup script did not match the installer.');
    exit;
  end;
  ExtractTemporaryFile('BrandCompatibility.Common.ps1');
  Script := SetupFolder + '\BrandCompatibility.Common.ps1';
  Result := FileCopy(ExpandConstant('{tmp}\BrandCompatibility.Common.ps1'), Script, False) and (CompareText(GetSHA256OfFile(Script), '{#GovernorSetupCommonHash}') = 0);
  if Result then
  begin
    ExtractTemporaryFile('RooIndustriesProcessStop.cs');
    Script := SetupFolder + '\RooIndustriesProcessStop.cs';
    Result := FileCopy(ExpandConstant('{tmp}\RooIndustriesProcessStop.cs'), Script, False) and (CompareText(GetSHA256OfFile(Script), '{#ProcessStopHash}') = 0);
  end;
  if not Result then
    Log('The copied setup folder helper did not match the installer.');
end;

function RunGovernorSetup(const Action, AppRoot, HostRoot: String): Boolean;
var
  Code: DWORD;
  LogPath, HostArgument: String;
  Output: AnsiString;
begin
  LogPath := SetupFolder + '\governor-setup.log';
  HostArgument := '';
  if HostRoot <> '' then
    HostArgument := ' -HostRoot "' + HostRoot + '"';
  if MovedFrom <> '' then
    HostArgument := HostArgument + ' -FromRoot "' + MovedFrom + '"';
  Code := 1;
  try
    Result := RunBounded(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
      '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + SetupFolder + '\Invoke-GovernorSetup.ps1" -Action ' + Action +
      ' -AppRoot "' + AppRoot + '" -StatePath "' + SetupFolder + '\governor-suspended.json" -LogPath "' + LogPath + '" -SetupProcessId ' + IntToStr(GetCurrentProcessId()) + HostArgument + '{#FixtureArgument}',
      SetupFolder, GovernorSetupTimeout, Code) and (Code = 0);
  except
    Log('Governor ' + Action + ' could not start: ' + GetExceptionMessage);
    Result := False;
  end;
  if LoadStringFromFile(LogPath, Output) then Log(String(Output));
  Log('Governor ' + Action + ' finished with exit code ' + IntToStr(Code));
end;

// While saved launch settings are on, a copy of the app runs without a window and holds the app's files.
// Setup ends that copy before it replaces them and starts it again afterwards.
function CloseSavedSettingsCopy(const AppRoot: String): Boolean;
begin
  Result := CloseWindowlessCopy(AppRoot + '\app\{#AppExe}');
  if Result then Log('Closed the app running without a window for saved launch settings.');
end;

function FinalPath(const Path: String): String;
var
  Handle: Integer;
begin
  Result := Path;
  Handle := CreateFile(Path, 0, 7, 0, 3, $02000000, 0);
  if Handle = -1 then exit;
  Result := PlainPath(HandlePath(Handle));
  CloseHandle(Handle);
end;

function DeleteByHandle(Handle: Integer): Boolean;
var
  Flag: DWORD;
begin
  Flag := $11;
  Result := SetFileInformationByHandle(Handle, 21, Flag, 4);
  if not Result then
  begin
    Flag := 1;
    Result := SetFileInformationByHandle(Handle, 4, Flag, 4);
  end;
end;

function RemoveEntry(const Path: String; Top: Boolean): Boolean;
var
  Handle: Integer;
  Info: TByHandleInfo;
  Find: TFindRec;
  Base: String;
begin
  Handle := CreateFile(Path, $10080, 3, 0, 3, $02200000, 0);
  if Handle = -1 then
    Handle := CreateFile(Path, $81, 3, 0, 3, $02200000, 0);
  Result := Handle <> -1;
  if Result then
    Result := GetFileInformationByHandle(Handle, Info);
  if Result and Top and ((Info.Attributes and $400) <> 0) then
  begin
    Log('Kept ' + Path + ', because it is a link.');
    CloseHandle(Handle);
    Result := False;
    exit;
  end;
  if Result then
  begin
    Base := '';
    if ((Info.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0) and ((Info.Attributes and $400) = 0) then
      if Top then
        Base := '\\?\' + Path
      else
        Base := Path;
    if (Base <> '') and FindFirst(Base + '\*', Find) then
      try
        repeat
          if (Find.Name <> '.') and (Find.Name <> '..') then
            RemoveEntry(Base + '\' + Find.Name, False);
        until not FindNext(Find);
      finally
        FindClose(Find);
      end;
    Result := DeleteByHandle(Handle);
  end;
  if not Result then
    Log('Left ' + Path + ' in place: ' + SysErrorMessage(DLLGetLastError));
  if Handle <> -1 then
    CloseHandle(Handle);
end;

function LowerToken(Token: THandle): Boolean;
var
  Lowered: TMandatoryLabel;
  Sid: DWORD;
  Luid: TLuid;
  Change: TPrivilegeChange;
begin
  Result := ConvertStringSidToSid('S-1-16-8192', Sid);
  if not Result then exit;
  Lowered.Sid := Sid;
  Lowered.Attributes := $20;
  Result := SetTokenLabel(Token, 25, Lowered, 8);
  LocalFree(Sid);
  if Result then
    Result := LookupPrivilegeValue('', 'SeChangeNotifyPrivilege', Luid);
  if Result then
  begin
    Change.Count := 1;
    Change.Low := Luid.Low;
    Change.High := Luid.High;
    Change.Attributes := 4;
    Result := AdjustTokenPrivileges(Token, False, Change, 16, 0, 0);
  end;
end;

function DeleteWithoutAdminRights(const Folder: String; Pinned: Boolean): Boolean;
var
  Level, Token: THandle;
  Held: THandles;
  Problem: String;
  Dropped: Boolean;
begin
  Result := False;
  if not HoldFolder(ExtractFileDir(Folder), True, Held, Problem) then
  begin
    ReleaseFolder(Held);
    Log('Kept ' + Folder + ', because ' + Problem + '.');
    exit;
  end;
  if Pinned then
    UnpinInstallFolder;
  Dropped := SaferCreateLevel(2, $20000, 1, Level, 0);
  if Dropped then
  begin
    Dropped := SaferComputeTokenFromLevel(Level, 0, Token, 0, 0);
    SaferCloseLevel(Level);
  end;
  if Dropped then
  begin
    Dropped := LowerToken(Token);
    if Dropped then
      Dropped := ImpersonateLoggedOnUser(Token);
    CloseHandle(Token);
  end;
  try
    if not Dropped then
      Log('Kept ' + Folder + ', because setup could not give up its administrator rights to delete it.')
    else
      Result := RemoveEntry(Folder, True);
    if Result then
      Log('Deleted ' + Folder + ' without administrator rights.');
  finally
    if Dropped then
      RevertToSelf;
    ReleaseFolder(Held);
  end;
end;

function Overlaps(const Left, Right: String): Boolean;
begin
  Result := (Pos(Uppercase(AddBackslash(Left)), Uppercase(AddBackslash(Right))) = 1) or (Pos(Uppercase(AddBackslash(Right)), Uppercase(AddBackslash(Left))) = 1);
end;

procedure ChooseInstallFolder;
var
  Registered, Problem, Target, Physical: String;
begin
  if not RegQueryStringValue(HKLM, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1', 'Inno Setup: App Path', Registered) or (Registered = '') then
    exit;
  Problem := 'setup could not check it';
  SetupInstallFolder := Registered;
  if (ExtractPayloadHost and CheckInstallFolder(PayloadRoot + '\backend\bin\optimizer\Optimizer.Host.exe', Registered, ' --protectable', Problem)) or (SetupFolderRefusal <> '') then
  begin
    if RegQueryStringValue(HKLM, 'Software\RooIndustries\OptimizationSuite', 'MovedFrom', MovedFrom) then
      Log('Setup replaces the tasks that still start programs from ' + MovedFrom + ', where the install was before.');
    exit;
  end;
  Target := ExpandConstant('{#SetupSetting("DefaultDirName")}');
  Physical := FinalPath(Registered);
  if Physical = '' then
    SetupFolderRefusal := 'Setup will not move the install from ' + Registered + ', which is not protected (' + Problem + '), because Windows could not say where that folder is.'
  else if Overlaps(Registered, Target) or Overlaps(Physical, Target) then
    SetupFolderRefusal := 'Setup will not move the install from ' + Registered + ', which is not protected (' + Problem + '), because it overlaps the protected folder ' + Target + '.';
  if SetupFolderRefusal <> '' then
  begin
    Log(SetupFolderRefusal);
    exit;
  end;
  OldInstallFolder := Registered;
  MovedFrom := Registered;
  WizardForm.DirEdit.Text := Target;
  Log('Setup moves the install from ' + Registered + ' to ' + Target + ' and runs nothing from the old folder, because it cannot be protected (' + Problem + ').');
end;

procedure InitializeWizard;
begin
  ChooseInstallFolder;
end;

procedure RegisterExtraCloseApplicationsResources;
begin
  if OldInstallFolder <> '' then
    RegisterExtraCloseApplicationsResource(False, OldInstallFolder + '\app\{#AppExe}');
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Suspended: Boolean;
begin
  Result := '';
  if SetupFolderRefusal <> '' then
  begin
    Result := SetupFolderRefusal + ' No files were changed.';
    exit;
  end;
  SetupInstallFolder := ExpandConstant('{app}');
  if OldInstallFolder <> '' then
    SavedSettingsCopyClosed := CloseSavedSettingsCopy(OldInstallFolder)
  else
    SavedSettingsCopyClosed := CloseSavedSettingsCopy(SetupInstallFolder);
  if not (ExtractPayloadHost and PrepareSetupFolder) then
  begin
    Result := 'Setup could not prepare its governor files safely, so no files were changed. Run setup again.';
    exit;
  end;
  Suspended := RunGovernorSetup('Suspend', SetupInstallFolder, PayloadRoot);
  if not Suspended and (SetupFolderRefusal <> '') then
  begin
    Result := SetupFolderRefusal + ' No files were changed.';
    exit;
  end;
  GovernorSuspended := True;
  if not ProtectInstallFolder then
  begin
    Result := SetupFolderRefusal + ' No files were changed.';
    exit;
  end;
  if not Suspended then
  begin
    InstallFolderTrusted := False;
    InstallFolderClean := False;
    Result := 'Setup could not stop the Governor safely, so no files were changed. Restart Windows and run setup again.';
  end;
end;

function AsidePath(const Name: String): String;
begin
  Result := RemoveBackslash(ExpandConstant('{app}\previous-version\') + Name);
end;

procedure SetAsideItem(const Name: String);
var
  Path: String;
begin
  Path := ExpandConstant('{app}\') + Name;
  if not (FileExists(Path) or DirExists(Path)) then
    exit;
  if ForceDirectories(ExtractFileDir(AsidePath(Name))) and RenameFile(Path, AsidePath(Name)) then
  begin
    SetArrayLength(SetAside, GetArrayLength(SetAside) + 1);
    SetAside[GetArrayLength(SetAside) - 1] := Name;
  end
  else
    Log('Setup could not set ' + Path + ' aside, so it updates it in place and older files in it stay.');
end;

procedure SetAsideOldProgram;
begin
  if DirExists(AsidePath('')) then
    DelTree(AsidePath(''), True, True, True);
  SetAsideItem('app');
  SetAsideItem('backend\bin\optimizer');
  SetAsideItem('backend\bin\RooIndustriesProcessGovernor.exe');
  SetAsideItem('backend\scripts');
  SetAsideItem('backend\catalogs');
  SetAsideItem('backend\native');
end;

procedure PutBackOldProgram;
var
  Index: Integer;
  Path: String;
  Restored: Boolean;
begin
  if GetArrayLength(SetAside) = 0 then
    exit;
  Restored := True;
  for Index := 0 to GetArrayLength(SetAside) - 1 do
  begin
    Path := ExpandConstant('{app}\') + SetAside[Index];
    if DirExists(Path) then
      DelTree(Path, True, True, True)
    else
      DeleteFile(Path);
    if not RenameFile(AsidePath(SetAside[Index]), Path) then
    begin
      Restored := False;
      Log('Setup could not put back ' + Path + '. The installed copy is in ' + AsidePath(SetAside[Index]) + '; run setup again.');
    end;
  end;
  if Restored then
    DelTree(AsidePath(''), True, True, True);
  SetArrayLength(SetAside, 0);
end;

procedure RemoveOldBrandShortcuts;
begin
  DeleteFile(ExpandConstant('{autoprograms}\Roo Industries\Roo Industries Optimization Suite.lnk'));
  DeleteFile(ExpandConstant('{autoprograms}\Roo Industries\Uninstall Roo Industries Optimization Suite.lnk'));
  DeleteFile(ExpandConstant('{autoprograms}\Roo Industries\Beta tester guide.lnk'));
  RemoveDir(ExpandConstant('{autoprograms}\Roo Industries'));
  DeleteFile(ExpandConstant('{autodesktop}\Roo Industries Optimization Suite.lnk'));
end;

function OpenUninstallerFile(const Path: String; var Handle: Integer; var Problem: String): Boolean;
var
  Info: TByHandleInfo;
begin
  Handle := CreateFile(Path, $10081, 1, 0, 3, $00200000, 0);
  Result := Handle <> -1;
  if not Result then
  begin
    Problem := 'setup could not open ' + Path + ': ' + SysErrorMessage(DLLGetLastError);
    exit;
  end;
  Result := GetFileInformationByHandle(Handle, Info);
  if not Result or ((Info.Attributes and $410) <> 0) then
  begin
    Problem := Path + ' is not a regular file';
    Result := False;
  end
  else if Info.Links <> 1 then
  begin
    Problem := Path + ' has more than one link';
    Result := False;
  end;
end;

function DeleteHeld(var Handle: Integer; const Path: String; var Problem: String): Boolean;
begin
  Result := DeleteByHandle(Handle);
  if not Result then
    Problem := 'Windows did not delete ' + Path + ': ' + SysErrorMessage(DLLGetLastError);
  CloseHandle(Handle);
  Handle := -1;
end;

procedure RemoveOldUninstaller(const Folder: String);
var
  Held: THandles;
  Physical, Problem: String;
  Data: AnsiString;
  Logged, Uninstaller: Integer;
  Done: DWORD;
  Passed: Boolean;
begin
  if not FileExists(Folder + '\unins000.dat') then
    exit;
  Physical := FinalPath(Folder);
  Problem := Physical + ' overlaps ' + ExpandConstant('{app}');
  Logged := -1;
  Uninstaller := -1;
  Passed := not Overlaps(Physical, ExpandConstant('{app}')) and HoldFolder(Physical, True, Held, Problem) and OpenUninstallerFile(Physical + '\unins000.dat', Logged, Problem);
  if Passed then
  begin
    SetLength(Data, 448);
    Passed := ReadFile(Logged, Data, 448, Done, 0);
    Passed := Passed and (Pos('{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}', Copy(Data, 1, Done)) > 0);
    if Passed then
      Passed := DeleteHeld(Logged, Physical + '\unins000.dat', Problem)
    else
      Problem := 'its log is not the uninstall log of {#AppName}';
  end;
  if Passed and FileExists(Physical + '\unins000.exe') then
    Passed := OpenUninstallerFile(Physical + '\unins000.exe', Uninstaller, Problem) and DeleteHeld(Uninstaller, Physical + '\unins000.exe', Problem);
  if Logged <> -1 then
    CloseHandle(Logged);
  if Uninstaller <> -1 then
    CloseHandle(Uninstaller);
  ReleaseFolder(Held);
  if Passed then
    Log('Deleted the uninstaller ' + Folder + '\unins000.exe, so it cannot remove the install that moved from there.')
  else
    Log('Kept the uninstaller in ' + Folder + ', because ' + Problem + '.');
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep <> ssPostInstall then
    exit;
  PayloadInstalled := InstallFolderTrusted;
  if GetArrayLength(SetAside) > 0 then
    DelTree(AsidePath(''), True, True, True);
  SetArrayLength(SetAside, 0);
  RemoveOldBrandShortcuts;
  if (OldInstallFolder <> '') and not RegWriteStringValue(HKLM, 'Software\RooIndustries\OptimizationSuite', 'MovedFrom', OldInstallFolder) then
    Log('Setup could not note that the install moved from ' + OldInstallFolder + '.');
  if MovedFrom <> '' then
    RemoveOldUninstaller(MovedFrom);
  if GovernorSuspended and InstallFolderTrusted then
  begin
    GovernorResumed := RunGovernorSetup('Resume', ExpandConstant('{app}'), '');
    if GovernorResumed and (MovedFrom <> '') then
      RegDeleteValue(HKLM, 'Software\RooIndustries\OptimizationSuite', 'MovedFrom');
    if not GovernorResumed and (MovedFrom = '') then
    begin
      GovernorResumed := True;
      Log('The Governor could not be started again. Open the app and press Start governor.');
    end;
    if not GovernorResumed then
    begin
      PayloadInstalled := False;
      Log('Setup did not finish the move, because the Governor could not be set up from ' + ExpandConstant('{app}') + '.');
    end;
  end;
  if PayloadInstalled and (OldInstallFolder <> '') then
    LogOldState(OldInstallFolder + '\backend\state');
  if GovernorResumed and (MovedFrom <> '') then
    DeleteWithoutAdminRights(MovedFrom, False);
end;

procedure DeinitializeSetup();
var
  AppPath: String;
  Code: Integer;
begin
  PutBackOldProgram;
  if GovernorSuspended and not GovernorResumed and InstallFolderTrusted and InstallFolderClean then
    RunGovernorSetup('Resume', ExpandConstant('{app}'), PayloadRoot)
  else if GovernorSuspended and not GovernorResumed then
  begin
    DisarmRecovery;
    if MovedFrom <> '' then
      Log('The Governor stays suspended because ' + MovedFrom + ' is not protected and the move to ' + ExpandConstant('{app}') + ' did not finish, so setup does not start its old files again. Install again, then press Start governor in the app.')
    else
      Log('The Governor stays suspended because ' + ExpandConstant('{app}') + ' did not pass the folder check with nothing changed by others, so setup does not start its old files again. Install again, then press Start governor in the app.');
  end;
  if (SetupFolder <> '') and DirExists(SetupFolder) then
    DelTree(SetupFolder, True, True, True);
  UnpinInstallFolder;
  if SavedSettingsCopyClosed and PayloadInstalled and not (WizardSilent and (ExpandConstant('{param:ROORELAUNCH|0}') = '1')) then
  begin
    AppPath := ExpandConstant('{app}\app\{#AppExe}');
    if FileExists(AppPath) and Exec(AppPath, '--saved-settings', ExpandConstant('{app}\app'), SW_HIDE, ewNoWait, Code) then
      Log('Started the app again without a window for saved launch settings.')
    else
      Log('Could not start the app again for saved launch settings; it starts at the next sign-in or when opened.');
  end;
  if WizardSilent and (ExpandConstant('{param:ROORELAUNCH|0}') = '1') then
  begin
    AppPath := ExpandConstant('{app}\app\{#AppExe}');
    if FileExists(AppPath) and PayloadInstalled then
    begin
      if Exec(AppPath, '', ExpandConstant('{app}\app'), SW_SHOWNORMAL, ewNoWait, Code) then
        Log('Relaunched the app after update setup.')
      else
        Log('Could not relaunch the app after update setup: ' + IntToStr(Code));
    end
    else
    begin
      AppPath := ExpandConstant('{srcexe}');
      Log('The app could not be started from its install folder; opening update setup interactively for recovery.');
      if Exec(AppPath, '', ExtractFileDir(AppPath), SW_SHOWNORMAL, ewNoWait, Code) then
        Log('Opened interactive setup after failed update.')
      else
        Log('Could not open interactive recovery setup: ' + IntToStr(Code));
    end;
  end;
end;

function PayloadReady: Boolean;
begin
  Result := PayloadInstalled;
end;

function IsProductTask(const Name: String): Boolean;
var
  Rest, Family: String;
  Split: Integer;
begin
  Result := False;
  Rest := '{#TaskFamilies}|';
  while (Rest <> '') and not Result do
  begin
    Split := Pos('|', Rest);
    Family := Copy(Rest, 1, Split - 1);
    Rest := Copy(Rest, Split + 1, Length(Rest));
    Result := CompareText(Copy(Name, 1, Length(Family)), Family) = 0;
  end;
end;

procedure AddLeft(var Left: String; const Item: String);
begin
  if Left <> '' then
    Left := Left + ', ';
  Left := Left + Item;
end;

procedure RemoveShortcut(const Path: String; var Left: String);
begin
  if not DeleteFile(Path) and FileExists(Path) then
    AddLeft(Left, 'the shortcut ' + Path);
end;

function RemoveOutsideFolder: String;
var
  Code, Index: Integer;
  Names: TArrayOfString;
begin
  Result := '';
  if not ListRootTasks(Names, Code) then
    AddLeft(Result, 'any scheduled task of the app, because Task Scheduler could not list them (exit ' + IntToStr(Code) + ')');
  for Index := 0 to GetArrayLength(Names) - 1 do
    if IsProductTask(Names[Index]) then
    begin
      Exec(ExpandConstant('{#TaskScheduler}'), '/End /TN "\' + Names[Index] + '"', '', SW_HIDE, ewWaitUntilTerminated, Code);
      if Exec(ExpandConstant('{#TaskScheduler}'), '/Delete /TN "\' + Names[Index] + '" /F', '', SW_HIDE, ewWaitUntilTerminated, Code) and (Code = 0) then
        Log('Removed the scheduled task ' + Names[Index] + '.')
      else
        AddLeft(Result, 'the scheduled task ' + Names[Index] + ' (exit ' + IntToStr(Code) + ')');
    end;
  RemoveShortcut(ExpandConstant('{group}\{#AppName}.lnk'), Result);
  RemoveShortcut(ExpandConstant('{group}\Beta tester guide.lnk'), Result);
  RemoveShortcut(ExpandConstant('{group}\Uninstall {#AppName}.lnk'), Result);
  RemoveShortcut(ExpandConstant('{autodesktop}\{#AppName}.lnk'), Result);
  RemoveDir(ExpandConstant('{group}'));
  if not RegDeleteKeyIncludingSubkeys(HKLM, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1') and RegKeyExists(HKLM, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1') then
    AddLeft(Result, 'the uninstall entry');
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Code: DWORD;
  Folder: String;
  Left: String;
  LogPath: String;
  Outcome: String;
  Output: AnsiString;
  Problem: String;
  Registered: String;
  UninstallData: String;
begin
  if CurUninstallStep = usUninstall then
  begin
    if not RegQueryStringValue(HKLM, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1', 'Inno Setup: App Path', Registered) then
      Registered := '';
    if CompareText(Registered, ExpandConstant('{app}')) <> 0 then
    begin
      Log('Uninstall changed nothing, because it ran from ' + ExpandConstant('{app}') + ' and the registered install folder is ' + Registered + '.');
      Abort;
    end;
    RegDeleteValue(HKLM, 'Software\RooIndustries\OptimizationSuite', 'MovedFrom');
    UninstallData := ChangeFileExt(ExpandConstant('{uninstallexe}'), '.dat');
    SetupInstallFolder := ExpandConstant('{app}');
    Problem := 'setup could not check it';
    if not (PinInstallFolder and CheckInstallFolder(ExpandConstant('{app}\backend\bin\optimizer\Optimizer.Host.exe'), ExpandConstant('{app}'), ' --held "' + UninstallData + '"', Problem)) then
    begin
      Left := RemoveOutsideFolder;
      Problem := 'Uninstall ran nothing from ' + ExpandConstant('{app}') + ' because it is not protected (' + Problem + '), so programs without administrator rights could have changed it. ';
      if Left <> '' then
      begin
        UnpinInstallFolder;
        Log(Problem + 'The folder stays as it is; these could not be removed: ' + Left + '. Everything else of the app outside the folder was removed.');
      end
      else
      begin
        if DeleteWithoutAdminRights(ExpandConstant('{app}'), True) then
          Outcome := 'its files were deleted without administrator rights.'
        else
          Outcome := 'the files listed above were kept.';
        Log(Problem + 'Instead, the scheduled tasks, shortcuts and uninstall entry were removed, and ' + Outcome);
      end;
      Abort;
    end;
    Code := 1;
    try
      RunBounded(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
        '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\backend\scripts\Invoke-ProtectedGameSession.ps1') + '" -Action RemoveAll -ConfirmApply',
        ExpandConstant('{app}'), GovernorSetupTimeout, Code);
    except
      Log('Game session cleanup could not start: ' + GetExceptionMessage);
      Code := 1;
    end;
    Log('Game session cleanup finished with exit code ' + IntToStr(Code));
    if Code <> 0 then
      SuppressibleMsgBox('Some game launch settings could not be put back. Install the app again, choose Recover settings under Games, then uninstall it.', mbError, MB_OK, IDOK);
    Folder := ExpandConstant('{app}\setup');
    ForceDirectories(Folder);
    LogPath := Folder + '\governor-uninstall.log';
    Code := 1;
    try
      RunBounded(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
        '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\backend\scripts\Invoke-GovernorSetup.ps1') + '" -Action Remove -AppRoot "' +
        ExpandConstant('{app}') + '" -LogPath "' + LogPath + '" -UninstallData "' + UninstallData + '"', ExpandConstant('{tmp}'), GovernorSetupTimeout, Code);
    except
      Log('Governor removal could not start: ' + GetExceptionMessage);
      Code := 1;
    end;
    if LoadStringFromFile(LogPath, Output) then Log(String(Output));
    DelTree(Folder, True, True, True);
    UnpinInstallFolder;
    Log('Governor removal finished with exit code ' + IntToStr(Code));
    if (Code <> 0) and (SetupFolderRefusal <> '') then
      SuppressibleMsgBox(SetupFolderRefusal + ' The Governor was not removed; after restoring the setting, run the uninstaller again.', mbError, MB_OK, IDOK)
    else if Code <> 0 then
      SuppressibleMsgBox('The Governor could not be removed completely. Restart Windows, then check Task Scheduler for tasks named RooIndustriesOptimizationSuite.ProcessRules and delete them.', mbError, MB_OK, IDOK);
  end;
end;
