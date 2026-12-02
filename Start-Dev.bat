@echo off
REM PDM-Web Development Startup
REM Double-click this file or create a desktop shortcut to it

powershell -ExecutionPolicy Bypass -File "%~dp0Start-Dev.ps1" %*

REM Keep window open briefly to see output
timeout /t 3 /nobreak >nul
