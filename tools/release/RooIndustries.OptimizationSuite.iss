#ifndef AppVersion
  #error Build the installer with tools\scripts\Build-Release.ps1
#endif
#ifndef GovernorSetupHash
  #error Build the installer with tools\scripts\Build-Release.ps1
#endif
#ifndef GovernorSetupCommonHash
  #error Build the installer with tools\scripts\Build-Release.ps1
#endif
#ifndef PublicationHash
  #error Build the installer with tools\scripts\Build-Release.ps1
#endif
#ifndef ProcessStopHash
  #error Build the installer with tools\scripts\Build-Release.ps1
#endif

#define AppName "Performance Vertex Utility"
#define AppExe "RooIndustries.OptimizationSuite.App.exe"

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

[InstallDelete]
Type: filesandordirs; Name: "{app}\app"
Type: filesandordirs; Name: "{app}\backend\bin\optimizer"
Type: files; Name: "{app}\backend\bin\RooIndustriesProcessGovernor.exe"
Type: filesandordirs; Name: "{app}\backend\scripts"
Type: filesandordirs; Name: "{app}\backend\catalogs"
Type: filesandordirs; Name: "{app}\backend\native"
Type: files; Name: "{autoprograms}\Roo Industries\Roo Industries Optimization Suite.lnk"
Type: files; Name: "{autoprograms}\Roo Industries\Uninstall Roo Industries Optimization Suite.lnk"
Type: files; Name: "{autoprograms}\Roo Industries\Beta tester guide.lnk"
Type: dirifempty; Name: "{autoprograms}\Roo Industries"
Type: files; Name: "{autodesktop}\Roo Industries Optimization Suite.lnk"

