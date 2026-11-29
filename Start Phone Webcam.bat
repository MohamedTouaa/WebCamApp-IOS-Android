@echo off
rem Double-click to start the PC side of Phone Webcam. Installs its two Python packages the first time.
cd /d "%~dp0"
title Phone Webcam

rem Find Python even when it isn't on PATH: plain "python", the "py" launcher, then the default install folders.
set "PY="
python --version >nul 2>nul && set "PY=python"
if not defined PY py -3 --version >nul 2>nul && set "PY=py -3"
if not defined PY for /d %%D in ("%LOCALAPPDATA%\Programs\Python\Python3*") do if exist "%%D\python.exe" set "PY="%%D\python.exe""
if not defined PY for /d %%D in ("%ProgramFiles%\Python3*") do if exist "%%D\python.exe" set "PY="%%D\python.exe""
if not defined PY call :install_python
if not defined PY (
    echo Could not install Python automatically.
    echo Open the Microsoft Store, search "Python 3.14", click Get, then double-click this file again.
    pause
    exit /b 1
)
echo Using Python: %PY%

%PY% -c "import av, pyvirtualcam" >nul 2>nul
if errorlevel 1 (
    echo First run: installing the video decoder and virtual camera packages...
    %PY% -m pip install --user av pyvirtualcam
    if errorlevel 1 (
        echo Install failed. Check the internet connection and try again.
        pause
        exit /b 1
    )
)

echo Keep this window open while you use the webcam. Close it to stop.
echo.
%PY% receiver.py
pause
exit /b

:install_python
rem Official python.org installer, installed for this Windows user only: no admin rights, no clicks.
set "PYVER=3.14.5"
set "SETUP=%TEMP%\python-%PYVER%-amd64.exe"
echo Python is not installed. Downloading Python %PYVER% from python.org (about 30 MB)...
curl -L --fail -o "%SETUP%" "https://www.python.org/ftp/python/%PYVER%/python-%PYVER%-amd64.exe"
if errorlevel 1 exit /b
echo Installing Python (takes a minute, no windows will open)...
"%SETUP%" /quiet InstallAllUsers=0 PrependPath=1 Include_launcher=1 InstallLauncherAllUsers=0 Include_test=0
del "%SETUP%" >nul 2>nul
if exist "%LOCALAPPDATA%\Programs\Python\Python314\python.exe" set "PY="%LOCALAPPDATA%\Programs\Python\Python314\python.exe""
if defined PY echo Python installed.
exit /b
