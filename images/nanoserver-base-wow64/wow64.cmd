@echo off
rem Installs or checks the Nano Server WoW64 Feature on Demand (docs/adr/0013). Run as ContainerAdministrator.
rem   wow64.cmd install   Adds Microsoft.NanoServer.Datacenter.WOWSupport. DISM finishes the install at the next
rem                       start, so it ends "Install Pending" with exit code 3010, which is success here.
rem   wow64.cmd verify    Run in the next RUN (a new container): the capability must be Installed, and the WoW64
rem                       files present.
rem Both stop TrustedInstaller and remove the CBS and DISM logs, so the logs don't end up in the image layer.
setlocal
set CAPABILITY=Microsoft.NanoServer.Datacenter.WOWSupport~~~~
set "ENVKEY=HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment"
if /i "%~1"=="install" goto install
if /i "%~1"=="verify" goto verify
echo usage: wow64.cmd install^|verify
exit /b 2

:install
rem Installing the capability appends %SystemRoot%\System32\Wbem to the machine PATH. The base images control that
rem value (docs/adr/0006), so it's saved here, with its registry type, and put back by verify.
for /f "skip=2 tokens=2,*" %%a in ('reg query "%ENVKEY%" /v Path') do > "%~dp0machine-path.txt" echo %%a %%b
if not exist "%~dp0machine-path.txt" echo Could not read the machine PATH& exit /b 1
rem /NoRestart: without it DISM waits forever at its restart prompt
dism /Online /English /NoRestart /Add-Capability /CapabilityName:%CAPABILITY%
set RC=%ERRORLEVEL%
call :cleanup
if "%RC%"=="3010" exit /b 0
if not "%RC%"=="0" echo DISM /Add-Capability failed with %RC%
exit /b %RC%

:verify
rem The state goes to a file outside the folders :cleanup empties (%TEMP% is C:\Windows\Temp for this user)
dism /Online /English /Get-CapabilityInfo /CapabilityName:%CAPABILITY% > "%SystemDrive%\wow64-state.txt"
set RC=%ERRORLEVEL%
type "%SystemDrive%\wow64-state.txt"
findstr /c:"State : Installed" "%SystemDrive%\wow64-state.txt" > nul
set STATE=%ERRORLEVEL%
del "%SystemDrive%\wow64-state.txt"
call :cleanup
if not "%RC%"=="0" echo DISM /Get-CapabilityInfo failed with %RC%& exit /b 1
if not "%STATE%"=="0" echo %CAPABILITY% is not Installed& exit /b 1
for %%f in (wow64.dll wow64base.dll wow64con.dll wow64cpu.dll wow64win.dll) do if not exist "%SystemRoot%\System32\%%f" (echo %%f is missing& exit /b 1)
if not exist "%SystemRoot%\SysWOW64\cmd.exe" (echo SysWOW64\cmd.exe is missing& exit /b 1)
rem Put the machine PATH back as the base image had it (see install)
if not exist "%~dp0machine-path.txt" echo The saved machine PATH is missing& exit /b 1
for /f "usebackq tokens=1,*" %%a in ("%~dp0machine-path.txt") do reg add "%ENVKEY%" /v Path /t %%a /d "%%b" /f > nul || (echo Could not restore the machine PATH& exit /b 1)
del "%~dp0machine-path.txt"
reg query "%ENVKEY%" /v Path
echo %CAPABILITY% is installed
exit /b 0

:cleanup
rem TrustedInstaller keeps CBS.log (about 40 MB) open, so it's stopped first. It starts again on demand.
sc stop TrustedInstaller > nul 2>&1
for /l %%i in (1,1,60) do (
    sc query TrustedInstaller | findstr /c:"STOPPED" > nul && goto cleanup_logs
    ping -n 2 127.0.0.1 > nul
)
echo TrustedInstaller did not stop; the CBS log may stay in the image
:cleanup_logs
rmdir /s /q "%SystemRoot%\Logs\CBS" 2> nul
rmdir /s /q "%SystemRoot%\Logs\DISM" 2> nul
del /q "%SystemRoot%\Temp\*" 2> nul
exit /b 0
