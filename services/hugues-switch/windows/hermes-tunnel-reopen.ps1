# Weekday reopen of Marc's SSH access to this PC, unless Hugues is using it.
#
# Task `HermesTunnelReopen` (SYSTEM, Mon-Fri 09:00, highest) runs this script:
#
#   1. asks `HermesPresenceIdle` (task inside the logged-on session) how long the
#      keyboard/mouse have been idle;
#   2. if the machine has been idle for at least -IdleThresholdSeconds, re-enables
#      and starts the tunnel task, then waits for the ssh client to appear;
#   3. if Hugues touched the machine inside that window, it does nothing and says so.
#
# It only ever touches the SSH tunnel task. The local LLM and the shared desktop
# (HermesLLM, HermesVnc*) are left alone: this is not the Coupe-circuit, it does
# not hand the GPU or the screen to Marc every morning.
#
# Nothing runs when no interactive session is logged on: the probe task cannot
# start then, which is also the proof that nobody is sitting in front of it.
#
# Output: reopen.log (rotated at 1 MB) and last-run.json (last decision), both
# next to this script. -DryRun decides and logs without touching any task.

param(
    [int]$IdleThresholdSeconds = 900,
    [int]$ProbeTimeoutSeconds = 25,
    [int]$StartTimeoutSeconds = 40,
    [string]$TunnelTask = 'HermesTunnel',
    [string]$TunnelKey = 'windows-tunnel_ed25519',
    [string]$ProbeTask = 'HermesPresenceIdle',
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'

$root = $PSScriptRoot
$logPath = Join-Path $root 'reopen.log'
$presencePath = Join-Path $root 'presence.json'
$statePath = Join-Path $root 'last-run.json'

function Write-Log {
    param([string]$Message)
    $line = ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
    try {
        if (Test-Path $logPath) {
            if ((Get-Item $logPath).Length -gt 1048576) { Remove-Item $logPath -Force }
        }
        Add-Content -Path $logPath -Value $line -Encoding UTF8
    } catch { }
    Write-Output $line
}

function Get-TunnelClients {
    @(Get-CimInstance Win32_Process -Filter "Name='ssh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -match [regex]::Escape($tunnelKey) })
}

function Get-ConsoleSession {
    # For the log only: who is logged on and whether the screen is locked.
    $list = @()
    try {
        $list = @(Get-CimInstance Win32_Process -Filter "Name='LogonUI.exe'" -ErrorAction SilentlyContinue)
    } catch { }
    $locked = ($list.Count -gt 0)
    $user = $null
    try { $user = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName } catch { }
    [pscustomobject]@{ User = $user; Locked = $locked }
}

function Invoke-PresenceProbe {
    Remove-Item $presencePath -Force -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds($ProbeTimeoutSeconds)
    try {
        Start-ScheduledTask -TaskName $ProbeTask -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ ok = $false; error = "probe task not started: $($_.Exception.Message)" }
    }
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        if (Test-Path $presencePath) {
            try {
                # The probe may still be writing: retry the parse until it holds.
                $data = (Get-Content $presencePath -Raw -ErrorAction Stop) | ConvertFrom-Json -ErrorAction Stop
            } catch { continue }
            if ($null -ne $data.idle_seconds) {
                return [pscustomobject]@{ ok = $true; idle_seconds = [int]$data.idle_seconds; user = $data.user; at = $data.at; session_id = $data.session_id }
            }
        }
    }
    return [pscustomobject]@{ ok = $false; error = "no answer from $ProbeTask within ${ProbeTimeoutSeconds}s" }
}

function Enable-TunnelTask {
    param([string]$Name)
    try {
        Enable-ScheduledTask -TaskName $Name -ErrorAction Stop | Out-Null
        Write-Log "task $Name enabled"
        return $true
    } catch {
        Write-Log "task $Name could not be enabled: $($_.Exception.Message)"
        return $false
    }
}

