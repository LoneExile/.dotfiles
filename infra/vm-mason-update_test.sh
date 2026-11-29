#!/usr/bin/env bash
# Tests for infra/vm-mason-update.sh and infra/vm-mason-update-remote.sh: the Mac sends the remote script to the agent VM, which reads
# the install service mason-lsp-install (its ExecStart and Environment), refreshes the Mason registry, installs again only the servers
# whose installed version is not the registry's, and checks them afterwards. The `ssh` shim stands for the VM: the remote command runs
# here, in a VM home of its own, with shims for `systemctl` (the unit) and for the unit's `nvim` (the version query and MasonInstall,
# over fixture files: the registry's versions in $T/vm/latest, the installed ones as receipts). Fixtures only: RFC 5737 addresses,
# invented names and versions.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../home/secretspec/testlib.sh
. "$ROOT/home/secretspec/testlib.sh" || exit 1
for c in jq base64 shasum; do
  command -v "$c" >/dev/null || {
    echo "$c not found on PATH" >&2
    exit 2
  }
done
SCRIPT=$ROOT/infra/vm-mason-update.sh
REMOTE=$ROOT/infra/vm-mason-update-remote.sh
VMS='{"testvm-alpha":{"node":"n1","vmid":901,"role":"agent"},"testvm-clean":{"node":"n1","vmid":902}}'
ADDR=203.0.113.10
HASH=$(printf 'list' | shasum -a 256 | cut -c1-64)

# world [NAMES]: the state, the vault and ssh as shims in $T/bin; the VM in $T/vm (its home, its systemctl, and the unit's nvim, init
# file, mason.nvim and PATH directory). The unit lists NAMES (default: a b c d); give each a version with `pkg`.
world() {
  local names=${1:-a b c d}
  mkdir -p "$T/bin" "$T/store" "$T/tmp" "$T/vm/home" "$T/vm/bin" "$T/vm/store/mason.nvim" "$T/vm/store/toolbin" "$T/vm/latest"
  printf '%s' "$VMS" >"$T/store/TF_VAR_vms"
  : >"$T/vm/store/init.lua"
  cat >"$T/bin/secretspec" <<'EOF'
#!/bin/sh
case "$1" in run) shift; [ "$1" = -- ] && shift; TF_VAR_vms=$(cat "$STUB_DIR/TF_VAR_vms") exec "$@" ;; esac
EOF
  cat >"$T/bin/terragrunt" <<'EOF'
#!/bin/sh
printf '{"testvm-alpha":{"ip":"203.0.113.10"},"testvm-clean":{"ip":"203.0.113.11"}}'
EOF
  cat >"$T/bin/ssh" <<'EOF'
#!/bin/sh
# every call is logged twice: as given, and as host + command (options with a value skipped)
printf '%s\n' "$*" >>"$STUB_SSHRAW"
while [ $# -gt 0 ]; do
  case "$1" in
    -o | -l | -p | -i | -F | -J | -E | -S | -c | -m) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
host=$1
shift
printf 'ssh %s %s\n' "$host" "$*" >>"$STUB_SSHLOG"
case "$host" in
  *@203.0.113.10 | *@203.0.113.11)
    case "$*" in
      true)
        case "${STUB_HOSTKEY:-pinned}" in
          unpinned) echo "Host key verification failed." >&2; exit 255 ;;
          changed) echo "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!" >&2; exit 255 ;;
          down) echo "ssh: connect to host: Operation timed out" >&2; exit 255 ;;
        esac
        exit 0 ;;
      *)
        [ -z "${STUB_SSH_DROP:-}" ] || { echo "Connection reset" >&2; exit 255; }
        cd "$STUB_VM_HOME" && HOME="$STUB_VM_HOME" PATH="$STUB_VM_BIN:$PATH" exec bash -c "$*" ;;
    esac ;;
  *) echo "unexpected host $host" >&2; exit 99 ;;
esac
EOF
  cat >"$T/vm/bin/systemctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$STUB_SYSTEMCTL_LOG"
