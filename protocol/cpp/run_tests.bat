@echo off
rem Build and run the CoopControl Stage 1A host protocol tests (MSVC).
rem Run from anywhere; paths are resolved relative to this script.
setlocal
set "ROOT=%~dp0..\.."
set "VCVARS=C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat"
if not exist "%VCVARS%" (
    echo vcvars64.bat not found at "%VCVARS%"
    exit /b 2
)
call "%VCVARS%" >nul
if not exist "%ROOT%\protocol\cpp\test\build" mkdir "%ROOT%\protocol\cpp\test\build"
cl /nologo /std:c++17 /EHsc /W4 /WX- /Fo"%ROOT%\protocol\cpp\test\build\\" /Fe"%ROOT%\protocol\cpp\test\build\coop_protocol_tests.exe" "%ROOT%\protocol\cpp\test\main.cpp"
if errorlevel 1 exit /b 1
cd /d "%ROOT%"
"%ROOT%\protocol\cpp\test\build\coop_protocol_tests.exe" "%ROOT%\protocol\test-vectors\golden_vectors.json"
exit /b %errorlevel%
