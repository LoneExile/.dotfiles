# apply.ps1 -Bundle DIR [-Check]: the Windows half of win-sync (hosts/windows/win-sync.sh). The Mac renders the
# bundle (hosts/windows/win-render.py), copies it here and runs this script over SSH as the user it sets up.
# Windows PowerShell 5.1, ASCII only (5.1 reads a script without a byte order mark as ANSI).
#
# In order, each step changing only what differs and printing one line per item (ok, changed, kept, drift, error):
#   winget   install the missing packages of winget.txt (never upgrades or removes one)
#   files    install files.tsv: SRC (in the bundle) -> DEST (~ is %USERPROFILE%, %APPDATA% is %APPDATA%), the
#            way home/linux/writable-copy.sh does on the VMs: a missing DEST is installed; a DEST edited here
#            stays while the repo copy is the one installed last time (a stamp in %LOCALAPPDATA%\dotfiles
#            records that); when the repo copy changes, an edited DEST is kept as DEST.dotfiles-backup and
#            replaced. Mode secret also makes DEST (and its backup) readable by this user and SYSTEM only.
#   tern     add the missing lines of tern-hosts.txt to Tern's host list, and pin the host keys of
#            tern-pins.txt (tern remote trust) that its known_hosts does not hold yet
#   skills   mirror each skill of skills.txt into ~/.omp/agent/skills/<name> (robocopy /MIR); nothing else in
#            that directory is touched
#   plugins  bun install --frozen-lockfile in ~/.omp/plugins when the manifests' hash (plugins.sha256) differs
#            from the last install's, or node_modules is missing
#   wsl      only with wsl.json in the bundle: the GPU driver version (drift only, never installed); WSL itself
#            (>= 2.4.4: VirtualMachinePlatform and the pinned MSI, hash checked here; a reboot is never done: it
#            is reported and the step stops); the pinned distro image imported when no distro of that name
#            exists (a distro that exists is kept, never imported over or started; the import records the
#            distro's Lxss GUID in %LOCALAPPDATA%\dotfiles\wsl-<distro>.guid). The distro is "owned" when this
#            run imported it or its GUID is the recorded one (under -Check also when it is absent, so that a
#            fresh host reports the missing task and rules as drift). Only for an owned distro: the per-user
#            at-logon task dotfiles-wsl-start; the Hyper-V firewall rules dotfiles-wsl-* for the allowed
#            subnets (none when "allow" is empty: an error line); wsl-payload/ (root's authorized_keys, the
#            source of the committed tree and, when its commit differs from /var/lib/dotfiles/src.rev, the
#            nixos-rebuild of it; hindsight.env, llm.env and the skills for lex); and, after an activation or
#            a changed llm.env, the restart of lex's llama-swap user unit. For any other distro the task, the
#            rules and the payloads each print one kept line and change nothing (an existing task or rule is
#            never removed). ~/.wslconfig comes through files.tsv. Nothing is removed (but the hindsight.env
#            this sync wrote, once the host has no Hindsight entry). Terminating the distro is the one
#            stop it does (after the first activation).
# -Check changes nothing and prints drift for what the sync would change.
# Exit 0, or 1 on an error, and with -Check on any drift.
param(
  [Parameter(Mandatory = $true)][string]$Bundle,
  [switch]$Check
)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$script:wslReady = $false
# 'owned' | 'absent' | 'foreign': set by Sync-WslDistro, read by the task, firewall and activation steps.
$script:wslOwner = 'foreign'
$script:counts = @{ ok = 0; changed = 0; kept = 0; drift = 0; error = 0 }
$state = Join-Path $env:LOCALAPPDATA 'dotfiles'
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$system = 'S-1-5-18'

function Say([string]$kind, [string]$msg) {
  Write-Output ('{0}: {1}' -f $kind, $msg)
  $script:counts[$kind]++
}

# Run a native program: its exit code and its output (stdout and stderr) as text. PowerShell 5.1 turns a native
# program's stderr into error records, which 'Stop' throws on, so this runs under 'Continue'.
function Run-Native([string]$exe, [string[]]$argv) {
  $old = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $out = & $exe @argv 2>&1 | ForEach-Object { "$_" } | Out-String
    return @{ Code = $LASTEXITCODE; Output = $out.Trim() }
  } finally {
    $ErrorActionPreference = $old
  }
}

function Tail([string]$text) {
  $lines = @($text -split "`r?`n" | Where-Object { $_.Trim() })
  return ($lines | Select-Object -Last 3) -join ' / '
}

function Bundle-Lines([string]$file) {
  return @(Get-Content -LiteralPath (Join-Path $Bundle $file) | Where-Object { $_ })
}

