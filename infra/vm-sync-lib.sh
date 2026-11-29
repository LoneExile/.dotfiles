# shellcheck shell=bash
# Functions of the VM sync, sourced by vm-sync.sh and vm-deploy.sh. Needs ssh, rsync, jq, base64 and python3.
#
# What the sync is: the agent role (modules/nixos/agent-dev.nix) lists in /etc/dotfiles-agent-sync.json
# which of three things it wants (options dotfiles.agent.sync.hindsight, .plugins and .skills):
#   hindsight the public Hindsight API of this VM: the URL and key from the vault map VM_HINDSIGHT. The
#            Mac first asks the gate (GET <url>/health with the key, infra/vm-hindsight-health.py): not
#            200 means nothing is pushed. Then ~/.config/dotfiles/hindsight.env (mode 600, over ssh
#            stdin) holds HINDSIGHT_API_URL and HINDSIGHT_API_TOKEN, which zsh exports (home/linux/
#            agent.nix) and omp prefers over its config file. No entry: the file is removed, with a
#            one-line notice. ~/.omp/.env is never touched.
#   skills   the skills of the Mac's skills library (the directories of ~/.skills-manager/skills that
#            hold a SKILL.md), each mirrored with rsync into ~/.omp/agent/skills on the VM
#   plugins  the captured omp plugin manifests: placed and installed by the VM itself (Home Manager and
#            a user service), so the sync only reports how that stands
# Everything on the VM runs as the agent user, through infra/vm-sync-remote.sh, which the Mac sends
# over ssh. The auto-learned skills (~/.omp/agent/managed-skills) are never read, copied or listed.
#
# Host keys: every connection of the sync, ssh and rsync alike, uses StrictHostKeyChecking=yes (and
# UpdateHostKeys=no, so it never writes known_hosts either): the VM's key must already be pinned, or
# the sync refuses and says how to pin it (the re-key step of the README). The sync sends a key and
# may send more secrets later, so it never trusts a key on first use. vm-install does not use this file.

sync_user=${VM_AGENT_USER:-lex}
sync_ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no -o ConnectTimeout=10)

sync_die() {
  printf 'vm-sync: %s\n' "$1" >&2
  exit 1
}

# sync_host_key_state IP USER: pinned (ssh to USER@IP works, with a key that is pinned), unpinned (no
# entry in known_hosts), changed (the entry does not match what the VM presents) or unreachable
# (anything else: down, locked at the disk prompt, login refused). The strict options mean that the
# probe pins nothing.
sync_host_key_state() {
  local ip=$1 user=$2 err
  if err=$(ssh "${sync_ssh_opts[@]}" "$user@$ip" true 2>&1 >/dev/null); then
    echo pinned
    return 0
  fi
  case $err in
    *"IDENTIFICATION HAS CHANGED"*) echo changed ;;
    *"host key is known"* | *"Host key verification failed"*) echo unpinned ;;
    *) echo unreachable ;;
  esac
}

# sync_die_host_key NAME IP: refuse, and say how to pin the key.
sync_die_host_key() {
  sync_die "the host key of $2 ($1) is not pinned in known_hosts, or it does not match the pinned one. vm-sync sends secrets, so it never trusts a key on first use. Check that $2 belongs to $1, then run the re-key step of the README (Reinstall): ssh-keygen -R $2, then connect once (ssh -o StrictHostKeyChecking=ask root@$2; the VM's console has no login, so what you check is the address, not a fingerprint), or run just vm-deploy $1, which pins the key it sees; then run vm-sync again"
}

# under_secretspec REPO NAME SCRIPT: run an infra script in the Terragrunt unit with the vault's values
# (the address and the role come out of the state and the vault; the build and the rest run outside).
under_secretspec() {
  local repo=$1 name=$2 script=$3
  (cd "$repo/infra/proxmox/vms" && SECRETSPEC_FILE="$repo/infra/secretspec.toml" SECRETSPEC_REASON="dotfiles infra" secretspec run -- bash "$repo/infra/$script" "$name")
}