[ "$1" = --user ] || exit 9
shift
case "$1 $2" in
  "cat mason-lsp-install")
    [ -z "${STUB_NO_UNIT:-}" ] || { echo "No files found for mason-lsp-install.service." >&2; exit 1; }
    printf '# %s/.config/systemd/user/mason-lsp-install.service\n[Unit]\nDescription=Install\n\n[Service]\nEnvironment=PATH=%s\nExecStart=%s\nRestart=on-failure\n' \
      "$HOME" "$STUB_UPATH" "$STUB_EXECSTART" ;;
  "is-active mason-lsp-install")
    s=${STUB_ACTIVE:-inactive}
    echo "$s"
    [ "$s" = active ] && exit 0
    exit 3 ;;
  "show mason-lsp-install")
    [ "$3 $4 $5" = "-p Environment --value" ] || exit 9
    printf 'PATH=%s MASON_NVIM=%s\n' "$STUB_UPATH" "$STUB_UNVIM" ;;
  *) exit 9 ;;
esac
EOF
  cat >"$T/vm/store/nvim" <<'EOF'
#!/bin/sh
# first the environment and arguments it was given, then a PATH of its own for its own commands
printf 'PATH=%s MASON_NVIM=%s XDG_CONFIG_HOME=%s XDG_CACHE_HOME=%s npm_config_cache=%s GOPATH=%s GOFLAGS=%s CARGO_HOME=%s cwd=%s args=%s\n' \
  "$PATH" "${MASON_NVIM:-}" "${XDG_CONFIG_HOME:-}" "${XDG_CACHE_HOME:-}" "${npm_config_cache:-}" "${GOPATH:-}" "${GOFLAGS:-}" "${CARGO_HOME:-}" "$PWD" "$*" >>"$STUB_NVIM_ENV"
PATH=$STUB_REAL_PATH
mason=${XDG_DATA_HOME:-$HOME/.local/share}/nvim/mason
cmd=
for a in "$@"; do
  case $a in "+luafile "* | "+MasonInstall "*) cmd=$a ;; esac
done
case $cmd in
  "+luafile "*)
    echo "query refresh=${MASON_UPDATE_REFRESH:-}" >>"$STUB_NVIM_LOG"
    [ -s "${cmd#+luafile }" ] || { echo "no query file" >&2; exit 1; }
    # noise that a parser of untagged lines would take for versions: a package name in the first and in the second word
    echo "a 0 9"
    echo "warning a 0 9"
    for n in ${MASON_UPDATE_NAMES:-}; do
      case " ${STUB_OMIT:-} " in *" $n "*) continue ;; esac
      case " ${STUB_UNKNOWN:-} " in *" $n "*) echo "mason-version $n ? ?"; continue ;; esac
      r=$mason/packages/$n/mason-receipt.json
      if [ -f "$r" ]; then i=$(sed -n 's/.*"version":"\([^"]*\)".*/\1/p' "$r"); else i=-; fi
      echo "mason-version $n $i $(cat "$STUB_LATEST/$n")"
    done
    # a failed refresh after the (stale) versions were printed: the exit status alone must stop the installs
    if [ "${MASON_UPDATE_REFRESH:-}" = 1 ] && [ -n "${STUB_REFRESH_FAIL:-}" ]; then
      echo "mason-update: registry update failed" >&2
      exit 1
    fi ;;
  "+MasonInstall "*)
    n=${cmd#+MasonInstall }
    echo "install $n" >>"$STUB_NVIM_LOG"
    echo "Downloading file for $n"
    echo "Error detected while processing command line: chatter of $n" >&2
    case " ${STUB_FAIL:-} " in *" $n "*) echo "Package $n failed" >&2; exit 1 ;; esac
    case " ${STUB_STUCK:-} " in *" $n "*) exit 0 ;; esac
    mkdir -p "$mason/packages/$n"
    printf '{"name":"%s","version":"%s"}' "$n" "$(cat "$STUB_LATEST/$n")" >"$mason/packages/$n/mason-receipt.json" ;;
  *) echo "unexpected nvim call: $*" >&2; exit 9 ;;
