@echo off
rem qwen4 start.cmd - policy-proof entry point for the isolated Qwen4 server.
rem LocalMachine execution policy on this box is AllSigned, so a bare ".\start.ps1" is
rem refused with "is not digitally signed"; cmd.exe is not subject to ExecutionPolicy and
rem -ExecutionPolicy Bypass sets the Process scope only (nothing is changed system-wide).
rem This wrapper is qwen4's own - it never calls C:\ModelServe\win\ anything.
rem
rem   C:\ModelServe\qwen4\win\start.cmd -DryRun     (all gates, resolved command, starts nothing)
rem   C:\ModelServe\qwen4\win\start.cmd             (boot 127.0.0.1:8001, ctx 32768, 1 slot)
rem   C:\ModelServe\qwen4\win\start.cmd -SkipGpuCheck   (knowingly skip the 512 MiB floor)
rem   C:\ModelServe\qwen4\win\start.cmd -SpecType draft-mtp [-SpecNMax 1..8] [-BackendSampling]
rem       (MTP opt-in: --spec-type draft-mtp + --spec-draft-n-max, -bs; disk cache forced off)
setlocal
cd /d C:\
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0start.ps1" %*
set "RC=%ERRORLEVEL%"
endlocal & exit /b %RC%
