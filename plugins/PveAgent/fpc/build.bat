@echo off
rem PveAgent.dll - Free Pascal build (no Delphi). FPC 3.2.2: C:\FPC\3.2.2 (winget FreePascal.FreePascalCompiler)
cd /d "%~dp0"
C:\FPC\3.2.2\bin\i386-win32\fpc.exe -B -O2 -Twin32 -Pi386 pveagent.lpr
if errorlevel 1 (
  echo Build failed.
  pause
  exit /b 1
)
copy /y pveagent.dll ..\..\PveAgent.dll >nul
echo Done: Library\plugins\PveAgent.dll
