@echo off
setlocal
cd /d "%~dp0"
if not exist dist mkdir dist
if exist dist\rope.exe del dist\rope.exe
if exist dist\rope.exe echo Cannot replace dist\rope.exe. Is it still running? & exit /b 1

rem vcvars64 needs vswhere on the PATH.
set "PATH=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer;%PATH%"
set "vs="
for /f "usebackq delims=" %%i in (`vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set "vs=%%i"
if not defined vs echo Visual Studio C++ tools not found. & exit /b 1
call "%vs%\VC\Auxiliary\Build\vcvars64.bat" >nul || exit /b 1

rem /Ob1 copies only functions into others that rope.c marks for it. /volatileMetadata- leaves out facts that only help Windows on ARM to run it faster. The last two linker options leave out facts about the build tools; Microsoft does not document them.
cl /nologo /W4 /WX /O1 /Ob1 /GS- /volatileMetadata- src\rope.c /Fodist\rope.obj /Fe:dist\rope.exe /link /NODEFAULTLIB /ENTRY:start /SUBSYSTEM:CONSOLE /MERGE:.pdata=.rdata /NOCOFFGRPINFO /EMITTOOLVERSIONINFO:NO kernel32.lib winhttp.lib
set "failed=%errorlevel%"
if exist dist\rope.obj del dist\rope.obj
if not "%failed%"=="0" exit /b 1
for %%f in (dist\rope.exe) do echo dist\rope.exe: %%~zf bytes
