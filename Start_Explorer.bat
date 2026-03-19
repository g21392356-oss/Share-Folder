@echo off
title PPC Share Explorer Starter
setlocal enabledelayedexpansion

echo ============================================
echo Starting PPC Share Explorer Backend...
echo ============================================

:: Change to the script's directory so relative paths work
cd /d "%~dp0"

:: Check if Backend.ps1 exists
if not exist "Backend.ps1" (
    echo [ERROR] Backend.ps1 not found in %CD%
    echo Please make sure the script is in the same folder as this batch file.
    pause
    exit /b 1
)

:: Test network share accessibility
echo Checking access to \\10.199.100.4\PPC Share...
powershell -Command "if (Test-Path '\\10.199.100.4\PPC Share') { exit 0 } else { exit 1 }"
if %errorlevel% neq 0 (
    echo [ERROR] Cannot reach the network share.
    echo Possible reasons:
    echo - You are not connected to the VPN/network.
    echo - The share requires different credentials.
    echo - The path is incorrect.
    pause
    exit /b 1
) else (
    echo [OK] Network share is accessible.
)

:: Check if the server is already running (optional)
powershell -Command "try { $r = Invoke-WebRequest -Uri 'http://localhost:3000' -UseBasicParsing -TimeoutSec 2; exit 0 } catch { exit 1 }"
if %errorlevel% equ 0 (
    echo [WARNING] A server already seems to be running on port 3000.
    echo You may want to close it before starting a new instance.
    choice /C YN /M "Continue anyway"
    if errorlevel 2 exit /b 0
)

:: Start the backend in a new window
echo Starting backend server...
start "PPC Backend Server" powershell.exe -ExecutionPolicy Bypass -File "Backend.ps1"
if %errorlevel% neq 0 (
    echo [ERROR] Failed to start backend.
    pause
    exit /b 1
)

:: Wait for server to become responsive
echo Waiting for server to initialize...
set waitCount=0
:waitLoop
timeout /t 1 /nobreak >nul
set /a waitCount+=1
powershell -Command "try { $r = Invoke-WebRequest -Uri 'http://localhost:3000' -UseBasicParsing -TimeoutSec 1; exit 0 } catch { exit 1 }"
if %errorlevel% equ 0 (
    echo [OK] Server is up and running.
    goto :openBrowser
)
if %waitCount% geq 15 (
    echo [ERROR] Server did not respond within 15 seconds.
    echo Please check the backend window for errors.
    pause
    exit /b 1
)
goto :waitLoop

:openBrowser
echo Opening dashboard in your default browser...
start http://localhost:3000

echo.
echo ============================================
echo DONE! Keep the PowerShell window open in the background.
echo To stop the server, close the "PPC Backend Server" window.
echo ============================================
pause