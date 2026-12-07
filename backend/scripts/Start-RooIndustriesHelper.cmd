@echo off
setlocal DisableDelayedExpansion
set RANDOM=
call :clear
call :clear
for %%p in (DOTNET_ COMPlus_ CORECLR_ COR_ COREHOST_) do set %%p>nul 2>&1 & if not errorlevel 1 exit /b 91
set DOTNET_EnableDiagnostics=0
set COMPlus_EnableDiagnostics=0
set DOTNET_EnableDiagnostics_IPC=0
set COMPlus_EnableDiagnostics_IPC=0
set DOTNET_EnableDiagnostics_Debugger=0
set COMPlus_EnableDiagnostics_Debugger=0
set DOTNET_EnableDiagnostics_Profiler=0
set COMPlus_EnableDiagnostics_Profiler=0
set "P1="&set "P2="&set "P3="&set "P4="
for /f "tokens=2-5 delims=?" %%a in ("%~1") do set "P1=%%a"&set "P2=%%b"&set "P3=%%c"&set "P4=%%d"
if not defined P1 exit /b 87
for %%f in ("%P1%") do set "F=%%~ff"
set "D="&set "N="
for %%f in ("%~dp0..\bin\optimizer\Optimizer.Host.exe" "%~dp0..\bin\optimizer\session\RooIndustries.SessionHost.exe" "%~dp0..\..\app\RooIndustries.OptimizationSuite.App.exe") do if /i "%%~ff"=="%F%" set "D=%%~dpf"&set "N=%%~nf"
if defined D if exist "%D%release-files.sha256" goto check
"%SystemRoot%\System32\findstr.exe" /l /x /c:"$script:RooIndustriesRelease=$true" "%~dp0BrandCompatibility.Common.ps1" >nul 2>&1 && if defined D (goto badlist) else (goto badprogram)
if exist "%~dp0..\native\Optimizer.Core\Optimizer.Core.csproj" "%SystemRoot%\System32\findstr.exe" /l /x /c:"$script:RooIndustriesRelease=$false" "%~dp0BrandCompatibility.Common.ps1" >nul 2>&1 && goto start
echo App files are missing or damaged: BrandCompatibility.Common.ps1 does not match the installed app. Install the app again.>&2
exit /b 86
:check
set "L=%D%release-files.sha256"
"%SystemRoot%\System32\find.exe" /c /v "" <"%L%" | "%SystemRoot%\System32\findstr.exe" /x /c:"9" >nul || goto badlist
"%SystemRoot%\System32\find.exe" /c """" <"%L%" | "%SystemRoot%\System32\findstr.exe" /x /c:"0" >nul || goto badlist
set "n=0"&set "H1="&set "H2="&set "H3="&set "H4="&set "H5="&set "H6="&set "H7="&set "H8="&set "H9="
for /f "usebackq tokens=1,2,* delims= " %%a in ("%L%") do (
if not "%%c"=="" goto badlist
if "%%b"=="%N%.exe" set "H1=%%a"
if "%%b"=="%N%.dll" set "H2=%%a"
if "%%b"=="%N%.runtimeconfig.json" set "H3=%%a"
if "%%b"=="%N%.deps.json" set "H4=%%a"
if "%%b"=="Optimizer.Core.dll" set "H5=%%a"
if "%%b"=="hostfxr.dll" set "H6=%%a"
if "%%b"=="hostpolicy.dll" set "H7=%%a"
if "%%b"=="coreclr.dll" set "H8=%%a"
if "%%b"=="System.Private.CoreLib.dll" set "H9=%%a"
set /a n+=1 >nul
)
if not "%n%"=="9" goto badlist
for %%v in (H1 H2 H3 H4 H5 H6 H7 H8 H9) do if not defined %%v goto badlist
call :file "%N%.exe" "%H1%" || exit /b 86
call :file "%N%.dll" "%H2%" || exit /b 86
call :file "%N%.runtimeconfig.json" "%H3%" || exit /b 86
call :file "%N%.deps.json" "%H4%" || exit /b 86
call :file "Optimizer.Core.dll" "%H5%" || exit /b 86
call :file "hostfxr.dll" "%H6%" || exit /b 86
call :file "hostpolicy.dll" "%H7%" || exit /b 86
call :file "coreclr.dll" "%H8%" || exit /b 86
call :file "System.Private.CoreLib.dll" "%H9%" || exit /b 86
goto start
:badlist
echo App files are missing or damaged: release-files.sha256 does not match the installed app. Install the app again.>&2
exit /b 86
:badprogram
for %%f in ("%P1%") do echo App files are missing or damaged: %%~nxf is not part of the installed app. Install the app again.>&2
exit /b 86
:start
if defined P4 ("%P1%" "%P2%" "%P3%" "%P4%") else if defined P3 ("%P1%" "%P2%" "%P3%") else if defined P2 ("%P1%" "%P2%") else ("%P1%")
exit /b
:file
if not exist "%D%%~1" (echo App files are missing or damaged: %~1 is missing. Install the app again.>&2&exit /b 86)
set "S="
for /f "delims=" %%h in ('%SystemRoot%\System32\certutil.exe -hashfile "%D%%~1" SHA256 2^>nul') do if /i "%%h"=="%~2" set "S=1"
if defined S exit /b 0
echo App files are missing or damaged: %~1 does not match the installed app. Install the app again.>&2
exit /b 86
:clear
for %%p in (DOTNET_ COMPlus_ CORECLR_ COR_ COREHOST_) do set %%p>nul 2>&1 & if not errorlevel 1 goto list
exit /b
:list
set "RooIndustriesHelperList=%~dp0RooIndustriesHelperEnvironment-%RANDOM%%RANDOM%.txt"
(for %%p in (DOTNET_ COMPlus_ CORECLR_ COR_ COREHOST_) do set %%p) 2>nul >"%RooIndustriesHelperList%"
(for /f "usebackq delims==" %%v in ("%RooIndustriesHelperList%") do set "%%v=") 2>nul & del "%RooIndustriesHelperList%" >nul 2>&1
exit /b
