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
#            exists (a distro that exists is kept, never imported over or started); the per-user at-logon task
#            dotfiles-wsl-start; the Hyper-V firewall rules dotfiles-wsl-* for the allowed subnets (none when
#            "allow" is empty: an error line). ~/.wslconfig comes through files.tsv. Nothing is removed.
# -Check changes nothing and prints drift for what the sync would change.
# Exit 0, or 1 on an error, and with -Check on any drift.
param(
  [Parameter(Mandatory = $true)][string]$Bundle,
  [switch]$Check
)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$script:wslReady = $false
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

function Sync-WslDistro($cfg) {
  $distro = $cfg.distro
  if (@(Get-WslDistros) -contains $distro) { Say 'kept' "wsl distro ${distro}: exists, left as it is (never imported over, started or activated here)"; return }
  if ($Check) { Say 'drift' "wsl distro ${distro}: is not imported"; return }
  $where = $cfg.installPath
  $drive = if ($where) { ([string]$where).Substring(0, 1) } else { $env:SystemDrive.Substring(0, 1) }
  $free = [math]::Floor((Get-PSDrive -Name $drive).Free / 1GB)
  if ($free -lt $cfg.minFreeGB) { Say 'error' "wsl distro ${distro}: ${drive}: has $free GB free, need $($cfg.minFreeGB) GB"; return }
  $image = Get-Pinned $cfg.image.url $cfg.image.sha256 'the NixOS-WSL image'
  $argv = @('--install', '--from-file', $image, '--name', $distro, '--no-launch')
  if ($where) { $argv += @('--location', [string]$where) }
  $r = Run-Wsl $argv
  if ($r.Code -ne 0) { Say 'error' "wsl distro ${distro}: import failed (exit $($r.Code)): $(Tail $r.Output)"; return }
  Say 'changed' "wsl distro ${distro}: imported from the pinned image $($cfg.image.version) (not started)"
}

function Sync-WslStartTask($cfg) {
  $taskName = 'dotfiles-wsl-start'
  $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $argument = "-d $($cfg.distro) -u root -e /bin/sh -c true"
  $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
  if ($task) {
    $a = @($task.Actions)[0]
    $t = @($task.Triggers)[0]
    $same = $a -and $a.Execute -ieq 'wsl.exe' -and $a.Arguments -ceq $argument -and
      $t -and $t.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' -and $t.UserId -ieq $user -and
      $task.Principal.UserId -ieq $user -and $task.Principal.LogonType -eq 'Interactive'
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

function Sync-Wsl {
  $file = Join-Path $Bundle 'wsl.json'
  if (-not (Test-Path -LiteralPath $file)) { return }
  $cfg = ([IO.File]::ReadAllText($file)) | ConvertFrom-Json
  try { Sync-WslGpu $cfg } catch { Say 'error' "Sync-WslGpu: $($_.Exception.Message)" }
  try { Sync-WslInstall $cfg } catch { Say 'error' "Sync-WslInstall: $($_.Exception.Message)"; return }
  if (-not $script:wslReady) { return }
  foreach ($item in 'Sync-WslDistro', 'Sync-WslStartTask', 'Sync-WslFirewall') {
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
