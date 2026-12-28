@echo off
chcp 936 >nul
setlocal EnableExtensions DisableDelayedExpansion
title 修复文件夹权限（恢复权限继承）

rem ============================================================
rem 用途：
rem   将报 “Access to the path ... is denied” / MSB3021 的文件夹
rem   （通常是生成输出目录，如 Build\对比工具箱）拖到本脚本上，
rem   即可恢复该文件夹及其子项的权限继承，让普通用户重新可写入。
rem
rem 原理：
rem   icacls "<目录>" /reset /T  →  清除自定义权限，改为继承上级目录
rem   若继承后仍不可写，再单独授予当前用户“完全控制”权限。
rem
rem 注意：
rem   1、执行前请先关闭占用该目录内 exe/dll 的程序；
rem   2、若提示权限不足，请右键本脚本 → 以管理员身份运行。
rem ============================================================

if "%~1"=="" goto :usage

set /a SUCCESS=0
set /a FAILED=0

for %%A in (%*) do call :FixFolder "%%~A"

echo.
echo ------------------------------------------------------------
echo 全部处理结束：成功 %SUCCESS% 个，失败 %FAILED% 个。
echo 若仍有失败，请关闭占用该目录文件的程序后重试，或以管理员身份运行。
echo ------------------------------------------------------------
pause
exit /b 0

:usage
echo.
echo 用法：把需要修复权限的文件夹（可一次拖入多个）拖到本脚本图标上。
echo.
echo 适用场景：生成/复制文件时报
echo   error MSB3021: 无法将文件 ... Access to the path ... is denied
echo.
echo 脚本会恢复该文件夹及其子项的权限继承（icacls /reset /T），
echo 并验证当前用户是否重新具备写入权限。
echo.
pause
exit /b 1

rem ============================================================
rem 处理单个文件夹
rem ============================================================
:FixFolder
set "TARGET=%~1"
if "%TARGET%"=="" exit /b 0

rem 去掉末尾反斜杠
if "%TARGET:~-1%"=="\" set "TARGET=%TARGET:~0,-1%"

rem 必须是已存在的文件夹
if not exist "%TARGET%\" (
    echo [跳过] 不是有效文件夹：%TARGET%
    exit /b 0
)

echo.
echo ============================================================
echo 目标目录：%TARGET%
echo 执行命令：icacls "%TARGET%" /reset /T /C /Q
echo 说明：清除该目录及子项上的自定义权限，恢复为继承上级目录权限。
echo ============================================================
choice /c YN /n /m "确认修复该目录的权限？[Y=确认 / N=跳过] "
if errorlevel 2 (
    echo [跳过] %TARGET%
    exit /b 0
)

icacls "%TARGET%" /reset /T /C /Q >nul 2>&1

rem ---------- 验证当前用户是否可写 ----------
call :CheckWrite
if "%WRITABLE%"=="1" (
    echo [成功] 已恢复权限继承，当前用户可写入。
    set /a SUCCESS+=1
    exit /b 0
)

echo [警告] 恢复继承后仍无法写入，尝试直接授予当前用户完全控制...
icacls "%TARGET%" /grant "%USERNAME%":(OI)(CI)F >nul 2>&1

call :CheckWrite
if "%WRITABLE%"=="1" (
    echo [成功] 已授予 %USERNAME% 完全控制权限。
    set /a SUCCESS+=1
) else (
    echo [失败] 仍然无法写入。
    echo        请关闭占用该目录文件的程序，或右键本脚本选择“以管理员身份运行”。
    set /a FAILED+=1
)
exit /b 0

rem ============================================================
rem 写入测试：成功返回 WRITABLE=1，失败返回 0
rem ============================================================
:CheckWrite
set "WRITABLE=0"
set "TESTFILE=%TARGET%\.perm_write_test.tmp"
> "%TESTFILE%" echo test 2>nul
if exist "%TESTFILE%" (
    del /f /q "%TESTFILE%" >nul 2>&1
    set "WRITABLE=1"
)
exit /b 0
