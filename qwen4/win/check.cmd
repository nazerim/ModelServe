@echo off
rem qwen4 check.cmd - read-only preflight for the isolated deployment. See start.cmd for
rem why a .cmd wrapper is needed at all (AllSigned box).
rem
rem   C:\ModelServe\qwen4\win\check.cmd
rem   C:\ModelServe\qwen4\win\check.cmd -Port 9101
setlocal
cd /d C:\
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0check.ps1" %*
set "RC=%ERRORLEVEL%"
endlocal & exit /b %RC%
