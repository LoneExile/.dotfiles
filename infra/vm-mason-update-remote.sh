#!/usr/bin/env bash
# Bring the Mason language servers of this agent VM to the Mason registry's current versions. Runs on the VM as the agent user:
# infra/vm-mason-update.sh (the justfile recipe `vm-mason-update`) sends it over ssh. No arguments.
#   1. Everything comes from the install service mason-lsp-install (home/linux/mason-lsp-install.sh), read with the login PATH
#      before anything else: its ExecStart names Neovim, the init file and the packages of home/omp/mason-lsp.txt, its Environment
#      the PATH of the installs and MASON_NVIM. Refused when the unit is missing (the Mason piece is not deployed) or running (its
#      install takes Mason's lock). The unit is only read: never started, stopped or changed, and its stamp is not touched.
#   2. One headless Neovim with that init file (mason.nvim and nothing else) refreshes the registry and prints, per package, the
#      installed and the latest version. A failed refresh, or an answer that misses a package, installs nothing.
#   3. Only the packages whose installed version is not the latest are installed again, each by its own `MasonInstall`, which
#      installs the registry's version over the old one (Mason builds it in a temporary directory and replaces the old install only
#      when that worked). One failure neither stops nor hides the others. A second query then checks each of them.
#   4. The caches of npm, go and cargo go to a work directory under ~/.cache/dotfiles that is removed at the end, as in the service.
#      Nothing is uninstalled; a package that the registry no longer has is named and left as it is.
# Exit: 0 every package is at the registry's version, 1 refused or something failed (named on stderr), 2 usage.
set -uo pipefail

mu_die() {
  printf 'vm-mason-update: %s\n' "$1" >&2
  exit 1
}
[ $# -eq 0 ] || {
  echo "usage: vm-mason-update-remote.sh" >&2
  exit 2
}

unit=mason-lsp-install
unitfile=$(systemctl --user cat "$unit" 2>/dev/null) ||
  mu_die "this VM has no user unit $unit: the Mason piece (dotfiles.agent.mason.enable) is not deployed here"
state=$(systemctl --user is-active "$unit" 2>/dev/null) # exits 3 when it is not active, which is what this wants
case $state in
  inactive | failed) ;;
  *) mu_die "$unit is $state: its install holds Mason's lock; wait until it is done (journalctl --user -u $unit), then run this again" ;;
esac

