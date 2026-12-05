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
Source: "{#SourceDir}\backend\native\ProcessOutput\RooIndustriesProcessStop.cs"; Flags: dontcopy
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\app\{#AppExe}"; WorkingDir: "{app}\app"
Name: "{group}\Beta tester guide"; Filename: "{app}\README-BETA.txt"
Name: "{group}\Uninstall {#AppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\app\{#AppExe}"; WorkingDir: "{app}\app"; Tasks: desktopicon

[Run]
Filename: "{sys}\notepad.exe"; Parameters: """{app}\README-BETA.txt"""; Description: "Read the beta tester guide"; Flags: postinstall skipifsilent runasoriginaluser nowait
Filename: "{app}\app\{#AppExe}"; Description: "Open {#AppName}"; Flags: postinstall skipifsilent nowait unchecked runascurrentuser

[UninstallDelete]
Type: filesandordirs; Name: "{app}\setup"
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
  InstallFolderTrusted: Boolean;

function GetCurrentProcessId: Cardinal; external 'GetCurrentProcessId@kernel32.dll stdcall';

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

function ProtectInstallFolder: Boolean;
var
  Code: DWORD;
  Report: String;
  Problem: AnsiString;
begin
  Report := ExpandConstant('{tmp}\install-folder.txt');
  Code := 1;
  try
    ExtractTemporaryFile('BrandCompatibility.Common.ps1');
    Result := RunBoundedWith(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
      '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "$ErrorActionPreference=''Stop'';' +
      'try{. $env:ROO_INDUSTRIES_SETUP_COMMON;$p=Get-RooIndustriesInstallFolderProblem $env:ROO_INDUSTRIES_SETUP_ROOT -Protect}catch{$p=$_.Exception.Message};' +
      '[IO.File]::WriteAllText($env:ROO_INDUSTRIES_SETUP_REPORT,$p);exit [int][bool]$p"',
      ExpandConstant('{tmp}'),
      EnvironmentEntry('ROO_INDUSTRIES_SETUP_COMMON', ExpandConstant('{tmp}\BrandCompatibility.Common.ps1')) + EnvironmentEntry('ROO_INDUSTRIES_SETUP_ROOT', ExpandConstant('{app}')) + EnvironmentEntry('ROO_INDUSTRIES_SETUP_REPORT', Report),
      GovernorSetupTimeout, Code) and (Code = 0);
  except
    Log('The install folder check could not start: ' + GetExceptionMessage);
    Result := False;
  end;
  InstallFolderTrusted := Result;
  if Result or (SetupFolderRefusal <> '') then exit;
  if not LoadStringFromFile(Report, Problem) or (Problem = '') then Problem := 'setup could not check it';
  SetupFolderRefusal := 'Setup will not use the install folder ' + ExpandConstant('{app}') + ' because it is not protected (' + String(Problem) + '), so programs without administrator rights could have changed it.';
  Log(SetupFolderRefusal);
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
function CloseSavedSettingsCopy(): Boolean;
begin
  Result := CloseWindowlessCopy(ExpandConstant('{app}\app\{#AppExe}'));
  if Result then Log('Closed the app running without a window for saved launch settings.');
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  Result := '';
  SetupInstallFolder := ExpandConstant('{app}');
  if not ProtectInstallFolder then
  begin
    Result := SetupFolderRefusal + ' No files were changed.';
    exit;
  end;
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

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if (CurStep = ssPostInstall) and GovernorSuspended then
  begin
    GovernorResumed := True;
    if not RunGovernorSetup('Resume') then
      Log('The Governor could not be started again. Open the app and press Start governor.');
  end;
end;

procedure DeinitializeSetup();
var
  AppPath: String;
  Code: Integer;
begin
  if GovernorSuspended and not GovernorResumed then
    RunGovernorSetup('Resume');
  if (SetupFolder <> '') and DirExists(SetupFolder) then
    DelTree(SetupFolder, True, True, True);
  if SavedSettingsCopyClosed and InstallFolderTrusted and not (WizardSilent and (ExpandConstant('{param:ROORELAUNCH|0}') = '1')) then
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
    if FileExists(AppPath) and InstallFolderTrusted then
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

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Code: DWORD;
  Folder: String;
  LogPath: String;
  Output: AnsiString;
begin
  if CurUninstallStep = usUninstall then
  begin
    SetupInstallFolder := ExpandConstant('{app}');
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
        ExpandConstant('{app}') + '" -LogPath "' + LogPath + '"', Folder, GovernorSetupTimeout, Code);
    except
      Log('Governor removal could not start: ' + GetExceptionMessage);
      Code := 1;
    end;
    if LoadStringFromFile(LogPath, Output) then Log(String(Output));
    DelTree(Folder, True, True, True);
    Log('Governor removal finished with exit code ' + IntToStr(Code));
    if (Code <> 0) and (SetupFolderRefusal <> '') then
      SuppressibleMsgBox(SetupFolderRefusal + ' The Governor was not removed; after restoring the setting, run the uninstaller again.', mbError, MB_OK, IDOK)
    else if Code <> 0 then
      SuppressibleMsgBox('The Governor could not be removed completely. Restart Windows, then check Task Scheduler for tasks named RooIndustriesOptimizationSuite.ProcessRules and delete them.', mbError, MB_OK, IDOK);
  end;
end;