# sync_remote REPO IP SUBCOMMAND [ARG...]: run vm-sync-remote.sh on the VM as the agent user. The script
# travels base64-encoded in the command, so that stdin stays free (the key goes there). The arguments
# are names, checked here: they end up inside single quotes of a command that the remote shell parses.
sync_remote() {
  local repo=$1 ip=$2 b64 cmd a
  shift 2
  b64=$(base64 <"$repo/infra/vm-sync-remote.sh" | tr -d '\n') || sync_die "cannot read infra/vm-sync-remote.sh"
  [ -n "$b64" ] || sync_die "infra/vm-sync-remote.sh is empty"
  cmd='d=$(mktemp -d) && trap '"'"'rm -rf "$d"'"'"' EXIT && printf %s '"'$b64'"' | base64 -d >"$d/r.sh" && bash "$d/r.sh"'
  for a in "$@"; do
    [[ $a =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || sync_die "not a usable argument for the VM: $(printf '%q' "$a")"
    cmd="$cmd '$a'"
  done
  ssh "${sync_ssh_opts[@]}" "$sync_user@$ip" "$cmd"
}

# sync_wait_ssh NAME IP: wait until the agent user can log in (a deploy restarts sshd and the user's
# units). A host key that is not pinned, or does not match, ends the wait at once.
sync_wait_ssh() {
  local name=$1 ip=$2 limit=${VM_SYNC_WAIT:-90} start=$SECONDS
  while :; do
    case $(sync_host_key_state "$ip" "$sync_user") in
      pinned) return 0 ;;
      unpinned | changed) sync_die_host_key "$name" "$ip" ;;
    esac
    [ $((SECONDS - start)) -lt "$limit" ] || sync_die "cannot log in as $sync_user within ${limit}s (is the VM up and unlocked, and is it the agent role?)"
    sleep "${VM_SYNC_POLL:-2}"
  done
}

# sync_skill_names SRC: the names of the skill directories of the library SRC, one per line: real
# directories (not links, not hidden) that hold a SKILL.md. Exits when SRC or anything chosen is part
# of the auto-learned store, or when nothing is found.
sync_skill_names() {
  local src=$1 real lc d base resolved names=""
  [ -d "$src" ] || sync_die "no skills library at $src"
  real=$(cd "$src" && pwd -P)
  lc=$(printf '%s' "$real" | tr '[:upper:]' '[:lower:]')
  case $lc in
    *managed-skills*) sync_die "refusing to sync from $real: the managed-skills store (auto-learned notes) never leaves this Mac" ;;
  esac
  for d in "$src"/*/; do
    [ -d "$d" ] || continue
    d=${d%/}
    base=${d##*/}
    [ ! -L "$d" ] || continue
    [ -f "$d/SKILL.md" ] || continue
    resolved=$(cd "$d" && pwd -P | tr '[:upper:]' '[:lower:]')
    case $resolved in
      *managed-skills*) sync_die "refusing to sync $base: it is part of the managed-skills store" ;;
    esac
    if [[ ! $base =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      printf 'vm-sync: skipping the directory %s of the library: not a usable name\n' "$(printf '%q' "$base")" >&2
      continue
    fi
    names=$names$base$'\n'
  done
  [ -n "$names" ] || sync_die "no skills found in $src (directories with a SKILL.md); nothing to sync"
  printf '%s' "$names"
}

# vm_sync NAME REPO IP: Hindsight file and skills, as far as the VM's options ask for them.
vm_sync() {
  local name=$1 repo=$2 ip=$3 cfg cfgpath on entry names n count=0
  cfgpath=${VM_SYNC_CONFIG_PATH:-/etc/dotfiles-agent-sync.json}
  sync_wait_ssh "$name" "$ip"
  cfg=$(ssh "${sync_ssh_opts[@]}" "$sync_user@$ip" "cat $cfgpath") || sync_die "cannot read $cfgpath on the VM (deploy the agent role first)"
  printf '%s' "$cfg" | jq -e 'type == "object"' >/dev/null 2>&1 || sync_die "$cfgpath on the VM is not a JSON object (dotfiles-agent-sync)"

  on=$(printf '%s' "$cfg" | jq -r '.hindsight // false')
  if [ "$on" = true ]; then
    entry=$(SECRETSPEC_FILE="$repo/infra/secretspec.toml" SECRETSPEC_REASON="dotfiles infra" bash "$repo/infra/vm-hindsight-entry.sh" "$name") || exit 1
    if [ -z "$entry" ]; then
      sync_remote "$repo" "$ip" hindsight-remove "$name" || sync_die "could not remove the Hindsight file on the VM (see above)"
    else
      command -v python3 >/dev/null 2>&1 || sync_die "python3 not found: the Hindsight key is checked with it before it is pushed"
      printf '%s\n' "$entry" | python3 "$repo/infra/vm-hindsight-health.py" ||
        sync_die "Hindsight: the gate did not accept the key of $name (see above): nothing was written to the VM for this piece"
      printf '%s\n' "$entry" | sync_remote "$repo" "$ip" hindsight || sync_die "could not write the Hindsight file on the VM"
    fi
    entry=""
  fi

  on=$(printf '%s' "$cfg" | jq -r '.skills // false')
  if [ "$on" = true ]; then
    local src=${SYNC_SKILLS_SRC:-$HOME/.skills-manager/skills}
    names=$(sync_skill_names "$src") || exit 1
    # shellcheck disable=SC2086
    sync_remote "$repo" "$ip" skills-prepare $names || sync_die "the VM refused the skill names (see above)"
    for n in $names; do
      # Inside each named directory the VM copy becomes exactly the Mac's (--delete). Nothing else in
      # ~/.omp/agent/skills is named, so nothing else is touched. Links that point out of a skill are not sent.
      rsync -rlpt --delete --safe-links --no-owner --no-group --chmod=u+rwX \
        -e "ssh ${sync_ssh_opts[*]}" "$src/$n/" "$sync_user@$ip:.omp/agent/skills/$n/" || sync_die "rsync of the skill $n failed"
      count=$((count + 1))
    done
    echo "vm-sync: skills: $count mirrored into ~/.omp/agent/skills"
  fi

  on=$(printf '%s' "$cfg" | jq -r '.plugins // false')
  if [ "$on" = true ]; then
    sync_remote "$repo" "$ip" plugins-status || true
  fi
}

# vm_unsync NAME REPO IP: before the VM leaves the agent role, remove from the agent user's home exactly
# what the sync placed. No user on the VM: nothing to do. A user that cannot be cleaned stops the deploy.
vm_unsync() {
  local name=$1 repo=$2 ip=$3 rc=0
  case $(sync_host_key_state "$ip" root) in
    unpinned | changed) sync_die_host_key "$name" "$ip" ;;
  esac
  ssh "${sync_ssh_opts[@]}" "root@$ip" "id -u $sync_user" >/dev/null 2>&1 || rc=$?
  case $rc in
    0) ;;
    1)
      # id exits 1 for a name that is not a user; any other status is a failed lookup, not an absent user
      echo "vm-sync: $sync_user does not exist on $name: nothing to remove"
      return 0
      ;;
    255) sync_die "cannot reach $name as root to look for the user $sync_user" ;;
    *) sync_die "could not look for the user $sync_user on $name (id exited $rc): not changing the role" ;;
  esac
  sync_remote "$repo" "$ip" unsync || sync_die "could not remove what vm-sync placed in the home of $sync_user: not changing the role (fix the cause above, then deploy again)"
}