esac
EOF
  chmod +x "$T/bin/"* "$T/vm/bin/"* "$T/vm/store/nvim"
  : >"$T/sshlog"
  : >"$T/sshraw"
  : >"$T/systemctl.log"
  : >"$T/nvim.log"
  : >"$T/nvim.env"
  unset XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME
  export STUB_REAL_PATH=$PATH
  export STUB_DIR="$T/store" STUB_SSHLOG="$T/sshlog" STUB_SSHRAW="$T/sshraw" STUB_VM_HOME="$T/vm/home" STUB_VM_BIN="$T/vm/bin" \
    STUB_SYSTEMCTL_LOG="$T/systemctl.log" STUB_NVIM_LOG="$T/nvim.log" STUB_NVIM_ENV="$T/nvim.env" STUB_LATEST="$T/vm/latest" \
    STUB_UPATH="$T/vm/store/toolbin" STUB_UNVIM="$T/vm/store/mason.nvim" TMPDIR="$T/tmp" PATH="$T/bin:$PATH" \
    STUB_EXECSTART="$T/vm/store/mason-lsp-install $HASH $T/vm/store/nvim $T/vm/store/init.lua $names"
}
MASON() { echo "$T/vm/home/.local/share/nvim/mason"; }
WORK() { echo "$T/vm/home/.cache/dotfiles/mason-lsp-update"; }
# pkg NAME INSTALLED LATEST: the registry has LATEST; INSTALLED `-` is a package that has no receipt
pkg() {
  printf '%s' "$3" >"$T/vm/latest/$1"
  [ "$2" = - ] && return 0
  mkdir -p "$(MASON)/packages/$1"
  printf '{"name":"%s","version":"%s"}' "$1" "$2" >"$(MASON)/packages/$1/mason-receipt.json"
}
# installed NAME: the version of its receipt, or `-`
installed() {
  local r
  r=$(MASON)/packages/$1/mason-receipt.json
  if [ -f "$r" ]; then sed -n 's/.*"version":"\([^"]*\)".*/\1/p' "$r"; else echo -; fi
}
# run [NAME]: the script as the recipe calls it; stdout and stderr in $T/out and $T/err; the exit status is printed
run() { bash "$SCRIPT" "${1:-testvm-alpha}" "$ROOT" >"$T/out" 2>"$T/err"; echo $?; }
nvim_calls() { paste -sd '|' "$T/nvim.log"; }
vm_calls() { grep -vc ' true$' "$T/sshlog"; }

test_updates_only_the_servers_behind_the_registry_and_says_so() {
  world
  pkg a 1.0 1.0
  pkg b 1.0 2.0
  pkg c - 3.0
  pkg d 5 5
  assert_rc "run" "$(run)" 0
  assert_eq "a refreshing query, one install per server behind, a checking query" "query refresh=1|install b|install c|query refresh=0" "$(nvim_calls)"
  assert_eq "b is at the registry's version" 2.0 "$(installed b)"
  assert_eq "c is installed" 3.0 "$(installed c)"
  assert_eq "a is untouched" 1.0 "$(installed a)"
  assert_eq "d is untouched" 5 "$(installed d)"
  assert_has "says what b went from and to" "$T/out" "b 1.0 -> 2.0"
  assert_has "says that c was not installed before" "$T/out" "c (none) -> 3.0"
  assert_lacks "says nothing of an update of a" "$T/out" "a 1.0 ->"
  assert_has "says how many of how many" "$T/out" "updated 2 of 4"
  assert_eq "stderr is empty" "" "$(cat "$T/err")"
  assert_lacks "Mason's output of an install that worked is not shown" "$T/out" "Downloading file for b"
}

test_nothing_behind_the_registry_installs_nothing() {
  world "a b"
  pkg a 1.0 1.0
  pkg b 2.0 2.0
  assert_rc "run" "$(run)" 0
  assert_eq "only the refreshing query" "query refresh=1" "$(nvim_calls)"
  assert_has "says so" "$T/out" "all 2 servers are at the registry's version"
}

