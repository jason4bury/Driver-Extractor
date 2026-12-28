@echo off
rem Driver Extractor - double-click to start it.
rem Each time, this makes (or refreshes) the Driver Extractor shortcut in this folder and in the Start menu,
rem then starts Driver Extractor from it. After the first run you can use the shortcut, the Start menu or
rem a pinned taskbar button instead: they start Driver Extractor without a console window.
rem The execution-policy bypass applies to Driver Extractor's own run only; no Windows settings are changed.
rem If Driver Extractor doesn't open, run   "Driver Extractor.cmd" debug   to start it in this window and see any errors.
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if /i "%~1"=="debug" (
    "%PS%" -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0Driver-Extractor.ps1"
    pause
    exit /b
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0New-DriverExtractorShortcut.ps1" -Launch
if errorlevel 1 pause
