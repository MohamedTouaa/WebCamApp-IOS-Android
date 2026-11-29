@echo off
rem Double-click to start the PC side of Phone Webcam. Installs its two Python packages the first time.
cd /d "%~dp0"
title Phone Webcam

python --version >nul 2>nul
if errorlevel 1 (
    echo Python is not installed.
    echo Install it from https://www.python.org/downloads/ ^(tick "Add python.exe to PATH"^)
    echo or from the Microsoft Store, then double-click this file again.
    pause
    exit /b 1
)

python -c "import av, pyvirtualcam" >nul 2>nul
if errorlevel 1 (
    echo First run: installing the video decoder and virtual camera packages...
    python -m pip install --user av pyvirtualcam
    if errorlevel 1 (
        echo Install failed. Check the internet connection and try again.
        pause
        exit /b 1
    )
)

echo Keep this window open while you use the webcam. Close it to stop.
echo.
python receiver.py
pause
