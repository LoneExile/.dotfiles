#!/usr/bin/env bash
# Bring the Mason language servers of an agent VM to the Mason registry's current versions. The justfile recipe `vm-mason-update`
# calls it. Arguments: <name> <repo-root>. Runs on the Mac; the work runs on the VM as the agent user (infra/vm-mason-update-remote.sh).
#   1. The address comes from the state's `vms` output and the role from the vault (infra/vm-sync-lib.sh, as in vm-sync); the clean
#      role has no agent user and no Mason servers, and is refused. The address is never printed.
#   2. The rest is vm_mason_update (infra/vm-sync-lib.sh): the VM's host key must be pinned already (the ssh options of vm-sync:
#      StrictHostKeyChecking=yes, nothing written to known_hosts), a key that is not pinned or changed is refused before anything is
#      sent, and the remote script travels base64-encoded in the command. Its exit status is this script's; a connection that ssh
#      loses on the way (255) is a failure too.
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: vm-mason-update.sh <name> <repo-root>" >&2
  exit 2
fi
name=$1
repo=$2

mu_die() {
  printf 'vm-mason-update: %s\n' "$1" >&2
  exit 1
}
[[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] || mu_die "not a valid VM name (letters, digits, dots, dashes and underscores)"

# shellcheck source=vm-sync-lib.sh
. "$repo/infra/vm-sync-lib.sh"

ip=$(under_secretspec "$repo" "$name" vm-ip.sh)
config=$(under_secretspec "$repo" "$name" vm-config.sh)
[ -n "$ip" ] && [ -n "$config" ] || mu_die "no address or no configuration for $name"
[ "$config" = proxmox-agent ] || mu_die "$name has the clean role (.#$config): it has no agent user and no Mason servers"

vm_mason_update "$name" "$repo" "$ip"
