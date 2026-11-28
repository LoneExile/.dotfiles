#!/usr/bin/env bash
# win-sync.sh NAME USER@ADDRESS [--check]: bring the Windows host NAME (hosts/windows/NAME/) to the dotfiles, from
# this Mac, over SSH as USER@ADDRESS (the account the sync sets up; its SSH server must already take this
# Mac's key). `just win-sync` runs it; README: Windows hosts.
#
# The Mac renders a bundle (hosts/windows/win-render.py): omp's config, models and MCP servers (with the host's
# overrides), the plugin manifests, Tern's settings, the Mac's own Tern host list (minus ADDRESS) plus the Mac
# itself, by its endpoint id, with the host keys the Mac pinned, an ~/.ssh/config of the listed
# hosts, the winget packages, the skills library (as vm-sync picks it: ~/.skills-manager/skills, never the
# auto-learned managed-skills) and two secrets: ~/.omp/.env (OMP_ENV of the vault) and the host's own SSH key
# (its entry in the infra vault map WIN_SSH_KEYS; made once, the first time, and kept there, so a reinstall gets
# the same key back). The bundle goes over with scp, and hosts/windows/apply.ps1 applies it on the host, changing
# only what differs; both copies of the bundle are deleted afterwards. --check changes nothing on either side:
# the host reports drift instead, and a host with no key in the vault yet is an error.
#
# A host with a wsl.json also needs WSL_ALLOW_SUBNETS in ~/.config/dotfiles/win-sync-NAME.env on this Mac: the
# subnets (separated by commas and/or whitespace) that may reach its WSL guest (never in the repo). Unset, empty, or holding an entry that
# does not parse, a /0, an IPv4 prefix shorter than /8, an IPv6 one shorter than /32 or an empty entry, it is an error, the bundle still goes with "allow": [] (the host then opens no firewall
# rule for WSL), and the exit status is 1.
#
# The host key of ADDRESS must be pinned in ~/.ssh/known_hosts (StrictHostKeyChecking=yes, UpdateHostKeys=no):
# the sync sends secrets, so it never trusts a key on first use.
# Needs ssh, scp, secretspec (and the vault login), jq, nix, python3, ssh-keygen and /usr/bin/tar.
# Exit: 0 applied (or no drift), 1 an error (or drift), 2 usage.
set -uo pipefail
umask 077
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck source=../../infra/vm-sync-lib.sh
. "$repo/infra/vm-sync-lib.sh" || exit 1
# shellcheck source=../../infra/vault-map.sh
. "$repo/infra/vault-map.sh" || exit 1

die() {
  printf 'win-sync: %s\n' "$1" >&2
  exit 1
}
# vm-sync-lib's helpers report through sync_die.
sync_die() { die "$1"; }

