@echo off
rem PC Storage for Mac - double-click this file to start the Windows setup.
rem It opens PowerShell as administrator (Windows will ask for permission).
setlocal
set "SCRIPT=%~dp0PCStorage-Setup.ps1"
if not exist "%SCRIPT%" (
  echo Could not find PCStorage-Setup.ps1 next to this file.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','\"%SCRIPT%\"'"
endlocal
