@echo off
rem Wifix - Copyright (c) 2026 Avrit.
rem Opens the Wifix setup and status window.
start "" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0WifixApp.ps1"