function Start-TunnelTask {
    param([string]$Name)
    $before = $null
    try { $before = (Get-ScheduledTaskInfo -TaskName $Name -ErrorAction Stop).LastRunTime } catch { }
    try {
        Start-ScheduledTask -TaskName $Name -ErrorAction Stop
        Write-Log "task $Name started"
    } catch {
        Write-Log "task $Name could not be started: $($_.Exception.Message)"
        return $false
    }
    $deadline = (Get-Date).AddSeconds($StartTimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if ((Get-TunnelClients).Count -gt 0) { return $true }
        if ($Name -ne 'HermesTunnel') {
            try {
                $info = Get-ScheduledTaskInfo -TaskName $Name -ErrorAction Stop
                if ($before -and $info.LastRunTime -gt $before -and $info.LastTaskResult -eq 0) { return $true }
            } catch { }
        }
    }
    return $false
}

# ---------------------------------------------------------------- decision --

$result = [ordered]@{
    at          = (Get-Date).ToString('o')
    day         = (Get-Date).DayOfWeek.ToString()
    session     = $null
    presence    = $null
    tunnel      = $null
    decision    = ''
    actions     = @()
    dry_run     = [bool]$DryRun
}

Write-Log '--- run start'

$console = Get-ConsoleSession
$result.session = @{ user = $console.User; locked = $console.Locked }
Write-Log ("console user={0} locked={1}" -f $console.User, $console.Locked)

$clients = @(Get-TunnelClients)
$result.tunnel = @{ clients = $clients.Count }
Write-Log ("tunnel ssh clients before: {0}" -f $clients.Count)

$probe = Invoke-PresenceProbe
if ($probe.ok) {
    $result.presence = @{ idle_seconds = $probe.idle_seconds; user = $probe.user; at = $probe.at; session_id = $probe.session_id }
    Write-Log ("presence: idle {0}s (threshold {1}s) user={2}" -f $probe.idle_seconds, $IdleThresholdSeconds, $probe.user)
} else {
    $result.presence = @{ ok = $false; error = $probe.error }
    Write-Log ("presence: unavailable ({0})" -f $probe.error)
}

if ($clients.Count -gt 0) {
    $result.decision = 'already-open'
    Write-Log 'decision: already-open (nothing to do)'
    if (-not $DryRun) {
        Enable-TunnelTask -Name $TunnelTask | Out-Null
        $result.actions += "enable $TunnelTask"
    }
} elseif ($probe.ok -and $probe.idle_seconds -lt $IdleThresholdSeconds) {
    $result.decision = 'skipped-in-use'
    Write-Log ("decision: skipped-in-use (last input {0}s ago)" -f $probe.idle_seconds)
} elseif (-not $probe.ok) {
    # No interactive session: nobody is sitting in front of the machine.
    $result.decision = 'reopen-no-session'
    Write-Log 'decision: reopen-no-session (no interactive session answered)'
    if (-not $DryRun) {
        Enable-TunnelTask -Name $TunnelTask | Out-Null
        $result.actions += "enable $TunnelTask"
        if (Start-TunnelTask -Name $TunnelTask) {
            $result.decision = 'reopened'
            $result.actions += "start $TunnelTask"
            Write-Log 'result: tunnel client up'
        } else {
            $result.decision = 'start-failed'
            $result.actions += "start $TunnelTask (not confirmed)"
            Write-Log "result: no tunnel client within ${StartTimeoutSeconds}s"
        }
    }
} else {
    $result.decision = 'reopen-idle'
    Write-Log 'decision: reopen-idle (machine idle, nobody at the keyboard)'
    if (-not $DryRun) {
        Enable-TunnelTask -Name $TunnelTask | Out-Null
        $result.actions += "enable $TunnelTask"
        if (Start-TunnelTask -Name $TunnelTask) {
            $result.decision = 'reopened'
            $result.actions += "start $TunnelTask"
            Write-Log 'result: tunnel client up'
        } else {
            $result.decision = 'start-failed'
            $result.actions += "start $TunnelTask (not confirmed)"
            Write-Log "result: no tunnel client within ${StartTimeoutSeconds}s"
        }
    }
}

$result.after = @{ clients = @(Get-TunnelClients).Count; task_state = ([string](Get-ScheduledTask -TaskName $TunnelTask -ErrorAction SilentlyContinue).State) }
try { ($result | ConvertTo-Json -Depth 5) | Set-Content -Path $statePath -Encoding UTF8 } catch { }
Write-Log ("--- run end decision={0} clients={1}" -f $result.decision, $result.after.clients)