usage() {
  echo "usage: win-sync.sh NAME USER@ADDRESS [--check]" >&2
  exit 2
}
[ $# -eq 2 ] || [ $# -eq 3 ] || usage
name=$1 target=$2 check=""
if [ $# -eq 3 ]; then
  [ "$3" = --check ] || usage
  check=1
fi
[[ $name =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "not a host name: $(printf '%q' "$name")"
[[ $target =~ ^([A-Za-z0-9._-]+)@([A-Za-z0-9.-]+)$ ]] || die "not USER@ADDRESS: $(printf '%q' "$target")"
user=${BASH_REMATCH[1]} addr=${BASH_REMATCH[2]}
hostdir=$repo/hosts/windows/$name
[ -d "$hostdir" ] || die "no host directory hosts/windows/$name"

# The probe runs `exit 0`, a command both PowerShell and a POSIX shell know.
if ! err=$(ssh "${sync_ssh_opts[@]}" "$target" 'exit 0' 2>&1 </dev/null >/dev/null); then
  case $err in
    *"IDENTIFICATION HAS CHANGED"* | *"host key is known"* | *"Host key verification failed"*)
      die "the host key of $addr is not pinned in ~/.ssh/known_hosts, or it does not match the pinned one. win-sync sends secrets, so it never trusts a key on first use. At $name, print the key's fingerprint (ssh-keygen -lf C:\\ProgramData\\ssh\\ssh_host_ed25519_key.pub); then ssh-keygen -R $addr, connect once with ssh -o StrictHostKeyChecking=ask $target, compare the two, and run win-sync again" ;;
    *) die "cannot log in as $target: is the host up, and does its SSH server take this Mac's key (C:\\ProgramData\\ssh\\administrators_authorized_keys for an administrator)?" ;;
  esac
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/win-sync.XXXXXX") || die "cannot create a temp dir"
trap 'rm -rf "$work"' EXIT
stage=$work/bundle
mkdir -p "$stage/omp" "$stage/ssh" "$stage/skills" || die "cannot create the bundle"
export SECRETSPEC_REASON="win-sync $name"

# ~/.omp/.env: the Mac's, from the root manifest.
SECRETSPEC_FILE=$repo/secretspec.toml secretspec get OMP_ENV >"$stage/omp/env" ||
  die "cannot read OMP_ENV from the vault (just openbao-login, if the login expired)"
[ -s "$stage/omp/env" ] || die "OMP_ENV in the vault is empty"

# The host's own SSH key: the infra manifest, never materialized on the Mac.
export SECRETSPEC_FILE=$repo/infra/secretspec.toml
key=$(map_get WIN_SSH_KEYS "$name") || die "cannot read WIN_SSH_KEYS from the vault (seed it with {})"
if [ -z "$key" ]; then
  [ -z "$check" ] || die "no SSH key for $name in the vault map WIN_SSH_KEYS yet: run win-sync without --check, which makes one"
  ssh-keygen -q -t ed25519 -N '' -C "$user@$name" -f "$work/newkey" </dev/null >/dev/null || die "ssh-keygen could not make a key"
  key=$(cat "$work/newkey") || die "cannot read the new key"
  map_put WIN_SSH_KEYS "$name" "$key"
  echo "win-sync: made an SSH key for $name and stored it in the vault map WIN_SSH_KEYS"
fi
unset SECRETSPEC_FILE
printf '%s\n' "$key" >"$stage/ssh/id_ed25519"
key=""
ssh-keygen -y -f "$stage/ssh/id_ed25519" >"$stage/ssh/id_ed25519.pub" 2>/dev/null ||
  die "the SSH key of $name in WIN_SSH_KEYS is not a usable private key"

darwin=$(hostname | cut -d. -f1)
nix eval --json "$repo#darwinConfigurations.$darwin.config.home-manager.users.$(id -un).programs.ssh.settings" \
  >"$work/ssh-settings.json" 2>"$work/nix.err" || die "nix eval of the Mac's SSH settings failed: $(tail -n 3 "$work/nix.err")"
# This Mac's own Tern identity: the Windows host reaches it by endpoint id, through the relay, on any network.
tern_bin=$(command -v tern || echo /Applications/Tern.app/Contents/MacOS/tern)
eid=$("$tern_bin" remote host-key --user 2>/dev/null | jq -r '.endpoint_id // empty' 2>/dev/null)
[[ $eid =~ ^[0-9a-f]{64}$ ]] || die "cannot read this Mac's Tern endpoint id (tern remote host-key --user)"
mac_line="$(id -un)@$eid"$'\t'"$(hostname -s)"
tern_dir=${WIN_SYNC_TERN_DIR:-$HOME/Library/Application Support/Tern}
# The subnets that may reach the WSL guest: a plain KEY=value line, read, never sourced.
raw="" allow_bad=""
if [ -f "$hostdir/wsl.json" ]; then
  envfile=$HOME/.config/dotfiles/win-sync-$name.env
  if [ -f "$envfile" ]; then
    raw=$(sed -n 's/^WSL_ALLOW_SUBNETS=//p' "$envfile" | tail -n 1)
    raw=${raw%\"}
    raw=${raw#\"}
  fi
fi
# The WSL guest is built from the committed tree, so its wsl.json is read at that commit too: both halves (the files the
# renderer writes and the source the guest builds) come from the one rev.
rev="" wsl_json=""
if [ -f "$hostdir/wsl.json" ]; then
  rev=$(git -C "$repo" rev-parse --verify -q HEAD) || die "$repo has no commit to ship to the WSL guest (git archive HEAD)"
  git -C "$repo" show "$rev:hosts/windows/$name/wsl.json" >"$work/wsl.json" 2>/dev/null ||
    die "hosts/windows/$name/wsl.json is not committed at ${rev:0:12}: commit it first (the guest is built from the commit)"
  wsl_json=$work/wsl.json
fi
# win-render.py checks the subnets (exit 3: it rendered the bundle with "allow": [] and said why).
python3 "$repo/hosts/windows/win-render.py" "$repo" "$name" "$stage" "$work/ssh-settings.json" "$tern_dir" "$addr" "$mac_line" "$raw" ${wsl_json:+"$wsl_json"}
case $? in
  0) ;;
  3) allow_bad=1
     printf 'win-sync: error: fix WSL_ALLOW_SUBNETS in %s (comma-separated subnets, e.g. 192.0.2.0/24); the bundle goes with no allowed subnet, so the host opens no firewall rule for WSL\n' "${envfile:-~/.config/dotfiles/win-sync-$name.env}" >&2 ;;
  *) exit 1 ;;
esac

src=${SYNC_SKILLS_SRC:-$HOME/.skills-manager/skills}
names=$(sync_skill_names "$src") || exit 1
for n in $names; do
  cp -Rp "$src/$n" "$stage/skills/$n" || die "cannot copy the skill $n"
done
# Windows' tar cannot make symbolic links for this user; vm-sync leaves out the ones that leave a skill, too.
# Removing a link changes its directory's modification time, which skills.tar records: put that time back, or a skill
# that holds a link would pack differently each time (and be unpacked again on every sync).
while IFS= read -r l; do
  printf 'win-sync: leaving out the symbolic link %s\n' "${l#"$stage/skills/"}" >&2
  d=${l%/*}
  touch -r "$d" "$work/mtime.ref" || die "cannot read the time of $d"
  rm -f "$l"
  touch -r "$work/mtime.ref" "$d" || die "cannot restore the time of $d"
done < <(find "$stage/skills" -type l)
# shellcheck disable=SC2086 # one skill name per line
printf '%s\n' $names >"$stage/skills.txt"

# The WSL guest's payloads (wsl-payload/): what apply.ps1 pushes into the distro. The source is the committed tree
# (git archive HEAD, with its commit in src.rev), never the working tree; the secrets (llm.env, hindsight.env) are
# made mode 600, are written to files only, and are never printed.
if [ -f "$hostdir/wsl.json" ]; then
  wp=$stage/wsl-payload
  mkdir -p "$wp" || die "cannot create the WSL payload"
  macpub=${WIN_SYNC_MAC_PUBKEY:-$HOME/.ssh/id_ed25519.pub}
  [ -s "$macpub" ] && ssh-keygen -l -f "$macpub" >/dev/null 2>&1 ||
    die "no usable public key of this Mac at $macpub for the WSL guest's root (set WIN_SYNC_MAC_PUBKEY to another .pub file)"
  cat "$macpub" >"$wp/authorized_keys" || die "cannot copy the Mac's public key"

  dirty=$(git -C "$repo" status --porcelain --untracked-files=no | sed 's/^...//' | head -n 3 | paste -sd, - | sed 's/,/, /g')
  if [ -n "$dirty" ]; then
    printf 'warn: uncommitted changes (%s) are not shipped to the WSL guest, only the commit %s\n' "$dirty" "${rev:0:12}"
  fi
  git -C "$repo" archive --format=tar "$rev" >"$wp/src.tar" || die "git archive $rev failed"
  printf '%s\n' "$rev" >"$wp/src.rev"

  # Deterministic: a fixed order, owner 0, and the skills' own modification times, so that the same skills hash the same.
  (cd "$stage/skills" && find . -mindepth 1 | LC_ALL=C sort >"$work/skills.list") || die "cannot list the skills"
  (cd "$stage/skills" && COPYFILE_DISABLE=1 /usr/bin/tar --no-mac-metadata --no-xattrs --uid 0 --gid 0 --numeric-owner -n -cf "$wp/skills.tar" -T "$work/skills.list") ||
    die "cannot pack the skills for the WSL guest"

  # The Hindsight file of the guest: vm-sync's entry and gate check, keyed <name>-wsl; no entry, no file.
  entry=$(SECRETSPEC_FILE=$repo/infra/secretspec.toml SECRETSPEC_REASON="win-sync $name" bash "$repo/infra/vm-hindsight-entry.sh" "$name-wsl") || exit 1
  if [ -n "$entry" ]; then
    printf '%s\n' "$entry" | python3 "$repo/infra/vm-hindsight-health.py" ||
      die "Hindsight: the gate did not accept the key of $name-wsl (see above): no Hindsight file is shipped"
    { IFS= read -r hs_url; IFS= read -r hs_key; } <<<"$entry"
    printf '%s\nHINDSIGHT_API_URL=%s\nHINDSIGHT_API_TOKEN=%s\n' \
      '# win-sync: written from the vault map VM_HINDSIGHT; win-sync removes it when the host has no entry' "'$hs_url'" "'$hs_key'" >"$wp/hindsight.env"
    chmod 600 "$wp/hindsight.env"
    hs_key="" entry=""
  fi

  # The LLM key: one entry of WSL_LLM_KEYS per host, made the first time llm.expose is true and kept (a reinstall
  # gets the same key back, so clients keep working).
  if [ "$(jq -r '.llm.expose // false' "$hostdir/wsl.json")" = true ]; then
    export SECRETSPEC_FILE=$repo/infra/secretspec.toml
    llm=$(map_get WSL_LLM_KEYS "$name") || die "cannot read WSL_LLM_KEYS from the vault (seed it with {})"
    if [ -z "$llm" ]; then
      [ -z "$check" ] || die "no LLM key for $name in the vault map WSL_LLM_KEYS yet: run win-sync without --check, which makes one"
      llm="sk-$(openssl rand -base64 48 | tr -d '\n')"
      [[ $llm =~ ^[A-Za-z0-9._~+/=-]{32,}$ ]] || die "openssl made no usable LLM key"
      map_put WSL_LLM_KEYS "$name" "$llm"
      echo "win-sync: made an LLM key for $name and stored it in the vault map WSL_LLM_KEYS"
    fi
    unset SECRETSPEC_FILE
    [[ $llm =~ ^[A-Za-z0-9._~+/=-]{32,}$ ]] || die "the LLM key of $name in WSL_LLM_KEYS has an unexpected shape (32 or more of A-Za-z0-9._~+/=-)"
    printf 'LLAMA_SWAP_API_KEY=%s\n' "$llm" >"$wp/llm.env"
    chmod 600 "$wp/llm.env"
    llm=""
  fi
  chmod 600 "$wp/authorized_keys"
fi
cp "$repo/hosts/windows/apply.ps1" "$stage/apply.ps1" || die "cannot copy apply.ps1"

COPYFILE_DISABLE=1 /usr/bin/tar --no-mac-metadata --no-xattrs -czf "$work/bundle.tgz" -C "$stage" . ||
  die "cannot pack the bundle"
rm -rf "$stage"

remote=dotfiles-win-sync-$$-$RANDOM
scp -q "${sync_ssh_opts[@]}" "$work/bundle.tgz" "$target:$remote.tgz" </dev/null || die "scp of the bundle to $target failed"
flag=""
[ -z "$check" ] || flag=" -Check"
# PowerShell on the host: unpack into %TEMP%, run apply.ps1, then delete both copies whatever happened.
ps="\$ErrorActionPreference='Continue'; \$t=Join-Path \$env:USERPROFILE '$remote.tgz'; \$d=Join-Path \$env:TEMP '$remote'; \$rc=1; try { New-Item -ItemType Directory -Force \$d | Out-Null; tar.exe -xzf \$t -C \$d; if (\$LASTEXITCODE -ne 0) { throw 'tar could not unpack the bundle' }; Remove-Item -Force \$t; powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path \$d 'apply.ps1') -Bundle \$d$flag; \$rc=\$LASTEXITCODE } catch { Write-Output ('error: ' + \$_.Exception.Message) } finally { Remove-Item -Recurse -Force -LiteralPath \$d,\$t -ErrorAction SilentlyContinue }; exit \$rc"
# shellcheck disable=SC2029 # $ps is built here on purpose; the host's PowerShell parses it
ssh "${sync_ssh_opts[@]}" "$target" "$ps" </dev/null
rc=$?
[ -z "$allow_bad" ] || exit 1
exit $rc
