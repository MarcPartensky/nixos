# Registers the weekday tunnel reopen on this PC. Run once, as an administrator.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File install-reopen.ps1 [-At 09:00]
#
# Creates:
#   C:\ProgramData\hermes-switch\reopen\  (scripts, log, last decision)
#   task HermesPresenceIdle  - hugue, interactive, highest: answers "how long idle?"
#   task HermesTunnelReopen  - SYSTEM, weekdays 09:00: decides and reopens the tunnel
#
# Re-running it is safe: tasks are overwritten, existing logs are kept.

param(
    [string]$At = '09:00',
    [string]$Root = 'C:\ProgramData\hermes-switch\reopen'
)

$ErrorActionPreference = 'Stop'
$source = $PSScriptRoot

function Assert-Admin {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'must run as an administrator' }
}

Assert-Admin

if (-not (Test-Path $Root)) { New-Item -ItemType Directory -Force -Path $Root | Out-Null }

foreach ($f in 'hermes-tunnel-reopen.ps1', 'presence-idle.ps1') {
    $from = Join-Path $source $f
    if (-not (Test-Path $from)) { throw "missing $from" }
    Copy-Item -Path $from -Destination (Join-Path $Root $f) -Force
}

# The probe runs as hugue: he needs to write presence.json next to the scripts.
$user = '{0}\{1}' -f $env:COMPUTERNAME, 'hugue'
& icacls.exe $Root /grant ('{0}:(OI)(CI)M' -f $user) /T /C | Out-Null
& icacls.exe $Root /grant ('*S-1-5-18:(OI)(CI)F') /T /C | Out-Null
& icacls.exe $Root /grant ('*S-1-5-32-544:(OI)(CI)F') /T /C | Out-Null

# Windowless launcher for the probe: a task started with -WindowStyle Hidden can
# still flash a console on the user's desktop; wscript with a hidden window cannot.
$probePs1 = Join-Path $Root 'presence-idle.ps1'
$vbs = Join-Path $Root 'probe-launch.vbs'
$vbsBody = @"
' Launch the presence probe with no visible window (called by task HermesPresenceIdle).
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""$probePs1""", 0, False
"@
Set-Content -Path $vbs -Value $vbsBody -Encoding ASCII

$probeAction = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('//B //NoLogo "{0}"' -f $vbs)
$probePrincipal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
$probeSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'HermesPresenceIdle' -Action $probeAction -Principal $probePrincipal `
    -Settings $probeSettings -Description 'Answers how long the console session has been idle (used by HermesTunnelReopen).' -Force | Out-Null

$reopenAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $Root 'hermes-tunnel-reopen.ps1'))
$reopenPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$days = @('Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday')
$reopenTrigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $days -At $At
$reopenSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable:$false -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'HermesTunnelReopen' -Action $reopenAction -Principal $reopenPrincipal `
    -Trigger $reopenTrigger -Settings $reopenSettings `
    -Description 'Reopens the SSH tunnel on weekday mornings unless Hugues is using the machine.' -Force | Out-Null

'--- installed'
Get-ScheduledTask -TaskName 'HermesPresenceIdle', 'HermesTunnelReopen' |
    Select-Object TaskName, State | Format-Table -AutoSize | Out-String
Get-ScheduledTask -TaskName 'HermesTunnelReopen' | ForEach-Object { $_.Triggers } |
    Select-Object StartBoundary, DaysOfWeek | Format-Table -AutoSize | Out-String
"root = $Root"
