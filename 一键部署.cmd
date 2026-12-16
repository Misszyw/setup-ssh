@echo off
rem ============================================
rem  ONE-CLICK OpenSSH deployment  (offline payload, no Windows Update)
rem  Double-click to run - it auto-elevates to admin.
rem
rem  Does exactly three things:
rem    1) install OpenSSH Server from the LOCAL offline bundle
rem       (OpenSSH-Offline-Bundle.zip next to this file; never asks WU/DISM)
rem    2) create the dedicated login account  ssh / ssh  (in Administrators)
rem    3) open inbound TCP 22 for ALL network profiles (Any)
rem
rem  Same as:  setup-ssh.bat -PreferOffline -AddSshUser -SshUserPassword ssh -Port 22
rem  Want other options? use setup-ssh.ps1 / setup-ssh.bat as before.
rem  Need a different account or password? edit the powershell line at the bottom.
rem  SECURITY: ssh/ssh is an ADMIN account with a known password - LAN/test use
rem  only, or change the password right after the first run.
rem ============================================
setlocal
cd /d "%~dp0"
rem ---- clear Mark-of-the-Web so PowerShell/SmartScreen do not block our .ps1 ----
powershell -NoProfile -Command "Get-ChildItem -LiteralPath '%~dp0' -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue" >nul 2>&1

rem ---- fail fast if the offline bundle is not next to this file ----
if exist "%~dp0OpenSSH-Offline-Bundle.zip" goto :havebundle
if exist "%~dp0OpenSSH-Offline-Bundle\payload\sshd.exe" goto :havebundle
if exist "%~dp0OpenSSH-Offline-Bundle\sshd.exe" goto :havebundle
if exist "%~dp0payload\sshd.exe" goto :havebundle
echo.
echo [x] Offline bundle not found next to this file.
echo     Expected one of:
echo       %~dp0OpenSSH-Offline-Bundle.zip
echo       %~dp0OpenSSH-Offline-Bundle\payload\sshd.exe
echo     Copy the bundle back next to this script, then run again.
echo.
pause
exit /b 1

:havebundle
echo ============================================
echo   OpenSSH one-click deploy (offline)
echo   1. install server from local offline bundle
echo   2. create dedicated account  ssh / ssh  (admin)
echo   3. open inbound TCP 22 for all profiles
echo ============================================
echo.

rem ---- elevation check (fltmc is more reliable than net session) ----
fltmc >nul 2>&1
if not errorlevel 1 goto :run

echo Requesting administrator privileges...
echo Please click "Yes" on the UAC prompt.
powershell -NoProfile -ExecutionPolicy Bypass -Command "try { Start-Process -FilePath '%~f0' -Verb RunAs -ErrorAction Stop } catch { Write-Host ('[X] Elevation failed: ' + $_.Exception.Message); exit 3 }; Write-Host '[+] Elevated. Setup continues in the new admin window.'; exit 0"
if errorlevel 1 (
    echo.
    echo [X] Elevation failed or was cancelled - see message above.
    echo     Fallback: right-click this file and choose "Run as administrator".
    echo.
    pause
    exit /b 1
)
echo This window closes in 4 seconds.
timeout /t 4 /nobreak >nul 2>&1
exit /b

:run
title OpenSSH One-Click Deploy (Admin)
echo Starting setup (offline-first)...
echo.
rem  -PreferOffline  : install from local bundle before any network path
rem  -AddSshUser     : create/enable the dedicated account (admin group)
rem  -Port 22        : listen + firewall rule on TCP 22
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup-ssh.ps1" -PreferOffline -AddSshUser -SshUserName ssh -SshUserPassword ssh -Port 22
set RC=%ERRORLEVEL%
echo.
if %RC% EQU 4 (
    echo ============================================
    echo   Component staged - REBOOT REQUIRED.
    echo   Re-run this file after reboot to finish.
    echo ============================================
) else (
    if %RC% NEQ 0 (
        echo ============================================
        echo   Finished with errors ^(exit code %RC%^).
        echo   Check the log path printed above.
        echo ============================================
    ) else (
        echo ============================================
        echo   Done. Connect with:  ssh ssh@^<this-pc-ip^>
        echo   Scroll up for the port, host keys and login self-test.
        echo ============================================
    )
)
echo.
pause
exit /b %RC%
