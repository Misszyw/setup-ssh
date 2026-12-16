@echo off
rem ============================================
rem  Diagnose / fix Windows 11 "signature" blocks
rem  for the setup-ssh pack (unsigned scripts, MOTW,
rem  AllSigned policy, Smart App Control).
rem
rem  Double-click = diagnose only (changes nothing).
rem  Fix:      Fix-Signature.cmd -Apply
rem  Fix+pol:  Fix-Signature.cmd -Apply -SetPolicy  (needs admin)
rem  Undo:     Fix-Signature.cmd -Rollback
rem ============================================
chcp 65001 >nul
setlocal
cd /d "%~dp0"

if exist "%~dp0Fix-Signature.ps1" goto :run
echo [x] Fix-Signature.ps1 not found next to this file.
pause
exit /b 1

:run
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Fix-Signature.ps1" %*
set rc=%errorlevel%
echo.
if "%rc%"=="0" echo [OK] finished, exit code 0.
if not "%rc%"=="0" echo [X] finished with problems, exit code %rc%. See lines marked [X] above.
pause
exit /b %rc%