function Hash([string]$path) {
  return (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant()
}

function Expand-Dest([string]$spec) {
  if ($spec.StartsWith('~/')) { return Join-Path $env:USERPROFILE ($spec.Substring(2) -replace '/', '\') }
  if ($spec.StartsWith('%APPDATA%/')) { return Join-Path $env:APPDATA ($spec.Substring(10) -replace '/', '\') }
  throw "unexpected destination $spec"
}

function Read-Stamp([string]$path) {
  if (Test-Path -LiteralPath $path) { return ([IO.File]::ReadAllText($path)).Trim() }
  return ''
}

function Write-Stamp([string]$path, [string]$value) {
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
  [IO.File]::WriteAllText($path, $value)
}

# True when only this user and SYSTEM have access to PATH, and it inherits nothing.
function Test-Locked([string]$path) {
  $acl = Get-Acl -LiteralPath $path
  if (-not $acl.AreAccessRulesProtected) { return $false }
  foreach ($rule in $acl.Access) {
    $sid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
    if ($sid -ne $me -and $sid -ne $system) { return $false }
  }
  return $true
}

function Lock-File([string]$path) {
  $r = Run-Native 'icacls.exe' @($path, '/setowner', "*$me")
  if ($r.Code -ne 0) { throw "icacls /setowner failed on ${path}: $(Tail $r.Output)" }
  $r = Run-Native 'icacls.exe' @($path, '/inheritance:r', '/grant:r', "*${me}:(F)", '/grant:r', "*${system}:(F)")
  if ($r.Code -ne 0) { throw "icacls failed on ${path}: $(Tail $r.Output)" }
}

function Sync-Winget {
  foreach ($id in Bundle-Lines 'winget.txt') {
    $r = Run-Native 'winget.exe' @('list', '--id', $id, '--exact', '--accept-source-agreements', '--disable-interactivity')
    if ($r.Code -eq 0) { Say 'ok' "winget: $id"; continue }
    if ($Check) { Say 'drift' "winget: $id is not installed"; continue }
    $r = Run-Native 'winget.exe' @('install', '--id', $id, '--exact', '--source', 'winget', '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($r.Code -ne 0) { Say 'error' "winget: installing $id failed (exit $($r.Code)): $(Tail $r.Output)"; continue }
    Say 'changed' "winget: $id installed"
  }
  # The installers add to PATH in the registry only: read it again, so that the steps below find bun and node.
  $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
}

function Install-File([string]$mode, [string]$src, [string]$dest) {
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
  Copy-Item -LiteralPath $src -Destination $dest -Force
  if ($mode -eq 'secret') { Lock-File $dest }
}

function Sync-File([string]$mode, [string]$srcRel, [string]$spec) {
  $src = Join-Path $Bundle ($srcRel -replace '/', '\')
  $dest = Expand-Dest $spec
  $stamp = Join-Path $state ('writable-copy\' + ($dest -replace '[:\\/ ]', '_'))
  $want = Hash $src
  $recorded = Read-Stamp $stamp
  $have = ''
  if (Test-Path -LiteralPath $dest -PathType Leaf) { $have = Hash $dest }
  $leaf = Split-Path -Leaf $dest

  if ($have -eq $want) {
    if (-not $Check -and $recorded -ne $want) { Write-Stamp $stamp $want }
  } elseif ($have -eq '') {
    if ($Check) { Say 'drift' "$spec is missing"; return }
    Install-File $mode $src $dest
    Write-Stamp $stamp $want
    Say 'changed' "$spec installed"
    return
  } elseif ($recorded -eq $want) {
    Say 'kept' "$spec has a local edit, and the repo copy is the one installed last time: the edit stays"
  } else {
    if ($Check) { Say 'drift' "$spec differs from the repo copy"; return }
    if ($have -ne $recorded) {
      Copy-Item -LiteralPath $dest -Destination "$dest.dotfiles-backup" -Force
      if ($mode -eq 'secret') { Lock-File "$dest.dotfiles-backup" }
      Install-File $mode $src $dest
      Write-Stamp $stamp $want
      Say 'changed' "$spec replaced; the file it held is kept as $leaf.dotfiles-backup"
    } else {
      Install-File $mode $src $dest
      Write-Stamp $stamp $want
      Say 'changed' "$spec updated"
    }
    return
  }

  if ($mode -eq 'secret' -and -not (Test-Locked $dest)) {
    if ($Check) { Say 'drift' "$spec is readable by more than this user and SYSTEM"; return }
    Lock-File $dest
    Say 'changed' "$spec made readable by this user and SYSTEM only"
    return
  }
  if ($have -eq $want) { Say 'ok' $spec }
}

function Sync-Files {
  foreach ($row in Bundle-Lines 'files.tsv') {
    $mode, $src, $spec = $row -split "`t"
    try { Sync-File $mode $src $spec } catch { Say 'error' "${spec}: $($_.Exception.Message)" }
  }
}

function Sync-Tern {
  $dir = Join-Path $env:APPDATA 'Tern'
  $tern = Join-Path $env:LOCALAPPDATA 'Programs\Tern\tern.com'
  if (-not (Test-Path -LiteralPath $tern)) { Say 'error' "Tern is not installed ($tern is missing)"; return }

  $file = Join-Path $dir 'hosts'
  $want = Bundle-Lines 'tern-hosts.txt'
  $have = @()
  if (Test-Path -LiteralPath $file) { $have = @(Get-Content -LiteralPath $file) }
  $missing = @($want | Where-Object { $have -cnotcontains $_ })
  if ($missing.Count -eq 0) {
    Say 'ok' "Tern hosts: $($want.Count) listed"
  } elseif ($Check) {
    foreach ($m in $missing) { Say 'drift' "Tern hosts: $(($m -split "`t")[0]) is not listed" }
  } else {
    $text = ''
    if (-not (Test-Path -LiteralPath $file)) {
      New-Item -ItemType Directory -Force -Path $dir | Out-Null
      $text = "# Remote hosts Tern connects to: [user@]host[:port] or [user@]<endpoint id>, one per line,`n# optionally followed by a tab and the name Tern shows for it.`n"
    } elseif ((Get-Item -LiteralPath $file).Length -gt 0 -and -not ([IO.File]::ReadAllText($file).EndsWith("`n"))) {
      $text = "`n"
    }
    [IO.File]::AppendAllText($file, $text + (($missing -join "`n") + "`n"))
    foreach ($m in $missing) { Say 'changed' "Tern hosts: $(($m -split "`t")[0]) added" }
  }

  $known = Join-Path $dir 'known_hosts'
  $pinned = @()
  if (Test-Path -LiteralPath $known) { $pinned = @(Get-Content -LiteralPath $known) }
  foreach ($line in Bundle-Lines 'tern-pins.txt') {
    $hostPort, $fingerprint = $line -split ' ', 2
    if ($pinned -ccontains $line) { Say 'ok' "Tern host key of $hostPort pinned"; continue }
    if ($Check) { Say 'drift' "Tern host key of $hostPort is not pinned"; continue }
    $r = Run-Native $tern @('remote', 'trust', $hostPort, $fingerprint)
    if ($r.Code -ne 0) { Say 'error' "tern remote trust $hostPort failed: $(Tail $r.Output)"; continue }
    Say 'changed' "Tern host key of $hostPort pinned"
  }
}

function Sync-Skills {
  $root = Join-Path $env:USERPROFILE '.omp\agent\skills'
  $count = 0
  $differ = 0
  foreach ($name in Bundle-Lines 'skills.txt') {
    $argv = @((Join-Path $Bundle "skills\$name"), (Join-Path $root $name), '/MIR', '/R:1', '/W:1', '/NJH', '/NJS', '/NDL', '/NFL', '/NP')
    if ($Check) { $argv += '/L' }
    $r = Run-Native 'robocopy.exe' $argv
    if ($r.Code -ge 8) { Say 'error' "skill ${name}: robocopy failed (exit $($r.Code)): $(Tail $r.Output)"; continue }
    $count++
    if ($r.Code -gt 0) {
      $differ++
      if ($Check) { Say 'drift' "skill $name differs" } else { Say 'changed' "skill $name mirrored" }
    }
  }
  if ($differ -eq 0) { Say 'ok' "skills: $count mirrored into ~/.omp/agent/skills" }
}

function Sync-Plugins {
  $dir = Join-Path $env:USERPROFILE '.omp\plugins'
  $want = ([IO.File]::ReadAllText((Join-Path $Bundle 'plugins.sha256'))).Trim()
  $stamp = Join-Path $state 'omp-plugins.stamp'
  $modules = Test-Path -LiteralPath (Join-Path $dir 'node_modules')
  if ((Read-Stamp $stamp) -eq $want -and $modules) { Say 'ok' 'omp plugins installed'; return }
  if ($Check) { Say 'drift' 'omp plugins: the manifests changed since the last install, or node_modules is missing'; return }
  $bun = Get-Command bun.exe -ErrorAction SilentlyContinue
  if (-not $bun) { Say 'error' 'omp plugins: bun is not on PATH (winget Oven-sh.Bun)'; return }
  Push-Location $dir
  try { $r = Run-Native $bun.Source @('install', '--frozen-lockfile', '--cwd', $dir) } finally { Pop-Location }
  if ($r.Code -ne 0) { Say 'error' "omp plugins: bun install failed (exit $($r.Code)): $(Tail $r.Output)"; return }
  Write-Stamp $stamp $want
  Say 'changed' 'omp plugins installed (bun install --frozen-lockfile)'
}

# ---- wsl step ----------------------------------------------------------------------------------------------

$wslMinVersion = [version]'2.4.4'
$wslVmCreator = '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}'

# wsl.exe with UTF-8 output (it writes UTF-16 otherwise). A missing wsl.exe is exit code 127, not an exception.
function Run-Wsl([string[]]$argv) {
  $env:WSL_UTF8 = '1'
  try { return Run-Native 'wsl.exe' $argv } catch { return @{ Code = 127; Output = "$($_.Exception.Message)" } }
}

# The installed WSL version, or $null when `wsl.exe --version` fails (no WSL, or the inbox stub).
function Get-WslVersion {
  $r = Run-Wsl @('--version')
  if ($r.Code -ne 0) { return $null }
  if ($r.Output -match 'WSL[^:\r\n]*:\s*([0-9]+(\.[0-9]+){1,3})') { return [version]$Matches[1] }
  return $null
}

# Download URL to the cache and return its path; the file is deleted and an error thrown unless its sha256 is SHA.
function Get-Pinned([string]$url, [string]$sha, [string]$label) {
  $dir = Join-Path $state 'wsl-downloads'
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $path = Join-Path $dir ($sha + '-' + [IO.Path]::GetFileName(([Uri]$url).AbsolutePath))
  if ((Test-Path -LiteralPath $path) -and (Hash $path) -ne $sha.ToLowerInvariant()) { Remove-Item -Force -LiteralPath $path }
  if (-not (Test-Path -LiteralPath $path)) {
    $part = "$path.part"
    $old = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try { Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $part } finally { $ProgressPreference = $old }
    if ((Hash $part) -ne $sha.ToLowerInvariant()) {
      Remove-Item -Force -LiteralPath $part
      throw "$label from $url does not match the pinned sha256 $sha"
    }
    Move-Item -Force -LiteralPath $part -Destination $path
  }
  return $path
}

function Sync-WslGpu($cfg) {
  if (-not $cfg.PSObject.Properties['gpu'] -or -not $cfg.gpu) { Say 'ok' 'wsl gpu: no gpu in wsl.json, not checked'; return }
  $name = $cfg.gpu.name
  $min = [version]$cfg.gpu.minDriverVersion
  $adapter = @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -eq $name }) | Select-Object -First 1
  if (-not $adapter) { Say 'drift' "wsl gpu: no adapter named $name"; return }
  $have = [version]$adapter.DriverVersion
  if ($have -lt $min) { Say 'drift' "wsl gpu: driver of $name is $have, older than $min (update the AMD driver by hand)"; return }
  Say 'ok' "wsl gpu: driver of $name is $have (>= $min)"
}

# Sets $script:wslReady when WSL is usable now; otherwise it has printed why (reboot needed, an error, or drift).
# (A function here writes its lines to the output, so it cannot also return a value.)
function Sync-WslInstall($cfg) {
  $script:wslReady = $false
  $have = Get-WslVersion
  if ($have -and $have -ge $wslMinVersion) { Say 'ok' "wsl: version $have (>= $wslMinVersion)"; $script:wslReady = $true; return }
  if ($Check) { Say 'drift' "wsl: $(if ($have) { "version $have is older than $wslMinVersion" } else { 'is not installed' })"; return }

  $feature = Get-WindowsOptionalFeature -Online -FeatureName 'VirtualMachinePlatform'
  if ($feature.State -eq 'EnablePending') { Say 'error' 'wsl: VirtualMachinePlatform is enabled but needs a reboot: reboot needed, then sync again'; return }
  if ($feature.State -ne 'Enabled') {
    $res = Enable-WindowsOptionalFeature -Online -FeatureName 'VirtualMachinePlatform' -All -NoRestart
    if ($res.RestartNeeded) { Say 'changed' 'wsl: VirtualMachinePlatform enabled: reboot needed, then sync again (this step stops here)'; return }
    Say 'changed' 'wsl: VirtualMachinePlatform enabled'
  }
  $msi = Get-Pinned $cfg.wslMsi.url $cfg.wslMsi.sha256 'the WSL MSI'
  $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', "`"$msi`"", '/qn', '/norestart') -Wait -PassThru
  if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { Say 'error' "wsl: msiexec of the WSL MSI failed (exit $($p.ExitCode))"; return }
  if ($p.ExitCode -eq 3010) { Say 'changed' "wsl: WSL $($cfg.wslMsi.version) installed: reboot needed, then sync again (this step stops here)"; return }
  $have = Get-WslVersion
  if (-not $have -or $have -lt $wslMinVersion) { Say 'error' 'wsl: installed the MSI, but wsl.exe --version still fails or is too old'; return }
  Say 'changed' "wsl: WSL $have installed"
  $script:wslReady = $true; return
}

# The names of the imported distros, from the registry (wsl.exe -l fails on a WSL with none).
function Get-WslDistros {
  $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
  if (-not (Test-Path -LiteralPath $key)) { return @() }
  $names = @()
  foreach ($sub in Get-ChildItem -LiteralPath $key) {
    $n = (Get-ItemProperty -LiteralPath $sub.PSPath).PSObject.Properties['DistributionName']
    if ($n) { $names += [string]$n.Value }
  }
  return $names
}

# Decides who owns the distro ($script:wslOwner, see Test-WslManaged): the single source of truth of the start task, the
# firewall rules and the activation.
function Sync-WslDistro($cfg) {
  $distro = $cfg.distro
  $script:wslOwner = 'foreign'
  if (@(Get-WslDistros) -contains $distro) {
    $recorded = Read-Stamp (Join-Path $state "wsl-$distro.guid")
    $current = Get-WslGuid $distro
    if ($recorded -and $current -and $current -ceq $recorded) { $script:wslOwner = 'owned'; Say 'ok' "wsl distro ${distro}: imported by this sync (its GUID is the recorded one)"; return }
    Say 'kept' "wsl distro ${distro}: exists, left as it is (never imported over or started here)"; return
  }
  if ($Check) { $script:wslOwner = 'absent'; Say 'drift' "wsl distro ${distro}: is not imported"; return }
  $where = $cfg.installPath
  $drive = if ($where) { ([string]$where).Substring(0, 1) } else { $env:SystemDrive.Substring(0, 1) }
  $free = [math]::Floor((Get-PSDrive -Name $drive).Free / 1GB)
  if ($free -lt $cfg.minFreeGB) { Say 'error' "wsl distro ${distro}: ${drive}: has $free GB free, need $($cfg.minFreeGB) GB"; return }
  $image = Get-Pinned $cfg.image.url $cfg.image.sha256 'the NixOS-WSL image'
  $argv = @('--install', '--from-file', $image, '--name', $distro, '--no-launch')
  if ($where) { $argv += @('--location', [string]$where) }
  $r = Run-Wsl $argv
  if ($r.Code -ne 0) { Say 'error' "wsl distro ${distro}: import failed (exit $($r.Code)): $(Tail $r.Output)"; return }
  $guid = Get-WslGuid $distro
  if (-not $guid) { Say 'error' "wsl distro ${distro}: imported, but the registry holds no Lxss entry of that name"; return }
  Write-Stamp (Join-Path $state "wsl-$distro.guid") $guid
  $script:wslOwner = 'owned'
  Say 'changed' "wsl distro ${distro}: imported from the pinned image $($cfg.image.version) (not started; GUID recorded)"
}

# The SID of an account name, or '' when it does not resolve. A scheduled task reads its principal back as a bare
# name ('<user>') while WindowsIdentity says '<host>\<user>' (measured on a host), so accounts are compared by SID.
function Get-AccountSid([string]$name) {
  try { return (New-Object Security.Principal.NTAccount($name)).Translate([Security.Principal.SecurityIdentifier]).Value } catch { return '' }
}

# True when the sync may manage what belongs to the distro (the logon task, the firewall rules): it imported the distro in
# this run, or its GUID is the recorded one; under -Check also when the distro is absent, so a fresh host reports the
# missing task and rules as drift. A distro made by hand (or removed and made again) is never managed.
function Test-WslManaged {
  return ($script:wslOwner -ceq 'owned' -or ($Check -and $script:wslOwner -ceq 'absent'))
}

function Sync-WslStartTask($cfg) {
  $taskName = 'dotfiles-wsl-start'
  if (-not (Test-WslManaged)) { Say 'kept' "wsl start task: $($cfg.distro) is not a distro this sync imported: $taskName is left as it is"; return }
  $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  $argument = "-d $($cfg.distro) -u root -e /bin/sh -c true"
  $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
  if ($task) {
    $a = @($task.Actions)[0]
    $t = @($task.Triggers)[0]
    $same = $a -and $a.Execute -ieq 'wsl.exe' -and $a.Arguments -ceq $argument -and
      $t -and $t.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' -and (Get-AccountSid $t.UserId) -ceq $sid -and
      (Get-AccountSid $task.Principal.UserId) -ceq $sid -and $task.Principal.LogonType -eq 'Interactive'
    if ($same) { Say 'ok' "wsl start task: $taskName runs at logon of $user"; return }
  }
  if ($Check) { Say 'drift' "wsl start task: $taskName is $(if ($task) { 'different' } else { 'missing' })"; return }
  $action = New-ScheduledTaskAction -Execute 'wsl.exe' -Argument $argument
  $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
  Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
  Say 'changed' "wsl start task: $taskName registered (at logon of $user, no stored password)"
}

# An address as the firewall reads it back: a dotted mask becomes a prefix length, and a host route is bare.
function Normalize-Address([string]$a) {
  if ($a -match '^([0-9.]+)/([0-9.]+)$' -and $Matches[2].Contains('.')) {
    $bits = 0
    foreach ($octet in $Matches[2].Split('.')) { $bits += ([Convert]::ToString([int]$octet, 2) -replace '0', '').Length }
    $a = "$($Matches[1])/$bits"
  }
  if ($a -match '^([0-9.]+)/32$') { $a = $Matches[1] }
  return $a
}

function Sync-WslFirewallRule([string]$ruleName, [string]$display, [int]$port, [string[]]$allow) {
  $joined = $allow -join ', '
  $rule = Get-NetFirewallHyperVRule -Name $ruleName -ErrorAction SilentlyContinue
  if ($rule) {
    $haveAddr = @($rule.RemoteAddresses | ForEach-Object { Normalize-Address ([string]$_) } | Sort-Object)
    $wantAddr = @($allow | ForEach-Object { Normalize-Address $_ } | Sort-Object)
    $same = ($haveAddr -join ',') -eq ($wantAddr -join ',') -and (@($rule.LocalPorts) -join ',') -eq "$port" -and
      "$($rule.Action)" -eq 'Allow' -and "$($rule.Direction)" -eq 'Inbound' -and "$($rule.Enabled)" -eq 'True' -and
      "$($rule.Profiles)" -eq 'Private' -and "$($rule.Protocol)" -eq 'TCP' -and "$($rule.VMCreatorId)" -ieq $wslVmCreator
    if ($same) { Say 'ok' "wsl firewall: $ruleName allows TCP $port from $joined"; return }
    if ($Check) { Say 'drift' "wsl firewall: $ruleName differs from TCP $port from $joined"; return }
    Set-NetFirewallHyperVRule -Name $ruleName -Direction Inbound -Protocol TCP -LocalPorts $port -RemoteAddresses $allow -Profiles Private -Action Allow -Enabled True | Out-Null
    Say 'changed' "wsl firewall: $ruleName set to TCP $port from $joined"
    return
  }
  if ($Check) { Say 'drift' "wsl firewall: $ruleName is missing"; return }
  New-NetFirewallHyperVRule -Name $ruleName -DisplayName $display -Direction Inbound -VMCreatorId $wslVmCreator -Protocol TCP -LocalPorts $port -RemoteAddresses $allow -Profiles Private -Action Allow | Out-Null
  Say 'changed' "wsl firewall: $ruleName created, TCP $port from $joined"
}

function Sync-WslFirewall($cfg) {
  if (-not (Test-WslManaged)) { Say 'kept' "wsl firewall: $($cfg.distro) is not a distro this sync imported: the rules dotfiles-wsl-* are left as they are"; return }
  $allow = @($cfg.allow | Where-Object { $_ })
  if ($allow.Count -eq 0) {
    Say 'error' 'wsl firewall: no allowed subnet (set WSL_ALLOW_SUBNETS in ~/.config/dotfiles/win-sync-NAME.env on the Mac): no rule is opened'
    return
  }
  $wide = @($allow | Where-Object { $_ -ieq 'Any' -or $_ -eq '*' -or $_ -match '/0+$' })
  if ($wide.Count -gt 0) {
    Say 'error' "wsl firewall: allow holds a match-everything entry ($($wide -join ', ')): no rule is opened"
    return
  }
  Sync-WslFirewallRule 'dotfiles-wsl-ssh' 'dotfiles WSL sshd' ([int]$cfg.sshPort) $allow
  if ($cfg.llm.expose) { Sync-WslFirewallRule 'dotfiles-wsl-llm' 'dotfiles WSL LLM' ([int]$cfg.llm.port) $allow }
}

# ---- wsl-activate: the payloads and the NixOS activation inside the distro --------------------------------------

$wslPayloadMark = '# win-sync: written from the vault map VM_HINDSIGHT; win-sync removes it when the host has no entry'

# The Lxss subkey (a GUID in braces) of the imported distro NAME, or '' when there is none.
function Get-WslGuid([string]$distro) {
  $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
  if (-not (Test-Path -LiteralPath $key)) { return '' }
  foreach ($sub in Get-ChildItem -LiteralPath $key) {
    $n = (Get-ItemProperty -LiteralPath $sub.PSPath).PSObject.Properties['DistributionName']
    if ($n -and ([string]$n.Value) -ceq $distro) { return [string]$sub.PSChildName }
  }
  return ''
}

# A command in the distro as USER. TOKENS are plain words (no spaces, quotes or shell characters): wsl.exe hands
# them to the guest's shell.
function Invoke-Guest([string]$distro, [string]$user, [string[]]$tokens) {
  $empty = [IO.Path]::GetTempFileName()
  try { return Invoke-GuestIn $distro $user ($tokens -join ' ') $empty } finally { Remove-Item -Force -LiteralPath $empty -ErrorAction SilentlyContinue }
}

# The same with a file as the command's stdin. PowerShell 5.1 pipes text, not bytes, so the redirection is made by
# Start-Process. stdout and stderr come back through two temporary files: Output is the stdout alone while the
# command succeeds (a wsl.exe warning on stderr must not change a value read from the guest), and stdout and stderr
# together when it fails, for the error line.
function Invoke-GuestIn([string]$distro, [string]$user, [string]$argline, [string]$stdin) {
  $env:WSL_UTF8 = '1'
  $out = [IO.Path]::GetTempFileName()
  $err = [IO.Path]::GetTempFileName()
  try {
    $p = Start-Process -FilePath 'wsl.exe' -ArgumentList "-d $distro -u $user -- $argline" -RedirectStandardInput $stdin -RedirectStandardOutput $out -RedirectStandardError $err -NoNewWindow -Wait -PassThru
    $stdout = ([IO.File]::ReadAllText($out)).Trim()
    if ($p.ExitCode -eq 0) { return @{ Code = 0; Output = $stdout } }
    return @{ Code = $p.ExitCode; Output = ($stdout + "`n" + ([IO.File]::ReadAllText($err))).Trim() }
  } finally {
    Remove-Item -Force -LiteralPath $out, $err -ErrorAction SilentlyContinue
  }
}

# A bash script as the command's stdin (`bash -s`), written with LF line ends and no byte order mark.
function Invoke-GuestScript([string]$distro, [string]$user, [string]$text) {
  $f = [IO.Path]::GetTempFileName()
  try {
    [IO.File]::WriteAllText($f, ($text -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
    return Invoke-GuestIn $distro $user 'bash -s' $f
  } finally {
    Remove-Item -Force -LiteralPath $f -ErrorAction SilentlyContinue
  }
}

function Test-WslRunning([string]$distro) {
  $r = Run-Wsl @('--list', '--running', '--quiet')
  if ($r.Code -ne 0) { return $false }
  return (@($r.Output -split "`r?`n" | ForEach-Object { $_.Trim() }) -ccontains $distro)
}

# The text of a file in the distro, or $null when it cannot be read.
function Read-GuestFile([string]$distro, [string]$user, [string]$path) {
  $r = Invoke-Guest $distro $user @('cat', $path)
  if ($r.Code -ne 0) { return $null }
  return $r.Output
}

# Install SRCFILE as DEST (mode 600, owned by USER, who writes it) when its hash or mode differs; the directory
# above it is made mode 700 first and the file comes through DEST.new, so no secret is ever readable by others.
function Sync-WslFile($cfg, [string]$user, [string]$label, [string]$srcFile, [string]$dest) {
  $script:wslFileChanged = $false
  $distro = $cfg.distro
  $want = Hash $srcFile
  $have = ''
  $r = Invoke-Guest $distro $user @('sha256sum', $dest)
  if ($r.Code -eq 0 -and $r.Output -match '^([0-9a-f]{64})\s') { $have = $Matches[1] }
  $mode = ''
  if ($have) {
    $m = Invoke-Guest $distro $user @('stat', '-c', '%a', $dest)
    if ($m.Code -eq 0) { $mode = $m.Output }
  }
  if ($have -eq $want -and $mode -eq '600') { Say 'ok' "wsl ${label}: $dest"; return }
  if ($Check) { Say 'drift' "wsl ${label}: $dest $(if ($have) { 'differs' } else { 'is missing' })"; return }
  $dir = $dest.Substring(0, $dest.LastIndexOf('/'))
  foreach ($argv in @(@('mkdir', '-p', '-m', '700', $dir), @('chmod', '700', $dir))) {
    $r = Invoke-Guest $distro $user $argv
    if ($r.Code -ne 0) { Say 'error' "wsl ${label}: $($argv[0]) of $dir failed: $(Tail $r.Output)"; return }
  }
  $r = Invoke-GuestIn $distro $user "dd of=$dest.new status=none" $srcFile
  if ($r.Code -ne 0) { Say 'error' "wsl ${label}: writing $dest failed: $(Tail $r.Output)"; return }
  foreach ($argv in @(@('chmod', '600', "$dest.new"), @('mv', '-f', "$dest.new", $dest))) {
    $r = Invoke-Guest $distro $user $argv
    if ($r.Code -ne 0) { Say 'error' "wsl ${label}: $($argv[0]) of $dest failed: $(Tail $r.Output)"; return }
  }
  Say 'changed' "wsl ${label}: $dest installed (mode 600, owner $user)"
  $script:wslFileChanged = $true
}

# root's authorized_keys (the Mac's key), which agent-dev copies to /etc/ssh/agent-authorized-keys at activation; a
# change after the activation is copied the same way at once.
function Sync-WslKeys($cfg, [string]$payload) {
  $distro = $cfg.distro
  Sync-WslFile $cfg 'root' 'authorized_keys' (Join-Path $payload 'authorized_keys') '/root/.ssh/authorized_keys'
  if (-not $script:wslFileChanged) { return }
  $r = Invoke-Guest $distro 'root' @('test', '-e', '/etc/ssh/agent-authorized-keys')
  if ($r.Code -ne 0) { return }
  $r = Invoke-Guest $distro 'root' @('install', '-m', '644', '-o', 'root', '-g', 'root', '/root/.ssh/authorized_keys', '/etc/ssh/agent-authorized-keys')
  if ($r.Code -ne 0) { Say 'error' "wsl authorized_keys: copying to /etc/ssh/agent-authorized-keys failed: $(Tail $r.Output)"; return }
  Say 'changed' 'wsl authorized_keys: copied to /etc/ssh/agent-authorized-keys'
}

# The source tree (git archive HEAD) at /var/lib/dotfiles/src, and the activation, only when src.rev of the bundle
# differs from /var/lib/dotfiles/src.rev, which is written last, after a successful activation. The first one (no
# src.rev yet) is `nixos-rebuild boot`, never switch, followed by the restart NixOS-WSL asks for after a change of
# the default user; later ones switch.
function Sync-WslSource($cfg, [string]$payload) {
  $distro = $cfg.distro
  $revFile = Join-Path $payload 'src.rev'
  $rev = ([IO.File]::ReadAllText($revFile)).Trim()
  if ($rev -notmatch '^[0-9a-f]{40,64}$') { throw 'src.rev in the bundle is not a commit id' }
  $flake = [string]$cfg.flake
  if ($flake -notmatch '^[a-z0-9][a-z0-9-]*$') { throw 'wsl.json has no usable flake name' }
  # First or not is decided by an explicit test in the guest: a failed read of src.rev must never look like a first
  # activation (that one runs nixos-rebuild boot and stops the distro).
  $ex = Invoke-GuestScript $distro 'root' "if test -e /var/lib/dotfiles/src.rev; then echo present; else echo absent; fi`n"
  if ($ex.Code -ne 0 -or ($ex.Output -cne 'present' -and $ex.Output -cne 'absent')) {
    Say 'error' "wsl source: cannot tell whether /var/lib/dotfiles/src.rev exists: $(Tail $ex.Output)"
    return
  }
  $first = ($ex.Output -ceq 'absent')
  if (-not $first) {
    $have = Read-GuestFile $distro 'root' '/var/lib/dotfiles/src.rev'
    if ($null -eq $have) { Say 'error' 'wsl source: /var/lib/dotfiles/src.rev exists but cannot be read'; return }
    if ($have -ceq $rev) { Say 'ok' "wsl source: /var/lib/dotfiles/src.rev is $($rev.Substring(0, 12))"; return }
  }
  $verb = if ($first) { 'boot' } else { 'switch' }
  if ($Check) { Say 'drift' "wsl source: $($rev.Substring(0, 12)) is not activated (nixos-rebuild $verb would run)"; return }

  $steps = @(
    @('mkdir', '-p', '/var/lib/dotfiles'),
    @('rm', '-rf', '/var/lib/dotfiles/src.new'),
    @('mkdir', '/var/lib/dotfiles/src.new'))
  foreach ($argv in $steps) {
    $r = Invoke-Guest $distro 'root' $argv
    if ($r.Code -ne 0) { Say 'error' "wsl source: $($argv[0]) failed: $(Tail $r.Output)"; return }
  }
  $r = Invoke-GuestIn $distro 'root' 'tar -xf - --no-same-owner -C /var/lib/dotfiles/src.new' (Join-Path $payload 'src.tar')
  if ($r.Code -ne 0) { Say 'error' "wsl source: unpacking src.tar failed: $(Tail $r.Output)"; return }
  foreach ($argv in @(@('rm', '-rf', '/var/lib/dotfiles/src'), @('mv', '/var/lib/dotfiles/src.new', '/var/lib/dotfiles/src'))) {
    $r = Invoke-Guest $distro 'root' $argv
    if ($r.Code -ne 0) { Say 'error' "wsl source: $($argv[0]) failed: $(Tail $r.Output)"; return }
  }

  $script = "set -e`n"
  if ($first) { $script += "export NIX_CONFIG='experimental-features = nix-command flakes'`n" }
  $script += "nixos-rebuild $verb --flake path:/var/lib/dotfiles/src#$flake </dev/null 2>&1`n"
  $r = Invoke-GuestScript $distro 'root' $script
  if ($r.Code -ne 0) { Say 'error' "wsl source: nixos-rebuild $verb failed (exit $($r.Code)): $(Tail $r.Output)"; return }
  if ($first) {
    # The distro is stopped and started once as root, and stopped again, so that the default user of the new
    # configuration is the one that counts (NixOS-WSL: change-username). This is not a Windows reboot.
    $r = Run-Wsl @('--terminate', $distro)
    if ($r.Code -ne 0) { Say 'error' "wsl source: wsl --terminate failed: $(Tail $r.Output)"; return }
    $r = Invoke-Guest $distro 'root' @('true')
    if ($r.Code -ne 0) { Say 'error' "wsl source: the restart as root failed: $(Tail $r.Output)"; return }
    $r = Run-Wsl @('--terminate', $distro)
    if ($r.Code -ne 0) { Say 'error' "wsl source: the second wsl --terminate failed: $(Tail $r.Output)"; return }
  }
  $r = Invoke-GuestIn $distro 'root' 'dd of=/var/lib/dotfiles/src.rev status=none' $revFile
  if ($r.Code -ne 0) { Say 'error' "wsl source: writing src.rev failed: $(Tail $r.Output)"; return }
  $script:wslSourceActivated = $true
  Say 'changed' "wsl source: $($rev.Substring(0, 12)) activated (nixos-rebuild $verb of $flake)"
}

# True when the user lex exists in the distro (it does only after the first activation).
function Test-WslLex([string]$distro) {
  return ((Invoke-Guest $distro 'root' @('id', '-u', 'lex')).Code -eq 0)
}

function Sync-WslHindsight($cfg, [string]$payload) {
  $distro = $cfg.distro
  if (-not (Test-WslLex $distro)) { Say 'kept' 'wsl hindsight.env: the user lex does not exist yet'; return }
  $dest = '/home/lex/.config/dotfiles/hindsight.env'
  $src = Join-Path $payload 'hindsight.env'
  if (Test-Path -LiteralPath $src) { Sync-WslFile $cfg 'lex' 'hindsight.env' $src $dest; return }
  # No entry for this host: remove the file, but only one this sync wrote (its first line is the mark).
  $r = Invoke-Guest $distro 'lex' @('head', '-n', '1', $dest)
  if ($r.Code -ne 0) { Say 'ok' 'wsl hindsight.env: none wanted, none there'; return }
  if ($r.Output -cne $wslPayloadMark) { Say 'kept' "wsl hindsight.env: $dest is not the sync's, left alone"; return }
  if ($Check) { Say 'drift' "wsl hindsight.env: $dest should be removed (no Hindsight entry for this host)"; return }
  $r = Invoke-Guest $distro 'lex' @('rm', '-f', $dest)
  if ($r.Code -ne 0) { Say 'error' "wsl hindsight.env: removing $dest failed: $(Tail $r.Output)"; return }
  Say 'changed' "wsl hindsight.env: $dest removed (no Hindsight entry for this host)"
}

# llm.env is shipped only while llm.expose is true; a file already there is never removed.
function Sync-WslLlm($cfg, [string]$payload) {
  $src = Join-Path $payload 'llm.env'
  if (-not (Test-Path -LiteralPath $src)) { Say 'ok' 'wsl llm.env: llm.expose is false, none shipped'; return }
  if (-not (Test-WslLex $cfg.distro)) { Say 'kept' 'wsl llm.env: the user lex does not exist yet'; return }
  Sync-WslFile $cfg 'lex' 'llm.env' $src '/home/lex/.config/dotfiles/llm.env'
  $script:wslLlmChanged = $script:wslFileChanged
}

# Restarts lex's llama-swap user unit. NixOS's switch only re-executes each user manager: a changed user unit is not
# restarted, and the key file is read at the unit's start. The environment is the one home/linux/start-user-unit.sh
# sets. lex lingers, so the manager starts with the distro; its bus is waited for up to 10 s, and an unreachable
# manager is an error (a unit that failed before llm.env existed must not hide behind an ok line). Skipped (ok) only
# when a reachable manager does not know the unit (llm disabled).
function Restart-WslLlama($cfg, [string]$why) {
  $distro = $cfg.distro
  if (-not (Test-WslLex $distro)) { Say 'ok' 'wsl llama-swap: the user lex does not exist yet, nothing to restart'; return }
  $text = (@(
      'export XDG_RUNTIME_DIR=/run/user/$(id -u)',
      'for _ in $(seq 1 20); do [ -S "$XDG_RUNTIME_DIR/bus" ] && break; sleep 0.5; done',
      'if [ ! -S "$XDG_RUNTIME_DIR/bus" ]; then echo nobus; exit 0; fi',
      'if ! systemctl --user cat llama-swap.service </dev/null >/dev/null 2>&1; then echo absent; exit 0; fi',
      'systemctl --user reset-failed llama-swap.service </dev/null >/dev/null 2>&1 || true',
      'systemctl --user restart llama-swap.service </dev/null 2>&1 || exit 1',
      'echo restarted') -join "`n") + "`n"
  $r = Invoke-GuestScript $distro 'lex' $text
  if ($r.Code -ne 0) { Say 'error' "wsl llama-swap: restarting llama-swap.service failed ($why): $(Tail $r.Output)"; return }
  if ($r.Output -ceq 'nobus') { Say 'error' "wsl llama-swap: lex's user manager is not reachable (no bus after 10 s), llama-swap.service was not restarted ($why): sync again"; return }
  if ($r.Output -ceq 'absent') { Say 'ok' "wsl llama-swap: lex's user manager does not know llama-swap.service (llm disabled), nothing to restart"; return }
  Say 'changed' "wsl llama-swap: llama-swap.service restarted ($why)"
}

# The skills of skills.txt, from skills.tar: each skill directory replaced whole; nothing else in
# ~/.omp/agent/skills is touched. A stamp in lex's state directory holds the hash of the tar last unpacked.
function Sync-WslSkills($cfg, [string]$payload) {
  $distro = $cfg.distro
  if (-not (Test-WslLex $distro)) { Say 'kept' 'wsl skills: the user lex does not exist yet'; return }
  $tar = Join-Path $payload 'skills.tar'
  $names = @(Bundle-Lines 'skills.txt')
  foreach ($n in $names) { if ($n -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "not a usable skill name: $n" } }
  $want = Hash $tar
  $stamp = '/home/lex/.local/state/dotfiles/win-skills.sha256'
  if ((Read-GuestFile $distro 'lex' $stamp) -ceq $want) { Say 'ok' "wsl skills: $($names.Count) in ~/.omp/agent/skills"; return }
  if ($Check) { Say 'drift' 'wsl skills: differ from the bundle'; return }
  $stage = '/home/lex/.cache/dotfiles-win-skills'
  foreach ($argv in @(@('rm', '-rf', $stage), @('mkdir', '-p', $stage))) {
    $r = Invoke-Guest $distro 'lex' $argv
    if ($r.Code -ne 0) { Say 'error' "wsl skills: $($argv[0]) failed: $(Tail $r.Output)"; return }
  }
  $r = Invoke-GuestIn $distro 'lex' "tar -xf - --no-same-owner -C $stage" $tar
  if ($r.Code -ne 0) { Say 'error' "wsl skills: unpacking skills.tar failed: $(Tail $r.Output)"; return }
  $script = "set -e`ncd $stage </dev/null`nmkdir -p /home/lex/.omp/agent/skills /home/lex/.local/state/dotfiles </dev/null`n"
  foreach ($n in $names) { $script += "rm -rf /home/lex/.omp/agent/skills/$n </dev/null`nmv $n /home/lex/.omp/agent/skills/$n </dev/null`n" }
  $script += "cd /`nrm -rf $stage </dev/null`nprintf '%s\n' $want > $stamp`n"
  $r = Invoke-GuestScript $distro 'lex' $script
  if ($r.Code -ne 0) { Say 'error' "wsl skills: placing them failed: $(Tail $r.Output)"; return }
  Say 'changed' "wsl skills: $($names.Count) mirrored into ~/.omp/agent/skills"
}

# Runs only on an owned distro (Sync-WslDistro: imported in this run, or the Lxss GUID is the recorded one; a distro made
# by hand, or removed and made again, is left alone). After the payloads, llama-swap is restarted when this run
# activated the source or changed llm.env. Payload order: root's key and the source (with the activation) first, then what belongs to lex, who exists only
# after the first activation.
function Sync-WslActivate($cfg) {
  $distro = $cfg.distro
  if ($script:wslOwner -cne 'owned') {
    Say 'kept' "wsl activate: $distro is not a distro this sync imported (no matching record of its GUID): nothing is installed into it"
    return
  }
  $script:wslSourceActivated = $false
  $script:wslLlmChanged = $false
  $payload = Join-Path $Bundle 'wsl-payload'
  if (-not (Test-Path -LiteralPath $payload)) { Say 'error' 'wsl activate: the bundle has no wsl-payload'; return }
  if ($Check -and -not (Test-WslRunning $distro)) {
    Say 'drift' "wsl activate: $distro is not running, so its payloads cannot be compared without starting it"
    return
  }
  foreach ($item in 'Sync-WslKeys', 'Sync-WslSource', 'Sync-WslHindsight', 'Sync-WslLlm', 'Sync-WslSkills') {
    try { & $item $cfg $payload } catch { Say 'error' "${item}: $($_.Exception.Message)" }
  }
  if ($Check) { return }
  $why = @()
  if ($script:wslSourceActivated) { $why += 'source activated' }
  if ($script:wslLlmChanged) { $why += 'llm.env changed' }
  if ($why.Count -eq 0) { return }
  try { Restart-WslLlama $cfg ($why -join ', ') } catch { Say 'error' "Restart-WslLlama: $($_.Exception.Message)" }
}
function Sync-Wsl {
  $file = Join-Path $Bundle 'wsl.json'
  if (-not (Test-Path -LiteralPath $file)) { return }
  $cfg = ([IO.File]::ReadAllText($file)) | ConvertFrom-Json
  try { Sync-WslGpu $cfg } catch { Say 'error' "Sync-WslGpu: $($_.Exception.Message)" }
  try { Sync-WslInstall $cfg } catch { Say 'error' "Sync-WslInstall: $($_.Exception.Message)"; return }
  if (-not $script:wslReady) { return }
  foreach ($item in 'Sync-WslDistro', 'Sync-WslStartTask', 'Sync-WslFirewall', 'Sync-WslActivate') {
    try { & $item $cfg } catch { Say 'error' "${item}: $($_.Exception.Message)" }
  }
}

foreach ($step in 'Sync-Winget', 'Sync-Files', 'Sync-Tern', 'Sync-Skills', 'Sync-Plugins', 'Sync-Wsl') {
  try { & $step } catch { Say 'error' "${step}: $($_.Exception.Message)" }
}
$c = $script:counts
Write-Output ('win-sync: {0} ok, {1} changed, {2} kept, {3} drift, {4} errors' -f $c.ok, $c.changed, $c.kept, $c.drift, $c.error)
if ($c.error -gt 0 -or ($Check -and $c.drift -gt 0)) { exit 1 }
exit 0