test_a_failed_install_does_not_stop_the_others_and_fails_the_run() {
  world
  pkg a 1 1
  pkg b 1 2
  pkg c 1 3
  pkg d 1 1
  export STUB_FAIL=b
  assert_rc "run" "$(run)" 1
  assert_eq "c is tried after b failed, and both are checked" "query refresh=1|install b|install c|query refresh=0" "$(nvim_calls)"
  assert_eq "b keeps its version" 1 "$(installed b)"
  assert_eq "c is updated" 3 "$(installed c)"
  assert_has "names b in the end" "$T/err" "failed: b"
  assert_has "reports c" "$T/out" "c 1 -> 3"
  assert_has "shows the end of b's own output" "$T/err" "Package b failed"
  assert_lacks "not the output of c, whose install worked (stderr)" "$T/err" "chatter of c"
  assert_lacks "not the output of c, whose install worked (stdout)" "$T/out" "Downloading file for c"
}

test_an_install_that_leaves_the_old_version_fails_the_run() {
  world "a b"
  pkg a 1 1
  pkg b 1 2
  export STUB_STUCK=b
  assert_rc "run" "$(run)" 1
  assert_has "says what b is and what the registry has" "$T/err" "b is 1 after its install, the registry has 2"
  assert_has "names b in the end" "$T/err" "failed: b"
  assert_lacks "does not report b as updated" "$T/out" "b 1 -> "
}

test_a_failed_registry_refresh_installs_nothing() {
  world
  pkg a 1 1
  pkg b 1 2
  pkg c 1 1
  pkg d 1 1
  export STUB_REFRESH_FAIL=1
  assert_rc "run" "$(run)" 1
  assert_eq "only the query that failed" "query refresh=1" "$(nvim_calls)"
  assert_has "says nothing was installed" "$T/err" "nothing was installed"
  assert_eq "b keeps its version" 1 "$(installed b)"
}

test_an_answer_that_misses_a_server_installs_nothing() {
  world
  pkg a 1 2
  pkg b 1 2
  pkg c 1 2
  pkg d 1 2
  export STUB_OMIT=c
  assert_rc "run" "$(run)" 1
  assert_eq "no install" "query refresh=1" "$(nvim_calls)"
  assert_has "names the server" "$T/err" "did not answer for c"
}

test_a_server_the_registry_no_longer_has_fails_the_run_but_the_others_are_updated() {
  world
  pkg a 1 1
  pkg b 1 2
  pkg c 1 1
  pkg d 1 1
  export STUB_UNKNOWN=d
  assert_rc "run" "$(run)" 1
  assert_eq "b is updated, d is not tried" "query refresh=1|install b|query refresh=0" "$(nvim_calls)"
  assert_has "says why d is not updated" "$T/err" "d is not in the Mason registry"
  assert_has "names d in the end" "$T/err" "failed: d"
  assert_eq "b is updated" 2 "$(installed b)"
}

test_only_the_registry_failure_fails_a_run_with_nothing_behind() {
  world "a d"
  pkg a 1 1
  pkg d 1 1
  export STUB_UNKNOWN=d
  assert_rc "run" "$(run)" 1
  assert_eq "no install" "query refresh=1" "$(nvim_calls)"
  assert_has "names d in the end" "$T/err" "failed: d"
}

test_refused_while_the_install_service_runs_but_not_after_it_failed() {
  local s
  for s in active activating deactivating; do
    world "a b"
    pkg a 1 1
    pkg b 1 2
    export STUB_ACTIVE=$s
    assert_rc "refused while $s" "$(run)" 1
    assert_has "says so ($s)" "$T/err" "mason-lsp-install is $s"
    assert_eq "nvim never ran ($s)" "" "$(nvim_calls)"
  done
  world "a b"
  pkg a 1 1
  pkg b 1 2
  export STUB_ACTIVE=failed
  assert_rc "runs after a failed install" "$(run)" 0
  assert_eq "b is updated" 2 "$(installed b)"
  unset STUB_ACTIVE
}

test_refused_when_the_mason_piece_is_not_deployed() {
  world
  export STUB_NO_UNIT=1
  assert_rc "run" "$(run)" 1
  assert_has "names the option" "$T/err" "dotfiles.agent.mason.enable"
  assert_eq "nvim never ran" "" "$(nvim_calls)"
  unset STUB_NO_UNIT
}

