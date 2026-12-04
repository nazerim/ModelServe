@echo off
rem qwen4 install.cmd - provision C:\ModelServe\qwen4 from the pinned manifest in config.ps1.
rem See start.cmd for why a .cmd wrapper is needed at all (AllSigned box).
rem
rem   C:\ModelServe\qwen4\win\install.cmd                     binaries only, model steps printed
rem   C:\ModelServe\qwen4\win\install.cmd -Models shards      + download ~47.4 GiB (hash-checked)
rem   C:\ModelServe\qwen4\win\install.cmd -VerifyModels       full SHA-256 pass, write stamp
rem   C:\ModelServe\qwen4\win\install.cmd -DryRun             print every action
rem No firewall rule, no scheduled task, no power setting - this installer has no switch
rem for them on purpose (isolation contract, README.md).
setlocal
cd /d C:\
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
set "RC=%ERRORLEVEL%"
endlocal & exit /b %RC%
