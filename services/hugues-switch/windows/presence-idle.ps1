# Presence probe: last keyboard/mouse input of the logged-on session.
#
# Runs INSIDE Hugues's interactive session, started on demand by the task
# `HermesPresenceIdle` (principal: hugue, interactive, highest). It must run there:
# GetLastInputInfo is session-scoped, and the cross-session API
# (WTSSessionInfoEx.LastInputTime) is measured as permanently 0 on this box.
#
# Writes presence.json, which `hermes-tunnel-reopen.ps1` reads. The caller deletes
# the file before starting the task, so its existence means "this run answered".

$src = @'
using System;
using System.Runtime.InteropServices;

public class HermesIdle
{
    [StructLayout(LayoutKind.Sequential)]
    private struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

    [DllImport("user32.dll")]
    private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

    [DllImport("kernel32.dll")]
    private static extern uint GetTickCount();

    public static long Seconds()
    {
        LASTINPUTINFO l = new LASTINPUTINFO();
        l.cbSize = (uint)Marshal.SizeOf(l);
        if (!GetLastInputInfo(ref l)) return -1;
        uint idleMs = GetTickCount() - l.dwTime;
        return (long)(idleMs / 1000);
    }
}
'@

$ErrorActionPreference = 'Stop'
$out = Join-Path $PSScriptRoot 'presence.json'

Add-Type -TypeDefinition $src -Language CSharp

$payload = [ordered]@{
    ok           = $true
    idle_seconds = [HermesIdle]::Seconds()
    session_id   = (Get-Process -Id $PID).SessionId
    user         = ('{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME)
    at           = (Get-Date).ToString('o')
}

($payload | ConvertTo-Json) | Set-Content -Path $out -Encoding UTF8