# ExecStart=<script> <sha256 of the list> <nvim> <init.lua> <package>...
exec_line=
while IFS= read -r line; do
  case $line in ExecStart=*) exec_line=${line#ExecStart=} ;; esac
done <<<"$unitfile"
read -r -a argv <<<"$exec_line"
bad_exec() { mu_die "the ExecStart of $unit is not <script> <hash> <nvim> <init.lua> <package>... ($1): nothing was run"; }
[ ${#argv[@]} -ge 5 ] || bad_exec "no package"
nvim=${argv[2]}
init=${argv[3]}
names=("${argv[@]:4}")
[ -x "$nvim" ] && [ ! -d "$nvim" ] || bad_exec "nvim is not an executable file"
[ -f "$init" ] || bad_exec "the init file is missing"
for n in "${names[@]}"; do
  [[ $n =~ ^[a-z0-9][a-z0-9._-]*$ ]] || bad_exec "not a plain package name: $(printf '%q' "$n")"
done

upath=
unvim=
read -r -a envw <<<"$(systemctl --user show "$unit" -p Environment --value)"
for kv in ${envw[@]+"${envw[@]}"}; do
  case $kv in
    PATH=*) upath=${kv#PATH=} ;;
    MASON_NVIM=*) unvim=${kv#MASON_NVIM=} ;;
  esac
done
[ -n "$upath" ] && [ -d "$unvim" ] || mu_die "the Environment of $unit has no PATH or no MASON_NVIM directory: nothing was run"

work=${XDG_CACHE_HOME:-$HOME/.cache}/dotfiles/mason-lsp-update
# go makes its module cache read-only; the chmod lets rm through. bash runs the EXIT trap also on SIGTERM and when ssh goes away.
cleanup() {
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
cleanup
mkdir -p "$work" || mu_die "cannot create $work"
cd "$work" || mu_die "cannot enter $work"

# The query: refresh the registry when MASON_UPDATE_REFRESH is 1 (as :MasonUpdate does in headless mode), then print
# "mason-version <name> <installed version or -> <latest version>" per package of MASON_UPDATE_NAMES ("? ?" for both versions of one
# that the registry does not have). Only lines with that tag are read: anything else nvim prints cannot pass for a version. Any error
# exits 1, so that nothing is installed on a guess.
cat >"$work/query.lua" <<'LUA'
local function run()
  local registry = require "mason-registry"
  if vim.env.MASON_UPDATE_REFRESH == "1" then
    local a = require "mason-core.async"
    local ok, result
    a.run_blocking(function()
      ok, result = a.wait(registry.update)
      a.scheduler()
    end)
    if not ok then
      error("registry update failed: " .. tostring(result))
    end
  end
  for _, name in ipairs(vim.split(vim.env.MASON_UPDATE_NAMES or "", " ", { trimempty = true })) do
    local found, pkg = pcall(registry.get_package, name)
    if found then
      io.stdout:write(("mason-version %s %s %s\n"):format(name, pkg:get_installed_version() or "-", pkg:get_latest_version()))
    else
      io.stdout:write(("mason-version %s ? ?\n"):format(name))
    end
  end
  io.stdout:flush()
end
local ok, err = pcall(run)
if not ok then
  io.stderr:write("vm-mason-update: " .. tostring(err) .. "\n")
  vim.cmd "1cq"
end
LUA

menv=(PATH="$upath" MASON_NVIM="$unvim" XDG_CONFIG_HOME="$work/config" XDG_CACHE_HOME="$work/cache" npm_config_cache="$work/npm"
  GOPATH="$work/go" GOFLAGS=-modcacherw CARGO_HOME="$work/cargo" MASON_UPDATE_NAMES="${names[*]}")
# query REFRESH FILE: the versions, into FILE
query() { env "${menv[@]}" MASON_UPDATE_REFRESH="$1" "$nvim" --headless -u "$init" -i NONE --noplugin "+luafile $work/query.lua" +qa >"$2"; }
# version FILE NAME COLUMN: the installed (2) or latest (3) version of NAME in FILE; fails when NAME has no tagged line
version() {
  local tag n i l
  while read -r tag n i l; do
    if [ "$tag" = mason-version ] && [ "$n" = "$2" ]; then
      if [ "$3" = 2 ]; then echo "$i"; else echo "$l"; fi
      return 0
    fi
  done <"$1"
  return 1
}
shown() { if [ "$1" = - ]; then echo "(none)"; else echo "$1"; fi; }
failed=()
fail() {
  local f
  for f in ${failed[@]+"${failed[@]}"}; do [ "$f" = "$1" ] && return 0; done
  failed+=("$1")
}

query 1 "$work/before" || mu_die "the registry refresh or the version query failed (see above): nothing was installed"
behind=()
for n in "${names[@]}"; do
  have=$(version "$work/before" "$n" 2) || mu_die "the version query did not answer for $n: nothing was installed"
  want=$(version "$work/before" "$n" 3)
  if [ "$want" = "?" ]; then
    echo "vm-mason-update: $n is not in the Mason registry (renamed or removed?): left as it is" >&2
    fail "$n"
  elif [ "$have" != "$want" ]; then
    behind+=("$n")
  fi
done

if [ ${#behind[@]} -eq 0 ]; then
  [ ${#failed[@]} -eq 0 ] || mu_die "failed: ${failed[*]}"
  echo "vm-mason-update: all ${#names[@]} servers are at the registry's version"
  exit 0
fi

for n in "${behind[@]}"; do
  echo "vm-mason-update: installing $n ($(shown "$(version "$work/before" "$n" 2)") -> $(version "$work/before" "$n" 3))"
  # Mason streams the whole install (a build's package list, an archive's file list: about 2000 lines for the 19 servers), and
  # nvim calls its stderr "Error detected" even when the install works. So it goes to a log, shown only when the install failed.
  env "${menv[@]}" "$nvim" --headless -u "$init" -i NONE --noplugin "+MasonInstall $n" +qa >"$work/install-$n.log" 2>&1
  rc=$?
  if [ $rc -ne 0 ]; then
    echo "vm-mason-update: nvim exited with status $rc for $n; the end of its output:" >&2
    tail -n 40 "$work/install-$n.log" >&2
    fail "$n"
  fi
done

query 0 "$work/after" || mu_die "the version check after the installs failed (see above)"
updated=0
for n in "${behind[@]}"; do
  old=$(version "$work/before" "$n" 2)
  want=$(version "$work/before" "$n" 3)
  now=$(version "$work/after" "$n" 2) || now="?"
  if [ "$now" = "$want" ]; then
    echo "vm-mason-update: $n $(shown "$old") -> $now"
    updated=$((updated + 1))
  else
    echo "vm-mason-update: $n is $(shown "$now") after its install, the registry has $want" >&2
    fail "$n"
  fi
done

[ ${#failed[@]} -eq 0 ] || mu_die "failed: ${failed[*]}; updated $updated of ${#names[@]}, and the servers not named are at the registry's version"
echo "vm-mason-update: updated $updated of ${#names[@]} servers; restart open omp sessions to use the new versions"
