@echo off
rem Double-click to start the PC side of Phone Webcam. Installs what it needs the first time.
cd /d "%~dp0"
title Phone Webcam

rem pyvirtualcam only ships for Python 3.9 - 3.14, so look for one of those (newest first), even when
rem it isn't on PATH. If there is none, install Python 3.14 next to whatever is there.
set "PY="
python -c "import sys; sys.exit(not (3, 9) <= sys.version_info[:2] <= (3, 14))" >nul 2>nul && set "PY=python"
for %%V in (3.14 3.13 3.12 3.11 3.10 3.9) do if not defined PY py -%%V --version >nul 2>nul && set "PY=py -%%V"
for %%V in (314 313 312 311 310 39) do (
    if not defined PY if exist "%LOCALAPPDATA%\Programs\Python\Python%%V\python.exe" set "PY="%LOCALAPPDATA%\Programs\Python\Python%%V\python.exe""
    if not defined PY if exist "%ProgramFiles%\Python%%V\python.exe" set "PY="%ProgramFiles%\Python%%V\python.exe""
)
if not defined PY call :install_python
if not defined PY (
    echo Could not install Python automatically.
    echo Open the Microsoft Store, search "Python 3.14", click Get, then double-click this file again.
    pause
    exit /b 1
)
echo Using Python: %PY%

%PY% -c "import av, pyvirtualcam, zeroconf" >nul 2>nul
if errorlevel 1 (
    echo First run: installing the video decoder, virtual camera and Wi-Fi packages...
    %PY% -m pip install --user --disable-pip-version-check av pyvirtualcam zeroconf
    if errorlevel 1 (
        echo Install failed: see the error above.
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
rem Official python.org installer, for this Windows user only: no admin rights, no clicks.
rem PrependPath=0 leaves the user's default "python" alone; this script calls it by full path.
set "PYVER=3.14.5"
set "SETUP=%TEMP%\python-%PYVER%-amd64.exe"
echo No compatible Python found. Downloading Python %PYVER% from python.org (about 30 MB)...
curl -L --fail -o "%SETUP%" "https://www.python.org/ftp/python/%PYVER%/python-%PYVER%-amd64.exe"
if errorlevel 1 exit /b
echo Installing Python (takes a minute, no windows will open)...
"%SETUP%" /quiet InstallAllUsers=0 PrependPath=0 Include_launcher=1 InstallLauncherAllUsers=0 Include_test=0
del "%SETUP%" >nul 2>nul
if exist "%LOCALAPPDATA%\Programs\Python\Python314\python.exe" set "PY="%LOCALAPPDATA%\Programs\Python\Python314\python.exe""
if defined PY echo Python installed.
exit /b