test_a_bad_execstart_runs_nothing() {
  local e
  for e in \
    "$T/vm/store/mason-lsp-install $HASH $T/vm/store/nvim $T/vm/store/init.lua" \
    "$T/vm/store/mason-lsp-install $HASH $T/vm/store/nonvim $T/vm/store/init.lua a" \
    "$T/vm/store/mason-lsp-install $HASH $T/vm/store/nvim $T/vm/store/noinit.lua a" \
    "$T/vm/store/mason-lsp-install $HASH $T/vm/store/nvim $T/vm/store/init.lua a b;touch" \
    "$T/vm/store/mason-lsp-install $HASH $T/vm/store/nvim $T/vm/store/init.lua a ../b"; do
    world
    pkg a 1 2
    export STUB_EXECSTART=$e
    assert_rc "refused: ${e##*/store/}" "$(run)" 1
    assert_eq "nvim never ran: ${e##*/store/}" "" "$(nvim_calls)"
  done
}

test_nvim_gets_the_units_path_and_mason_nvim_and_its_caches_go_to_a_work_directory_that_is_removed() {
  world "a b"
  pkg a 1 1
  pkg b 1 2
  local n
  assert_rc "run" "$(run)" 0
  n=$(grep -c '' "$T/nvim.env")
  assert_eq "three nvim runs" 3 "$n"
  assert_eq "each with exactly the unit's PATH" "$n" "$(grep -c "^PATH=$T/vm/store/toolbin MASON_NVIM=" "$T/nvim.env")"
  assert_eq "each with the unit's MASON_NVIM" "$n" "$(grep -c " MASON_NVIM=$T/vm/store/mason.nvim " "$T/nvim.env")"
  assert_eq "each with the caches in the work directory" "$n" "$(grep -c " XDG_CONFIG_HOME=$(WORK)/config XDG_CACHE_HOME=$(WORK)/cache npm_config_cache=$(WORK)/npm GOPATH=$(WORK)/go GOFLAGS=-modcacherw CARGO_HOME=$(WORK)/cargo cwd=$(WORK) " "$T/nvim.env")"
  assert_eq "each headless, with the unit's init file and nothing else" "$n" "$(grep -c " args=--headless -u $T/vm/store/init.lua -i NONE --noplugin +" "$T/nvim.env")"
  assert_has "the install is MasonInstall of b, then quit" "$T/nvim.env" " args=--headless -u $T/vm/store/init.lua -i NONE --noplugin +MasonInstall b +qa"
  assert_absent "the work directory is removed" "$(WORK)"
  assert_absent "no ~/.config on the VM" "$T/vm/home/.config"
  assert_eq "nothing is left in the Mac's temp directory" 0 "$(find "$T/tmp" -mindepth 1 | grep -c '')"
}

test_the_work_directory_is_removed_after_a_failure_and_one_left_behind_is_cleared_first() {
  world "a b"
  pkg a 1 1
  pkg b 1 2
  mkdir -p "$(WORK)/go/pkg/mod"
  : >"$(WORK)/go/pkg/mod/left"
  chmod -R a-w "$(WORK)/go"
  export STUB_FAIL=b
  assert_rc "run" "$(run)" 1
  assert_absent "the work directory is removed, a read-only leftover included" "$(WORK)"
  unset STUB_FAIL
}

test_systemctl_is_only_asked_never_told() {
  world "a b"
  pkg a 1 1
  pkg b 1 2
  assert_rc "run" "$(run)" 0
  assert_eq "only cat, is-active and show of the unit" 0 "$(grep -vcxE -- '--user (cat|is-active) mason-lsp-install|--user show mason-lsp-install -p Environment --value' "$T/systemctl.log")"
  assert_has "the unit is read" "$T/systemctl.log" "--user cat mason-lsp-install"
}

