# Declared state of the Windows test VM (guest side).
#
# Rendered by services.winvm.guest (modules/nixos/winvm/guest.nix), which injects
# the declared block below (user, ports, URLs, ssh keys, generation) at the
# marker line further down. Keep that marker string unique: the build replaces
# every occurrence.
# The NixOS module owns this file. Three ways to run it, all with the same text:
#
#   * `winvm-provision` on the laptop: pushes it into the running guest over ssh,
#     fed on stdin with the admin password (never on a command line, never in
#     the nix store);
#   * the same command from a systemd timer, so a manual poke inside Windows
#     cannot drift;
#   * autounattend.xml at first logon of a fresh install (the seed ISO built by
#     `winvm-seed` carries this exact script).
#
# Everything here is ASSERTED, not merely created: each block compares the guest
# to the declaration and only writes what differs, so re-running is the repair
# path and its output says what moved.

param([string]$Password = "")

$ErrorActionPreference = "Stop"
# Downloads otherwise stream CLIXML progress records into the caller's stdout,
# which is the provisioning log.
$ProgressPreference = "SilentlyContinue"

# @@WINVM-DECLARED@@

$steps = New-Object System.Collections.Generic.List[string]
$reboot = $false
$restartNeeded = $false

function Step([string]$m) { [void]$steps.Add($m); Write-Output ("  + " + $m) }
function Info([string]$m) { Write-Output ("  . " + $m) }

function Get-RegValue([string]$Path, [string]$Name) {
  $p = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
  if ($null -eq $p) { return $null }
  return $p.$Name
}