[Files]
Source: "{#SourceDir}\backend\scripts\Invoke-GovernorSetup.ps1"; Flags: dontcopy
Source: "{#SourceDir}\backend\scripts\BrandCompatibility.Common.ps1"; Flags: dontcopy
Source: "{#SourceDir}\backend\native\Storage\RooIndustriesPublication.cs"; Flags: dontcopy
Source: "{#SourceDir}\backend\native\ProcessOutput\RooIndustriesProcessStop.cs"; Flags: dontcopy
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\app\{#AppExe}"; WorkingDir: "{app}\app"; BeforeInstall: MarkFilesInstalled
Name: "{group}\Beta tester guide"; Filename: "{app}\README-BETA.txt"
Name: "{group}\Uninstall {#AppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\app\{#AppExe}"; WorkingDir: "{app}\app"; Tasks: desktopicon

[Run]
Filename: "{sys}\notepad.exe"; Parameters: """{app}\README-BETA.txt"""; Description: "Read the beta tester guide"; Flags: postinstall skipifsilent runasoriginaluser nowait
Filename: "{app}\app\{#AppExe}"; Description: "Open {#AppName}"; Flags: postinstall skipifsilent nowait unchecked runascurrentuser

[UninstallDelete]
Type: filesandordirs; Name: "{app}\setup"
Type: filesandordirs; Name: "{app}\previous"
Type: files; Name: "{app}\backend\bin\RooIndustriesProcessGovernor.exe"
Type: dirifempty; Name: "{app}\backend\bin"
Type: dirifempty; Name: "{app}\backend"
Type: dirifempty; Name: "{app}"
Type: dirifempty; Name: "{autopf}\Roo Industries"

[Code]
#include "SetupProcess.iss"

const
  GovernorSetupTimeout = 300000;

var
  GovernorSuspended: Boolean;
  GovernorResumed: Boolean;
  SetupFolder: String;
  SavedSettingsCopyClosed: Boolean;
  AppFolderPassed: Boolean;
  AppFolderChecked: Boolean;
  ReplacingFiles: Boolean;
  SetupHold: DWORD;

function GetCurrentProcessId: Cardinal; external 'GetCurrentProcessId@kernel32.dll stdcall';
function RmStartSession(var Session: DWORD; Flags: DWORD; Key: String): DWORD; external 'RmStartSession@rstrtmgr.dll stdcall';
function RmRegisterResources(Session, FileCount: DWORD; Files: TArrayOfString; AppCount, Apps, ServiceCount, Services: DWORD): DWORD; external 'RmRegisterResources@rstrtmgr.dll stdcall';
function RmGetList(Session: DWORD; var Needed, Count: DWORD; Apps: String; var Reasons: DWORD): DWORD; external 'RmGetList@rstrtmgr.dll stdcall';
function RmEndSession(Session: DWORD): DWORD; external 'RmEndSession@rstrtmgr.dll stdcall';
function CreateBoundary(Name: String; Flags: DWORD): DWORD; external 'CreateBoundaryDescriptorW@kernel32.dll stdcall';
function AddBoundarySid(var Boundary: DWORD; Sid: DWORD): BOOL; external 'AddSIDToBoundaryDescriptor@kernel32.dll stdcall';
procedure DeleteBoundary(Boundary: DWORD); external 'DeleteBoundaryDescriptor@kernel32.dll stdcall';
function CreateNamespace(Security, Boundary: DWORD; Prefix: String): DWORD; external 'CreatePrivateNamespaceW@kernel32.dll stdcall';
function SidFromText(Text: String; var Sid: DWORD): BOOL; external 'ConvertStringSidToSidW@advapi32.dll stdcall';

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

function AppFolderRefusal: String;
var
  Problem: String;
begin
  Result := '';
  try
    Problem := AppFolderProblem(ExpandConstant('{app}'));
  except
    Problem := GetExceptionMessage;
  end;
  if Problem = '' then
    exit;
  Result := 'The app folder ' + ExpandConstant('{app}') + ' passes through a link, could not be fully checked, or a standard Windows user owns it or can change it, so it was left unchanged. Remove the link, make Administrators the owner and limit the folder to administrators, then run this again.';
  Log('APP_FOLDER_REFUSED ' + ExpandConstant('{app}'));
  Log(Problem);
  Log(Result);
end;

function InitializeUninstall(): Boolean;
var
  Refusal: String;
begin
  ClearCodeLoading;
  Refusal := AppFolderRefusal;
  if Refusal <> '' then
    MsgBox(Refusal, mbError, MB_OK);
  Result := Refusal = '';
end;

function PrepareSetupFolder: Boolean;
var
  Script: String;
begin
  SetupFolder := ExpandConstant('{app}\setup');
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
    ExtractTemporaryFile('RooIndustriesPublication.cs');
    Script := SetupFolder + '\RooIndustriesPublication.cs';
    Result := FileCopy(ExpandConstant('{tmp}\RooIndustriesPublication.cs'), Script, False) and
      (CompareText(GetSHA256OfFile(Script), '{#PublicationHash}') = 0);
  end;
  if Result then
  begin
    ExtractTemporaryFile('RooIndustriesProcessStop.cs');
    Script := SetupFolder + '\RooIndustriesProcessStop.cs';
    Result := FileCopy(ExpandConstant('{tmp}\RooIndustriesProcessStop.cs'), Script, False) and (CompareText(GetSHA256OfFile(Script), '{#ProcessStopHash}') = 0);
  end;
  if not Result then
    Log('The copied setup folder helper did not match the installer.');
end;

function RunGovernorSetup(const Action: String): Boolean;
var
  Code: DWORD;
  LogPath: String;
  Output: AnsiString;
begin
  LogPath := SetupFolder + '\governor-setup.log';
  Code := 1;
  try
    Result := RunBounded(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
      '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + SetupFolder + '\Invoke-GovernorSetup.ps1" -Action ' + Action +
      ' -AppRoot "' + ExpandConstant('{app}') + '" -StatePath "' + SetupFolder + '\governor-suspended.json" -LogPath "' + LogPath + '" -SetupProcessId ' + IntToStr(GetCurrentProcessId()),
      SetupFolder, ExpandConstant('{app}'), GovernorSetupTimeout, Code) and (Code = 0);
  except
    Log('Governor ' + Action + ' could not start: ' + GetExceptionMessage);
    Result := False;
  end;
  if LoadStringFromFile(LogPath, Output) then Log(UTF8Decode(Output));
  Log('Governor ' + Action + ' finished with exit code ' + IntToStr(Code));
end;

// While saved launch settings are on, a copy of the app runs without a window and holds the app's files.
// Setup ends that copy before it replaces them and starts it again afterwards.
function CloseSavedSettingsCopy(): Boolean;
begin
  Result := CloseWindowlessCopy(ExpandConstant('{app}\app\{#AppExe}'));
  if Result then Log('Closed the app running without a window for saved launch settings.');
end;

function OnlySetup: Boolean;
var
  Boundary, Sid, Problem: DWORD;
begin
  Result := SetupHold <> 0;
  if Result then
    exit;
  if not SidFromText('S-1-5-32-544', Sid) then
    RaiseException('Windows could not read the Administrators group.');
  Boundary := CreateBoundary('RooIndustriesOptimizationSuiteSetup', 0);
  try
    if not AddBoundarySid(Boundary, Sid) then
      RaiseException('Windows could not limit the setup check to administrators.');
    SetupHold := CreateNamespace(0, Boundary, 'RooIndustriesOptimizationSuiteSetup');
    Problem := DLLGetLastError;
  finally
    DeleteBoundary(Boundary);
    EntryFree(Sid);
  end;
  Result := SetupHold <> 0;
  if not Result and (Problem <> 183) then
    RaiseException('Windows could not check for another setup: error ' + IntToStr(Problem) + '.');
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  AppFolderChecked := False;
  AppFolderPassed := False;
  SetupFolder := '';
  SavedSettingsCopyClosed := False;
  GovernorSuspended := False;
  GovernorResumed := False;
  if not OnlySetup then
  begin
    Result := 'Another setup of this app is still open, so nothing was changed. Finish or close it, then try again.';
    exit;
  end;
  AppFolderChecked := True;
  Result := AppFolderRefusal;
  if Result <> '' then
  begin
    if WizardSilent then
      MsgBox(Result, mbError, MB_OK);
    exit;
  end;
  AppFolderPassed := True;
  SavedSettingsCopyClosed := CloseSavedSettingsCopy();
  if not PrepareSetupFolder then
  begin
    Result := 'Setup could not prepare its governor files safely, so no files were changed. Run setup again.';
    exit;
  end;
  if not RunGovernorSetup('Suspend') then
  begin
    if SetupFolderRefusal <> '' then
    begin
      Result := SetupFolderRefusal + ' No files were changed.';
      exit;
    end;
    RunGovernorSetup('Resume');
    Result := 'Setup could not stop the Governor safely, so no files were changed. Restart Windows and run setup again.';
  end
  else
    GovernorSuspended := True;
end;

procedure ListFiles(const Root, Folder: String; const Files: TStringList);
var
  Entry: TFindRec;
begin
  if not FindFirst(Root + Folder + '*', Entry) then
    exit;
  try
    repeat
      if (Entry.Attributes and FILE_ATTRIBUTE_DIRECTORY) = 0 then
        Files.Add(Folder + Entry.Name)
      else if (Entry.Name <> '.') and (Entry.Name <> '..') and
        ((Folder <> '') or ((CompareText(Entry.Name, 'setup') <> 0) and (CompareText(Entry.Name, 'previous') <> 0))) then
        ListFiles(Root, Folder + Entry.Name + '\', Files);
    until not FindNext(Entry);
  finally
    FindClose(Entry);
  end;
end;

function SetupCanClose(const Files: TArrayOfString): Boolean;
var
  Session, Needed, Count, Reasons: DWORD;
  Key, Apps: String;
begin
  Result := False;
  SetLength(Key, 33);
  if RmStartSession(Session, 0, Key) <> 0 then
    exit;
  try
    if RmRegisterResources(Session, GetArrayLength(Files), Files, 0, 0, 0, 0) <> 0 then
      exit;
    Count := 100;
    SetLength(Apps, Count * 334);
    Result := not WizardForm.PreparingNoRadio.Checked and (RmGetList(Session, Needed, Count, Apps, Reasons) = 0) and (Count > 0) and (Reasons = 0);
  finally
    RmEndSession(Session);
  end;
end;

function OpenFiles(const Root: String; const Files: TStringList): TArrayOfString;
var
  Index: Integer;
  Handle: Longint;
begin
  SetArrayLength(Result, 0);
  for Index := 0 to Files.Count - 1 do
  begin
    Handle := CloseOpenFile(Root + Files[Index], $10002, 7, 0, 3, 0, 0);
    if Handle <> -1 then
      CloseHandle(Handle)
    else if DLLGetLastError = 32 then
    begin
      SetArrayLength(Result, GetArrayLength(Result) + 1);
      Result[GetArrayLength(Result) - 1] := Root + Files[Index];
    end;
  end;
end;

function FileInUse(const Root: String; const Files: TStringList): String;
var
  Attempt, Index: Integer;
  Locked, One: TArrayOfString;
begin
  for Attempt := 1 to 20 do
  begin
    Result := '';
    Locked := OpenFiles(Root, Files);
    if (GetArrayLength(Locked) = 0) or SetupCanClose(Locked) then
      exit;
    SetArrayLength(One, 1);
    for Index := 0 to GetArrayLength(Locked) - 1 do
    begin
      One[0] := Locked[Index];
      Result := One[0];
      if not SetupCanClose(One) then
        break;
    end;
    Sleep(250);
  end;
end;

procedure RefuseOpenFiles(const Root: String; const Files: TStringList; const Outcome: String);
var
  Blocked: String;
begin
  repeat
    Blocked := FileInUse(Root, Files);
    if (Blocked <> '') and (SuppressibleMsgBox(Blocked + ' is open in another program, ' + Outcome + '; close that program and press Retry.', mbError, MB_RETRYCANCEL, IDCANCEL) <> IDRETRY) then
      Abort;
  until Blocked = '';
end;

function SameContent(const First, Second: String): Boolean;
begin
  Result := False;
  try
    Result := FileExists(Second) and (CompareText(GetSHA256OfFile(First), GetSHA256OfFile(Second)) = 0);
  except
    Log('Could not compare ' + Second + ': ' + GetExceptionMessage);
  end;
end;

function CopyBack(const Source, Target: String): Boolean;
var
  Attempt: Integer;
begin
  ForceDirectories(ExtractFileDir(Target));
  for Attempt := 1 to 10 do
  begin
    Result := FileCopy(Source, Target, False) or SameContent(Source, Target);
    if Result then
      exit;
    Sleep(250);
  end;
  Log('Could not put back ' + Target);
end;

procedure MarkFilesInstalled;
begin
  DeleteFile(ExpandConstant('{app}\previous\ready'));
end;

function AppIncomplete: Boolean;
begin
  Result := AppFolderPassed and FileExists(ExpandConstant('{app}\previous\ready'));
end;

procedure DropPreviousVersion;
begin
  MarkFilesInstalled;
  DelTree(ExpandConstant('{app}\previous'), True, True, True);
end;

procedure RestorePreviousVersion;
var
  Files: TStringList;
  Index: Integer;
  Complete: Boolean;
begin
  Complete := True;
  SaveStringToFile(ExpandConstant('{app}\previous\ready'), '', False);
  Files := TStringList.Create;
  try
    ListFiles(ExpandConstant('{app}\previous\files\'), '', Files);
    for Index := 0 to Files.Count - 1 do
      if not CopyBack(ExpandConstant('{app}\previous\files\') + Files[Index], ExpandConstant('{app}\') + Files[Index]) then
        Complete := False;
    Log('Put back ' + IntToStr(Files.Count) + ' files of the installed version.');
  finally
    Files.Free;
  end;
  if Complete then
    DropPreviousVersion;
end;

procedure SavePreviousVersion;
var
  Files: TStringList;
  Index: Integer;
  Root, Saved, Outcome: String;
begin
  Root := ExpandConstant('{app}\');
  Outcome := 'so nothing was changed';
  Files := TStringList.Create;
  try
    if FileExists(Root + 'previous\ready') then
    begin
      ListFiles(Root + 'previous\files\', '', Files);
      for Index := Files.Count - 1 downto 0 do
        if SameContent(Root + 'previous\files\' + Files[Index], Root + Files[Index]) then
          Files.Delete(Index);
      RefuseOpenFiles(Root, Files, Outcome);
      if GetArrayLength(OpenFiles(Root, Files)) = 0 then
      begin
        Outcome := 'so nothing new was installed';
        RestorePreviousVersion;
      end;
    end
    else
      DropPreviousVersion;
    Files.Clear;
    ListFiles(Root, '', Files);
    if Files.Count = 0 then
      exit;
    RefuseOpenFiles(Root, Files, Outcome);
    for Index := 0 to Files.Count - 1 do
    begin
      Saved := Root + 'previous\files\' + Files[Index];
      if not (FileExists(Root + 'previous\ready') and FileExists(Saved)) and
        not (ForceDirectories(ExtractFileDir(Saved)) and FileCopy(Root + Files[Index], Saved, False)) then
      begin
        if not FileExists(Root + 'previous\ready') then
          DropPreviousVersion;
        SuppressibleMsgBox('Setup could not keep a copy of ' + Root + Files[Index] + ', ' + Outcome + '; close programs that use it or free some disk space, then run setup again.', mbError, MB_OK, IDOK);
        Abort;
      end;
    end;
    if not SaveStringToFile(Root + 'previous\ready', '', False) then
      RaiseException('Setup could not keep a copy of the installed version, ' + Outcome + '.');
    ReplacingFiles := True;
  finally
    Files.Free;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssInstall then
    SavePreviousVersion;
  if (CurStep = ssPostInstall) and ReplacingFiles then
  begin
    ReplacingFiles := False;
    DropPreviousVersion;
  end;
  if (CurStep = ssPostInstall) and GovernorSuspended then
  begin
    GovernorResumed := True;
    if not RunGovernorSetup('Resume') then
      Log('The Governor could not be started again. Open the app and press Start governor.');
  end;
end;

procedure DeinitializeSetup();
var
  AppPath, Refusal: String;
  Code: Integer;
begin
  if ReplacingFiles then
    RestorePreviousVersion;
  if GovernorSuspended and not GovernorResumed then
    RunGovernorSetup('Resume');
  if (SetupFolder <> '') and DirExists(SetupFolder) then
    DelTree(SetupFolder, True, True, True);
  if AppFolderPassed and SavedSettingsCopyClosed and not AppIncomplete and not (WizardSilent and (ExpandConstant('{param:ROORELAUNCH|0}') = '1')) then
  begin
    AppPath := ExpandConstant('{app}\app\{#AppExe}');
    if FileExists(AppPath) and Exec(AppPath, '--saved-settings', ExpandConstant('{app}\app'), SW_HIDE, ewNoWait, Code) then
      Log('Started the app again without a window for saved launch settings.')
    else
      Log('Could not start the app again for saved launch settings; it starts at the next sign-in or when opened.');
  end;
  if WizardSilent and (ExpandConstant('{param:ROORELAUNCH|0}') = '1') and not AppFolderChecked then
    try
      while not OnlySetup do
      begin
        PumpMessages;
        Sleep(500);
      end;
      Refusal := AppFolderRefusal;
      if Refusal <> '' then
        MsgBox(Refusal, mbError, MB_OK);
      AppFolderPassed := Refusal = '';
    except
      Log('APP_FOLDER_REFUSED ' + GetExceptionMessage);
    end;
  if AppIncomplete then
  begin
    Refusal := 'Setup did not finish, so the app may be incomplete. Run setup again to fix it.';
    Log(Refusal);
    if not WizardSilent then
      MsgBox(Refusal, mbError, MB_OK);
  end;
  if AppFolderPassed and WizardSilent and (ExpandConstant('{param:ROORELAUNCH|0}') = '1') then
  begin
    AppPath := ExpandConstant('{app}\app\{#AppExe}');
    if FileExists(AppPath) and not AppIncomplete then
    begin
      if Exec(AppPath, '', ExpandConstant('{app}\app'), SW_SHOWNORMAL, ewNoWait, Code) then
        Log('Relaunched the app after update setup.')
      else
        Log('Could not relaunch the app after update setup: ' + IntToStr(Code));
    end
    else
    begin
      if not FileExists(AppPath) then
        Log('The app executable is missing; opening update setup interactively for recovery.');
      AppPath := ExpandConstant('{srcexe}');
      if Exec(AppPath, '', ExtractFileDir(AppPath), SW_SHOWNORMAL, ewNoWait, Code) then
        Log('Opened interactive setup after failed update.')
      else
        Log('Could not open interactive recovery setup: ' + IntToStr(Code));
    end;
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Code: DWORD;
  Folder: String;
  LogPath: String;
  Output: AnsiString;
begin
  if CurUninstallStep = usUninstall then
  begin
    Code := 1;
    try
      RunBounded(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
        '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\backend\scripts\Invoke-ProtectedGameSession.ps1') + '" -Action RemoveAll -ConfirmApply',
        ExpandConstant('{app}'), ExpandConstant('{app}'), GovernorSetupTimeout, Code);
    except
      Log('Game session cleanup could not start: ' + GetExceptionMessage);
      Code := 1;
    end;
    Log('Game session cleanup finished with exit code ' + IntToStr(Code));
    if Code <> 0 then
      SuppressibleMsgBox('Some game launch settings could not be put back. Install the app again, choose Stop and restore under Games, then uninstall it.', mbError, MB_OK, IDOK);
    Folder := ExpandConstant('{app}\setup');
    ForceDirectories(Folder);
    LogPath := Folder + '\governor-uninstall.log';
    Code := 1;
    try
      RunBounded(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
        '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\backend\scripts\Invoke-GovernorSetup.ps1') + '" -Action Remove -AppRoot "' +
        ExpandConstant('{app}') + '" -LogPath "' + LogPath + '"', Folder, ExpandConstant('{app}'), GovernorSetupTimeout, Code);
    except
      Log('Governor removal could not start: ' + GetExceptionMessage);
      Code := 1;
    end;
    if LoadStringFromFile(LogPath, Output) then Log(UTF8Decode(Output));
    DelTree(Folder, True, True, True);
    Log('Governor removal finished with exit code ' + IntToStr(Code));
    if (Code <> 0) and (SetupFolderRefusal <> '') then
      SuppressibleMsgBox(SetupFolderRefusal + ' The Governor was not removed; after restoring the setting, run the uninstaller again.', mbError, MB_OK, IDOK)
    else if Code <> 0 then
      SuppressibleMsgBox('The Governor could not be removed completely. Restart Windows, then check Task Scheduler for tasks named RooIndustriesOptimizationSuite.ProcessRules and delete them.', mbError, MB_OK, IDOK);
  end;
end;