vm_mason_update_die() {
  printf 'vm-mason-update: %s\n' "$1" >&2
  exit 1
}

# vm_mason_update NAME REPO IP: bring the Mason language servers of the agent user (sync_user) at IP to the Mason registry's
# current versions with REPO's infra/vm-mason-update-remote.sh (README: Updating the servers). The host key must be pinned: one
# that is not, or that changed, is refused before anything is sent. The remote script travels base64-encoded in the command, as
# sync_remote sends vm-sync-remote.sh. Returns the remote script's exit status; a connection that ssh loses (255) exits 1.
# infra/vm-mason-update.sh calls it, and so does the homelab repo for its nixos-homelab VM, from the dotfiles revision its
# flake.lock pins: keep the name and the arguments.
vm_mason_update() {
  local name=$1 repo=$2 ip=$3 b64 cmd rc=0
  case $(sync_host_key_state "$ip" "$sync_user") in
    pinned) ;;
    unpinned | changed) vm_mason_update_die "the host key of $name is not pinned in ~/.ssh/known_hosts, or it changed: check that $ip is $name, pin its key, then run this again" ;;
    *) vm_mason_update_die "cannot log in to $name as $sync_user (is the VM up and unlocked?)" ;;
  esac
  b64=$(base64 <"$repo/infra/vm-mason-update-remote.sh" | tr -d '\n') || vm_mason_update_die "cannot read $repo/infra/vm-mason-update-remote.sh"
  [ -n "$b64" ] || vm_mason_update_die "$repo/infra/vm-mason-update-remote.sh is empty"
  cmd='d=$(mktemp -d) && trap '"'"'rm -rf "$d"'"'"' EXIT && printf %s '"'$b64'"' | base64 -d >"$d/r.sh" && bash "$d/r.sh"'
  ssh "${sync_ssh_opts[@]}" "$sync_user@$ip" "$cmd" || rc=$?
  [ "$rc" -ne 255 ] || vm_mason_update_die "lost the ssh connection to $name (status 255): run this again; what was already installed stays"
  return "$rc"
}
