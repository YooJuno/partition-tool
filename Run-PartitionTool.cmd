@echo off
setlocal
if not exist "%~dp0PartitionTool.ps1" (
    echo PartitionTool.ps1 was not found. Extract the whole ZIP into one folder.
    pause
    exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy RemoteSigned -File "%~dp0PartitionTool.ps1"
if errorlevel 1 (
    echo.
    echo The application could not start. See README.md for setup and download verification.
    pause
    exit /b 1
)
