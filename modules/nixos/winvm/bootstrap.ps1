# Entry point of `winvm-provision` on the guest side.
#
# Passed to powershell.exe with -EncodedCommand (UTF-16LE base64 computed by the
# launcher), so no quoting layer - ssh, cmd, PowerShell - ever re-parses it.
#
# The payload is scp'd next to this script's home beforehand: line 1 is the admin
# password, the rest is base64 of the declared provision script. It used to come
# on stdin, but a Windows sshd that fails to propagate EOF leaves
# [Console]::In.ReadToEnd() waiting forever, so the launcher hung long after the
# work was done. A file has no such failure mode.
# The script is staged in C:\ProgramData\hermes and run from there, so PowerShell
# gets a real file (works on every execution policy after the process bypass).

Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force

$payload = Join-Path $env:USERPROFILE "winvm-payload.b64"
if (-not (Test-Path $payload)) {
  throw "payload missing: the launcher must scp winvm-payload.b64 into the home of $env:USERNAME first"
}
$raw = [IO.File]::ReadAllText($payload)
Remove-Item $payload -Force
$cut = $raw.IndexOf("`n")
if ($cut -lt 0) { throw "the payload must carry the password on line 1 and the script after it" }
$pw = $raw.Substring(0, $cut)
$b64 = $raw.Substring($cut + 1).Trim()

$dir = "C:\ProgramData\hermes"
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$path = Join-Path $dir "provision.ps1"
[IO.File]::WriteAllBytes($path, [Convert]::FromBase64String($b64))

try {
  & $path -Password $pw
  exit 0
} catch {
  Write-Output ("provision failed: " + $_.Exception.Message)
  exit 1
}