test_the_mac_sends_the_remote_script_with_the_options_of_vm_sync_and_never_prints_the_address() {
  world "a b"
  pkg a 1 1
  pkg b 1 2
  assert_rc "run" "$(run)" 0
  assert_eq "two ssh calls: the host key check and the remote script" 2 "$(grep -c '' "$T/sshraw")"
  assert_eq "both with the options of vm-sync, as the agent user" 2 "$(grep -c "^-o BatchMode=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no -o ConnectTimeout=10 lex@$ADDR " "$T/sshraw")"
  sed -n "s/.*printf %s '\([A-Za-z0-9+\/=]*\)'.*/\1/p" "$T/sshlog" | base64 -d >"$T/sent" 2>/dev/null
  if cmp -s "$T/sent" "$REMOTE"; then ok "the remote script travels whole"; else bad "the remote script travels whole" "decoded payload differs from $REMOTE"; fi
  assert_lacks "stdout never holds the address" "$T/out" "$ADDR"
  assert_lacks "stderr never holds the address" "$T/err" "$ADDR"
}

test_a_host_key_that_is_not_pinned_or_changed_is_refused_before_anything_is_sent() {
  local k
  for k in unpinned changed; do
    world "a b"
    pkg a 1 2
    export STUB_HOSTKEY=$k
    assert_rc "refused ($k)" "$(run)" 1
    assert_has "says why ($k)" "$T/err" "not pinned"
    assert_eq "nothing was sent ($k)" 0 "$(vm_calls)"
  done
  unset STUB_HOSTKEY
}

test_a_vm_that_cannot_be_reached_or_drops_the_connection_is_a_failure() {
  world "a b"
  pkg a 1 2
  export STUB_HOSTKEY=down
  assert_rc "down" "$(run)" 1
  assert_has "says it cannot log in" "$T/err" "cannot log in to testvm-alpha"
  assert_eq "nothing was sent" 0 "$(vm_calls)"
  unset STUB_HOSTKEY
  world "a b"
  pkg a 1 2
  export STUB_SSH_DROP=1
  assert_rc "dropped" "$(run)" 1
  assert_has "says the connection was lost" "$T/err" "lost the ssh connection"
  unset STUB_SSH_DROP
}

test_a_vm_of_the_clean_role_or_an_unknown_vm_is_refused() {
  world
  assert_rc "clean" "$(run testvm-clean)" 1
  assert_has "says why" "$T/err" "clean role"
  assert_rc "unknown" "$(run nosuchvm)" 1
  assert_eq "no ssh call at all" 0 "$(grep -c '' "$T/sshraw")"
}

test_the_agent_user_is_the_one_of_the_other_recipes() {
  world "a b"
  pkg a 1 1
  pkg b 1 1
  assert_rc "run with VM_AGENT_USER" "$(VM_AGENT_USER=agentx run)" 0
  assert_eq "both calls log in as that user" 2 "$(grep -c " agentx@$ADDR " "$T/sshraw")"
}

test_bad_arguments_start_nothing() {
  world
  local RC n
  RC=0
  bash "$SCRIPT" >"$T/out" 2>"$T/err" || RC=$?
  assert_rc "no argument" "$RC" 2
  assert_has "usage" "$T/err" "usage"
  for n in 'bad name' '-x' 'a;b' '../x' ''; do
    RC=0
    bash "$SCRIPT" "$n" "$ROOT" >"$T/out" 2>"$T/err" || RC=$?
    assert_rc "name $(printf %q "$n")" "$RC" 1
  done
  RC=0
  bash "$REMOTE" extra >"$T/out" 2>"$T/err" || RC=$?
  assert_rc "the remote script takes no argument" "$RC" 2
  assert_eq "no ssh call" 0 "$(grep -c '' "$T/sshraw")"
}

test_the_justfile_recipe_and_the_test_list_name_the_script() {
  assert_has "the recipe calls the script with the VM name and the repo" "$ROOT/justfile" 'vm-mason-update.sh" {{quote(name)}} "{{justfile_directory()}}"'
  assert_has "the recipe is named vm-mason-update and takes the VM name" "$ROOT/justfile" 'vm-mason-update name:'
  assert_has "just test-infra runs this file" "$ROOT/justfile" 'bash infra/vm-mason-update_test.sh'
}

# macOS's TMPDIR ends in a slash: keep the fixture paths free of a double slash, which the shell's PWD drops
export TMPDIR=${TMPDIR:-/tmp}
TMPDIR=${TMPDIR%/}
tl_init_pure
tl_run_all
tl_done
