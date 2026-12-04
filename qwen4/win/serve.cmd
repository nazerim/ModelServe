@echo off
rem qwen4 serve.cmd - foreground runner for the resolved COMMAND ONLY (-DryRun) and for
rem forensics. REAL boots are refused by serve.ps1: a direct boot would bypass the start
rem gates (coexistence, port, GPU headroom, shared mutex). Use start.cmd to launch.
rem See start.cmd for why a .cmd wrapper is needed at all (AllSigned box).
rem
rem   C:\ModelServe\qwen4\win\serve.cmd -DryRun     print record + resolved command, run nothing
rem   C:\ModelServe\qwen4\win\serve.cmd             REFUSED (exit 5) - no run ownership token
setlocal
cd /d C:\
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0serve.ps1" %*
set "RC=%ERRORLEVEL%"
endlocal & exit /b %RC%
