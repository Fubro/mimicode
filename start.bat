@echo off
chcp 65001 >nul 2>&1
title MiMo Local Proxy

echo.
echo ============================================
echo   MiMo Local Proxy - Windows Launcher
echo ============================================
echo.

:: Check Node.js
where node >nul 2>&1
if %errorlevel% neq 0 (
    echo [ERROR] Node.js not found. Install from https://nodejs.org
    pause
    exit /b 1
)
for /f "tokens=1 delims=." %%v in ('node -v') do set NODE_MAJOR=%%v
set NODE_MAJOR=%NODE_MAJOR:v=%
if %NODE_MAJOR% lss 18 (
    echo [ERROR] Node.js ^>= 18 required.
    pause
    exit /b 1
)
echo [OK] Node.js found

:: Check MiMoCode
where mimo >nul 2>&1
if %errorlevel% neq 0 (
    echo [WARN] MiMoCode not found. Installing...
    call npm install -g @mimo-ai/cli
    if %errorlevel% neq 0 (
        echo [ERROR] Failed to install MiMoCode.
        pause
        exit /b 1
    )
)
echo [OK] MiMoCode found

:: Generate API Key
for /f "delims=" %%i in ('node -e "console.log('sk-mimo-'+require('crypto').randomBytes(16).toString('hex'))"') do set PROXY_KEY=%%i
set PROXY_PORT=9100
set MIMO_SERVE_URL=http://127.0.0.1:18080

:: Save key to file
echo %PROXY_KEY% > "%TEMP%\mimo-proxy-key.txt"

echo.
echo [1/3] Starting MiMoCode serve on port 18080...
start "MiMoCode Serve" /min cmd /c "mimo serve --port 18080 --hostname 127.0.0.1 >nul 2>&1"

:: Wait for MiMoCode to be ready
echo [1/3] Waiting for MiMoCode serve to be ready...
set MIMO_READY=0
for /L %%i in (1,1,30) do (
    if !MIMO_READY! equ 0 (
        curl -sf http://127.0.0.1:18080/ >nul 2>&1
        if !errorlevel! equ 0 (
            set MIMO_READY=1
        ) else (
            timeout /t 1 /nobreak >nul
        )
    )
)
if %MIMO_READY% equ 0 (
    echo [WARN] MiMoCode serve may not be ready yet, continuing...
) else (
    echo [OK] MiMoCode serve is ready
)

echo [2/3] Starting proxy on port %PROXY_PORT%...
echo.
echo ============================================
echo   CONNECTION INFO - SAVE THIS!
echo ============================================
echo   Proxy URL : http://127.0.0.1:%PROXY_PORT%/v1
echo   API Key   : %PROXY_KEY%
echo   Model     : mimo-auto
echo.
echo   View Key  : type %%TEMP%%\mimo-proxy-key.txt
echo   Press Ctrl+C to stop
echo ============================================
echo.

node "%~dp0server.mjs"

echo.
echo [3/3] Shutting down...
taskkill /FI "WindowTitle eq MiMoCode Serve*" /T /F >nul 2>&1
pause
