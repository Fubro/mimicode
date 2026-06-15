@echo off
chcp 65001 >nul 2>&1
title MiMo Local Proxy - Uninstall

echo.
echo ============================================================
echo   MiMo Local Proxy - Uninstall
echo ============================================================
echo.

:: 1. Stop processes
echo [1/3] Stopping processes...
taskkill /FI "WindowTitle eq MiMoCode Serve*" /T /F >nul 2>&1
taskkill /FI "WindowTitle eq MiMo Local Proxy*" /T /F >nul 2>&1
echo [OK] Process cleanup done

:: 2. Uninstall MiMoCode
echo.
echo [2/3] MiMoCode CLI...
where mimo >nul 2>&1
if %errorlevel% equ 0 (
    set /p UNINSTALL_MIMO=Uninstall MiMoCode CLI? (y/N): 
    if /i "!UNINSTALL_MIMO!"=="y" (
        call npm uninstall -g @mimo-ai/cli
        echo [OK] Uninstalled MiMoCode CLI
    ) else (
        echo [!] Skipped
    )
) else (
    echo [OK] MiMoCode CLI not installed
)

:: 3. Clean data
echo.
echo [3/3] Cleaning data...
set MIMO_DATA=%USERPROFILE%\.local\share\mimocode
set MIMO_CONFIG=%USERPROFILE%\.mimocode

if exist "%MIMO_DATA%" (
    set /p DEL_DATA=Delete %MIMO_DATA%? (y/N): 
    if /i "!DEL_DATA!"=="y" (
        rmdir /s /q "%MIMO_DATA%"
        echo [OK] Deleted
    ) else (
        echo [!] Skipped
    )
)

if exist "%MIMO_CONFIG%" (
    set /p DEL_CONFIG=Delete %MIMO_CONFIG%? (y/N): 
    if /i "!DEL_CONFIG!"=="y" (
        rmdir /s /q "%MIMO_CONFIG%"
        echo [OK] Deleted
    ) else (
        echo [!] Skipped
    )
)

echo.
echo ============================================================
echo   Uninstall complete!
echo ============================================================
echo.
pause
