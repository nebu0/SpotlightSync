@echo off
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0spotlight.ps1" install %*
set "SPOTLIGHT_EXIT=%ERRORLEVEL%"
rem Keep the window open when started by a double-click.
echo %CMDCMDLINE% | findstr /i /c:"%~nx0" >nul && pause
exit /b %SPOTLIGHT_EXIT%