function Ensure-Reg([string]$Path, [string]$Name, [string]$Value, [string]$Type = "String") {
  $cur = Get-RegValue $Path $Name
  if ("$cur" -ne "$Value") {
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
    Step ("registry " + $Path.Split('\')[-1] + "\" + $Name + " = " + $Value + " (was '" + $cur + "')")
  }
}

# --- 0. context -------------------------------------------------------------
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw "provisioning must run elevated (current user: " + $id.Name + ")"
}
Info ("guest " + $env:COMPUTERNAME + ", " + [Environment]::OSVersion.VersionString + ", as " + $id.Name)

# --- 1. admin account, password, autologin ----------------------------------
$account = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
if (-not $account) { throw "local account '" + $User + "' does not exist" }
if (-not $account.Enabled) {
  Enable-LocalUser -Name $User
  Step ("enabled local account " + $User)
}

$admins = @()
try {
  $admins = Get-LocalGroupMember -Group "Administrators" -ErrorAction Stop |
    ForEach-Object { $_.Name.Split('\')[-1] }
} catch {}
if ($admins -notcontains $User) {
  Add-LocalGroupMember -Group "Administrators" -Member $User
  Step ($User + " added to Administrators")
}

# One source of truth for the password: the declared file. When the account's
# password is not the declared one, set it, so autologin below cannot be a lie.
if ($Password.Length -gt 0) {
  $pwOk = $false
  try {
    Add-Type -AssemblyName System.DirectoryServices.AccountManagement
    $ctx = New-Object System.DirectoryServices.AccountManagement.PrincipalContext('Machine')
    $pwOk = $ctx.ValidateCredentials($User, $Password)
    $ctx.Dispose()
  } catch {
    Info ("password check unavailable (" + $_.Exception.Message + "), setting it")
  }
  if (-not $pwOk) {
    Set-LocalUser -Name $User -Password (ConvertTo-SecureString $Password -AsPlainText -Force)
    Step ("admin password of " + $User + " reset to the declared one")
  } else {
    Info ("admin password of " + $User + " already matches the declared one")
  }
}

# Autologin: AutoAdminLogon + user + domain + password, and NO AutoLogonCount
# (a leftover count stops the autologin after N logons - the usual reason a
# guest comes back on the lock screen).
$winlogon = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"
Ensure-Reg $winlogon "AutoAdminLogon" "1"
Ensure-Reg $winlogon "DefaultUserName" $User
Ensure-Reg $winlogon "DefaultDomainName" $env:COMPUTERNAME
if ($Password.Length -gt 0) {
  $cur = Get-RegValue $winlogon "DefaultPassword"
  if ("$cur" -ne $Password) {
    New-ItemProperty -Path $winlogon -Name "DefaultPassword" -Value $Password -PropertyType String -Force | Out-Null
    Step "registry Winlogon\DefaultPassword set (autologin secret)"
  }
}
if ($null -ne (Get-RegValue $winlogon "AutoLogonCount")) {
  Remove-ItemProperty -Path $winlogon -Name "AutoLogonCount"
  Step "removed Winlogon\AutoLogonCount (unlimited autologin)"
}

# --- 2. elevation without a UAC dialog --------------------------------------
$systemPolicy = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System"
if ("$(Get-RegValue $systemPolicy 'EnableLUA')" -ne "0") {
  Ensure-Reg $systemPolicy "EnableLUA" 0 "DWord"
  $reboot = $true
}

# Scripts must run (the provisioning path itself is a .ps1). Setting the policy
# can be refused with a bare "Security error." on a box where something else
# controls that key, so a refusal is reported and does not stop the run: every
# path of this module calls powershell with -ExecutionPolicy Bypass or
# -EncodedCommand, neither of which reads this policy.
if ((Get-ExecutionPolicy -Scope LocalMachine) -notin @("RemoteSigned", "Unrestricted", "Bypass")) {
  try {
    Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy RemoteSigned -Force
    Step "execution policy (LocalMachine) = RemoteSigned"
  } catch {
    Info ("execution policy left as-is (" + $_.Exception.Message.Trim() + ")")
  }
}

# --- 3. OpenSSH server ------------------------------------------------------
$sshdExe = Join-Path $InstallDir "sshd.exe"
if (-not (Test-Path $sshdExe)) {
  Info ("OpenSSH server missing, installing from " + $OpenSshUrl)
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $zip = Join-Path $env:TEMP "OpenSSH-Win64.zip"
  Invoke-WebRequest -Uri $OpenSshUrl -OutFile $zip -UseBasicParsing
  Expand-Archive -Path $zip -DestinationPath "C:\" -Force
  if (-not (Test-Path $sshdExe)) { throw ("archive did not unpack to " + $InstallDir) }
  & (Join-Path $InstallDir "install-sshd.ps1") | Out-Null
  Step ("OpenSSH server installed in " + $InstallDir)
}

$svc = Get-Service sshd -ErrorAction SilentlyContinue
if (-not $svc) { throw "sshd service is not registered" }
if ($svc.StartType -ne "Automatic") {
  Set-Service -Name sshd -StartupType Automatic
  Step "sshd startup = automatic"
}
if ((Get-Service sshd).Status -ne "Running") {
  Start-Service sshd
  Step "sshd started"
}

# sshd hands the session a PowerShell, not cmd.
Ensure-Reg "HKLM:\SOFTWARE\OpenSSH" "DefaultShell" "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"

# sshd_config: key auth only, and no `Match Group administrators` block. That
# block is why an admin account is checked against
# __PROGRAMDATA__/ssh/administrators_authorized_keys (empty -> publickey denied).
$cfg = @()
if (Test-Path $SshConfig) { $cfg = @(Get-Content -Path $SshConfig) }
$skipMatch = $false
$inManaged = $false
$kept = New-Object System.Collections.Generic.List[string]
foreach ($line in $cfg) {
  $t = $line.Trim()
  # Drop the previous managed block whole, its marker comments included: keeping
  # those comments is what made every run add a second, empty block on top.
  if ($t -like "# --- managed by services.winvm.guest*") { $inManaged = $true; continue }
  if ($inManaged) {
    if ($t -eq "# --- end managed ---") { $inManaged = $false }
    continue
  }
  if ($t -match '^(?i)match\s+group\s+administrators') { $skipMatch = $true; continue }
  if ($skipMatch) {
    if ($t -match '^(?i)authorizedkeysfile') { continue }
    if ($t -eq "" -or $t.StartsWith("#")) { continue }
    $skipMatch = $false
  }
  $kw = ($t -split '\s+')[0].ToLower()
  if ($kw -in @("pubkeyauthentication", "passwordauthentication", "permitemptypasswords", "authorizedkeysfile", "loglevel", "syslogfacility")) { continue }
  [void]$kept.Add($line)
}
$managed = @(
  "# --- managed by services.winvm.guest (nixos), first match wins: do not edit ---",
  "PubkeyAuthentication yes",
  "PasswordAuthentication no",
  "PermitEmptyPasswords no",
  "# Failed authentications must reach the OpenSSH/Operational log to be diagnosable.",
  "LogLevel INFO",
  "# One declared key file per account: independent of the profile directory, so a",
  "# standard user that has never logged on interactively still authenticates.",
  "AuthorizedKeysFile __PROGRAMDATA__/ssh/keys/%u",
  "# A preauth child that never finishes (half-open probe, client that hangs up",
  "# mid-handshake) holds a slot for 120s by default; ten of them and sshd stops",
  "# answering at all, which reads as a dead guest. Drop them fast, allow more.",
  "LoginGraceTime 30",
  "MaxStartups 100:30:200",
  "# --- end managed ---"
)
$newCfg = $managed + $kept
if (($newCfg -join "`n") -ne ($cfg -join "`n")) {
  New-Item -ItemType Directory -Force -Path (Split-Path $SshConfig) | Out-Null
  [IO.File]::WriteAllLines($SshConfig, $newCfg)
  Step ("sshd_config rewritten (" + $cfg.Count + " -> " + $newCfg.Count + " lines, administrators match removed)")
  $restartNeeded = $true
}

# --- 4. unprivileged shell account ------------------------------------------
# The windows side of `ssh winvm` must not be an administrator: EnableLUA=0
# below makes every administrator token unfiltered, so an admin shell is a root
# shell. This account is a plain member of Users, password-less, key-only.
$shell = Get-LocalUser -Name $ShellUser -ErrorAction SilentlyContinue
if (-not $shell) {
  New-LocalUser -Name $ShellUser -NoPassword -AccountNeverExpires -Description "unprivileged shell (ssh)" | Out-Null
  Step ("created standard account " + $ShellUser + " (no password, key-only)")
} elseif (-not $shell.Enabled) {
  Enable-LocalUser -Name $ShellUser
  Step ("enabled standard account " + $ShellUser)
}
$adminMembers = @()
try {
  $adminMembers = Get-LocalGroupMember -Group "Administrators" -ErrorAction Stop | ForEach-Object { $_.Name.Split('\')[-1] }
} catch {}
if ($adminMembers -contains $ShellUser) {
  Remove-LocalGroupMember -Group "Administrators" -Member $ShellUser
  Step ($ShellUser + " removed from Administrators")
}
$userMembers = @()
try {
  $userMembers = Get-LocalGroupMember -Group "Users" -ErrorAction Stop | ForEach-Object { $_.Name.Split('\')[-1] }
} catch {}
if ($userMembers -notcontains $ShellUser) {
  Add-LocalGroupMember -Group "Users" -Member $ShellUser
  Step ($ShellUser + " added to Users")
}

# --- 5. authorized keys, one declared file per account ----------------------
$desired = @($DeclaredKeys | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" } | Sort-Object -Unique)
if ($desired.Count -eq 0) { throw "no services.winvm.guest.authorizedKeys declared" }
if (-not (Test-Path $KeysDir)) {
  New-Item -ItemType Directory -Force -Path $KeysDir | Out-Null
  Step ("created " + $KeysDir)
}
& icacls $KeysDir /inheritance:r /grant "Administrators:F" /grant "SYSTEM:F" | Out-Null
foreach ($entry in @(
    @{Name = $User; Keys = $desired},
    @{Name = $ShellUser; Keys = @($ShellUserKeys | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" } | Sort-Object -Unique)}
  )) {
  $file = Join-Path $KeysDir $entry.Name
  if ($entry.Keys.Count -eq 0) {
    Info ("no key declared for " + $entry.Name + ", no file written")
    continue
  }
  $current = @()
  if (Test-Path $file) { $current = @(Get-Content -Path $file | Where-Object { $_.Trim() -ne "" } | Sort-Object -Unique) }
  if (@(Compare-Object -ReferenceObject $entry.Keys -DifferenceObject $current).Count -gt 0) {
    Set-Content -Path $file -Value $entry.Keys -Encoding ascii
    Step ("keys rewritten for " + $entry.Name + ": " + $entry.Keys.Count + " key(s), " + $current.Count + " before")
  }
  # sshd refuses a key file any non-administrator can write.
  & icacls $file /inheritance:r /grant "Administrators:F" /grant "SYSTEM:F" | Out-Null
}

# --- 6. reachability: firewall rules and network category -------------------
function Ensure-PortRule([string]$Name, [int]$TcpPort, [string]$Label) {
  $rule = Get-NetFirewallRule -Name $Name -ErrorAction SilentlyContinue
  if (-not $rule) {
    New-NetFirewallRule -Name $Name -DisplayName $Label -Direction Inbound -Protocol TCP `
      -LocalPort $TcpPort -Action Allow -Profile Any -Enabled True | Out-Null
    Step ("firewall rule " + $Name + " created (tcp/" + $TcpPort + ")")
  } elseif ($rule.Enabled -ne "True") {
    Enable-NetFirewallRule -Name $Name
    Step ("firewall rule " + $Name + " enabled")
  }
}
Ensure-PortRule "winvm-sshd" $Port "winvm ssh (declared)"
Ensure-PortRule "winvm-rdp" $RdpPort "winvm rdp (declared)"

# A *disabled* profile is what makes host -> guest ssh time out with nothing in
# sshd's log; keep the profiles on and let the rules above carry the traffic.
foreach ($p in @("Domain", "Private", "Public")) {
  $prof = Get-NetFirewallProfile -Name $p -ErrorAction SilentlyContinue
  if ($prof -and -not $prof.Enabled) {
    Set-NetFirewallProfile -Name $p -Enabled True
    Step ("firewall profile " + $p + " enabled")
  }
}

# slirp hands the guest a "Public" network on every boot; RDP/ssh rules are per
# profile, so pin the category instead of disabling the firewall.
Get-NetConnectionProfile | Where-Object { $_.NetworkCategory -ne "Private" } | ForEach-Object {
  Set-NetConnectionProfile -InterfaceIndex $_.InterfaceIndex -NetworkCategory Private
  Step ("network '" + $_.Name + "' set to Private")
}

# --- 7. power and clock -----------------------------------------------------
$power = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Power" -Name HibernateEnabled -ErrorAction SilentlyContinue
if ($power -and $power.HibernateEnabled -ne 0) {
  & powercfg /hibernate off | Out-Null
  Step "hibernate disabled (smaller qcow2, no resume lock screen)"
}
& powercfg /change standby-timeout-ac 0 | Out-Null
& powercfg /change monitor-timeout-ac 0 | Out-Null
& powercfg /change disk-timeout-ac 0 | Out-Null
# The guest clock drifts when the host is throttled; RDP and TLS both dislike it.
& w32tm /resync | Out-Null

# --- 8. runtimes ------------------------------------------------------------
if ($PythonUrl -ne "") {
  $py = Get-Command python.exe -ErrorAction SilentlyContinue
  if (-not $py) {
    Info ("installing Python from " + $PythonUrl)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $exe = Join-Path $env:TEMP "python-installer.exe"
    Invoke-WebRequest -Uri $PythonUrl -OutFile $exe -UseBasicParsing
    Start-Process -FilePath $exe -Wait -ArgumentList "/quiet", "InstallAllUsers=0", "PrependPath=1", "Include_pip=1"
    $py = Get-Command python.exe -ErrorAction SilentlyContinue
    if (-not $py) { throw "python installer ran but python.exe is still missing" }
    Step ("python installed: " + $py.Source)
  } else {
    Info ("python present: " + $py.Source)
  }
}

# --- 8b. every account must be able to run the interpreter -------------------
# The python installer runs per user, so python.exe and the console scripts
# (btsh.exe) sit in hermes' profile. Windows gives other accounts nothing
# there, not even traverse, and a standard ssh session then answers
# "btsh : The term 'btsh' is not recognized" even though the machine PATH
# already lists the Scripts directory. Grant Users traverse on the profile root
# and read+execute on the interpreter tree. SIDs, not names: "Users" is
# localized on a fr-* image.
function Test-Granted([string]$path, [string]$sid, [Security.AccessControl.FileSystemRights]$right) {
  foreach ($ace in (Get-Acl $path).Access) {
    $value = $ace.IdentityReference.Value
    try { $value = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch {}
    if ($value -eq $sid -and (($ace.FileSystemRights -band $right) -eq $right)) { return $true }
  }
  return $false
}
$usersSid = "S-1-5-32-545"
$pyRoot = Join-Path $UserHome "AppData\Local\Programs\Python"
if (Test-Path $pyRoot) {
  if (-not (Test-Granted $UserHome $usersSid ([Security.AccessControl.FileSystemRights]::Traverse))) {
    & icacls.exe $UserHome /grant ("*" + $usersSid + ":(X)") | Out-Null
    if ($LASTEXITCODE -eq 0) { Step "Users may traverse the profile root (so scripts inside it are reachable)" }
    else { Info ("profile traverse grant exited " + $LASTEXITCODE) }
  }
  if (-not (Test-Granted $pyRoot $usersSid ([Security.AccessControl.FileSystemRights]::ReadAndExecute))) {
    & icacls.exe $pyRoot /grant ("*" + $usersSid + ":(OI)(CI)(RX)") /T /C /Q | Out-Null
    if ($LASTEXITCODE -eq 0) { Step "Users may read and execute the python tree (btsh reachable from a standard session)" }
    else { Info ("interpreter grant exited " + $LASTEXITCODE) }
  }
}

# --- 9. desktop: a shell opened by hand fills the screen ---------------------
# The guest's display is the whole qemu window, so a Windows Terminal floating
# in the middle of it wastes the space one has to type in. launchMode is read
# for every NEW window; an already open one keeps its size until reopened.
$wtLocal = Join-Path $UserHome "AppData\Local\Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState"
$wtSettings = Join-Path $wtLocal "settings.json"
if (Test-Path $wtLocal) {
  $wt = $null
  if (Test-Path $wtSettings) {
    try { $wt = Get-Content $wtSettings -Raw | ConvertFrom-Json } catch { Info "terminal settings.json unreadable, rewriting it" }
  }
  if ($null -eq $wt) { $wt = [pscustomobject]@{} }
  if ("$($wt.launchMode)" -ne "maximized") {
    $wt | Add-Member -NotePropertyName launchMode -NotePropertyValue "maximized" -Force
    $wt | ConvertTo-Json -Depth 32 | Set-Content -Path $wtSettings -Encoding utf8
    Step "Windows Terminal launchMode = maximized"
  } else {
    Info "Windows Terminal already opens maximized"
  }
}

# --- 9b. multiplexer --------------------------------------------------------
# zellij, not tmux: it ships a native Windows binary, so a session keeps the
# Windows shell this VM exists for (btsh is a Windows console script) instead of
# dropping into WSL, and several ssh clients can attach to the same session.
if ($ZellijUrl -ne "") {
  $binDir = Join-Path $MarkerDir "bin"
  $zellijExe = Join-Path $binDir "zellij.exe"
  if (-not (Test-Path $zellijExe)) {
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    $zip = Join-Path $env:TEMP "zellij.zip"
    Info ("installing zellij from " + $ZellijUrl)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $ZellijUrl -OutFile $zip -UseBasicParsing
    Expand-Archive -Path $zip -DestinationPath $binDir -Force
    Remove-Item $zip -Force
    Step "zellij installed in C:\ProgramData\hermes\bin"
  } else {
    Info "zellij present"
  }
  # Same trap as the python tree: a directory created by hermes is unreadable to
  # a standard session, and the machine PATH entry alone then resolves nothing.
  & icacls.exe $binDir /grant ("*S-1-5-32-545:(OI)(CI)(RX)") /T /C /Q | Out-Null
  $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
  $parts = @($machinePath -split ";" | Where-Object { $_ -ne "" })
  if ($parts -notcontains $binDir) {
    [Environment]::SetEnvironmentVariable("Path", (($parts + $binDir) -join ";"), "Machine")
    Step ("machine PATH += " + $binDir)
  }
}

# --- 9c. an interactive session lands in the shared zellij session ----------
# Declaring zellij as the shell itself (sshd DefaultShell / ForceCommand) would
# also capture `ssh windows <command>`, which the agent relies on. The profile
# runs in both cases, so it attaches only when the shell was started with no
# arguments - that is an interactive request; an exec request arrives as "-c".
$shellHome = Join-Path "C:\Users" $ShellUser
$profileDir = Join-Path $shellHome "Documents\WindowsPowerShell"
$profileFile = Join-Path $profileDir "Microsoft.PowerShell_profile.ps1"
$profileBody = @'
# Interactive sessions land in the shared zellij session so a dropped client
# loses nothing and several clients share the same screen. Exec requests
# (`ssh windows whoami`) arrive as "powershell -c ..." and must stay plain.
if (-not $env:ZELLIJ -and ([Environment]::GetCommandLineArgs().Count -eq 1)) {
  zellij attach --create main
}
'@
if ($ZellijUrl -ne "") {
  New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
  $existingProfile = ""
  if (Test-Path $profileFile) {
    # Compare with line endings normalized: Set-Content writes CRLF, the here
    # string has LF, and a byte comparison would rewrite the file every run.
    $existingProfile = ((Get-Content $profileFile -Raw) -replace "`r`n", "`n").TrimEnd()
  }
  if ($existingProfile -ne $profileBody.TrimEnd()) {
    Set-Content -Path $profileFile -Value $profileBody -Encoding ascii
    Step ("shell profile of " + $ShellUser + " attaches to the zellij session 'main'")
  } else {
    Info "shell profile already attaches to zellij"
  }
}

# --- 9d. tailnet client -----------------------------------------------------
# Installed here, enrolled by the launcher: the preauth key is a secret and must
# not travel through the store or this script. The MSI policy pins the controller
# so the client can never fall back to Tailscale Inc., and TS_UNATTENDEDMODE
# keeps the node up before any interactive login.
if ($TailscaleMsiUrl -ne "") {
  $tsExe = "C:\Program Files\Tailscale\tailscale.exe"
  if (-not (Test-Path $tsExe)) {
    $msi = Join-Path $env:TEMP "tailscale-setup-amd64.msi"
    Info ("installing the tailnet client from " + $TailscaleMsiUrl)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $TailscaleMsiUrl -OutFile $msi -UseBasicParsing
    $status = (Get-AuthenticodeSignature $msi).Status
    if ($status -ne "Valid") { throw ("tailnet installer signature is " + $status) }
    $proc = Start-Process msiexec.exe -Wait -PassThru -ArgumentList @(
      "/i", $msi, "/qn", "/norestart",
      "TS_UNATTENDEDMODE=always",
      "TS_LOGINURL=$TailscaleLoginUrl",
      "TS_ENABLEDNS=never",
      "TS_ADVERTISEEXITNODE=never",
      "TS_NOLAUNCH=1")
    Step ("tailnet client installed (msiexec " + $proc.ExitCode + ")")
    Remove-Item $msi -Force
  } else {
    $installed = (Get-Item $tsExe).VersionInfo.FileVersion
    Info ("tailnet client present (" + $installed + ")")
  }
  $policy = Get-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Tailscale" -ErrorAction SilentlyContinue
  if ($policy -and $policy.LoginURL) {
    Info ("controller pinned: " + $policy.LoginURL)
  } else {
    Info "controller policy missing: the client would use Tailscale Inc"
  }
}

# --- 10. python console scripts on the MACHINE path -------------------------
# sshd hands a session the machine PATH only, so a console script installed per
# user (btsh.exe in ...\Python313\Scripts) is invisible to `ssh winvm btsh`
# while an interactive shell finds it. Append what the installer created.
$pyRoot = Join-Path $UserHome "AppData\Local\Programs\Python"
if (Test-Path $pyRoot) {
  $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
  $parts = @($machinePath -split ";" | Where-Object { $_ -ne "" })
  $add = @()
  foreach ($dir in @(Get-ChildItem $pyRoot -Directory -ErrorAction SilentlyContinue)) {
    foreach ($cand in @($dir.FullName, (Join-Path $dir.FullName "Scripts"))) {
      if ((Test-Path $cand) -and ($parts -notcontains $cand)) { $add += $cand }
    }
  }
  if ($add.Count -gt 0) {
    [Environment]::SetEnvironmentVariable("Path", (($parts + $add) -join ";"), "Machine")
    Step ("machine PATH += " + ($add -join ", "))
  } else {
    Info "python already on the machine PATH"
  }
}

# --- 11. marker (read back by winvm-provision) ------------------------------
# The launcher owns the restart: it registers a short-lived SYSTEM task, because
# stopping sshd from this very session would kill it before the start half runs.
# All this script does is leave the flag it reads.
if ($restartNeeded) {
  New-Item -ItemType File -Force -Path $RestartFlag | Out-Null
}

# NOT $marker: variable names are case-insensitive, and $Marker above is the
# file path - assigning $marker silently replaced the path with this object, so
# Set-Content wrote nowhere and every run reported a missing generation.
$markerData = [ordered]@{
  generation      = $Generation
  applied         = (Get-Date).ToString("o")
  host            = $env:COMPUTERNAME
  user            = $User
  keys            = @($desired)
  changes         = @($steps)
  reboot_required = $reboot
}
New-Item -ItemType Directory -Force -Path $MarkerDir | Out-Null
$markerData | ConvertTo-Json -Depth 4 | Set-Content -Path $Marker -Encoding utf8

Write-Output ""
if ($steps.Count -eq 0) {
  Write-Output ("guest already conforms to generation " + $Generation)
} else {
  Write-Output ("guest converged to generation " + $Generation + " (" + $steps.Count + " change(s))")
}
if ($reboot) {
  Write-Output "note: a reboot is required for EnableLUA=0 (UAC) to take effect"
}
