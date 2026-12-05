@echo off
rem qwen4 stop.cmd - policy-proof entry point. See start.cmd for why the wrapper exists.
rem Stops ONLY the identity-verified qwen4 server: server.state REQUIRED, recorded PID +
rem creation time, image under C:\ModelServe\qwen4, serving argv, descendant of the
rem recorded wrapper. Junction/symlink in the root path aborts it. Production is never a
rem target, by design. Shares the start mutex: refuses while a start/stop holds it.
rem
rem   C:\ModelServe\qwen4\win\stop.cmd              stop the verified tree (qdc: bounded flush first)
rem   C:\ModelServe\qwen4\win\stop.cmd -Immediate   skip/abort the flush window, verified kill straight away
rem   C:\ModelServe\qwen4\win\stop.cmd -VerifyOnly  report only, change nothing
setlocal
cd /d C:\
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0stop.ps1" %*
set "RC=%ERRORLEVEL%"
endlocal & exit /b %RC%
