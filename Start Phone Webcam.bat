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
if not defined PY (
    echo Python is not installed.
    echo Easiest: open the Microsoft Store, search "Python 3.13", click Get,
    echo then double-click this file again.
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
