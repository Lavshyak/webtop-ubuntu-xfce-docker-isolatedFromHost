@echo off
rem Запускает rebuild-webtop.ps1 (пересборка docker-compose.yaml + снимок и
rem пересоздание контейнера webtop). Все аргументы пробрасываются в .ps1.
setlocal
set "SCRIPT=%~dp0rebuild-webtop.ps1"

where pwsh >nul 2>nul
if errorlevel 1 goto winps

pwsh -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*
exit /b %errorlevel%

:winps
powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*
exit /b %errorlevel%
