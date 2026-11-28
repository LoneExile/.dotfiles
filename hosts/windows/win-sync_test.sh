#!/usr/bin/env bash
# Tests for hosts/windows/win-sync.sh and win-render.py: the bundle the Mac sends to a Windows host. ssh, scp,
# secretspec and nix are stubs (bin/<name> -> stub) that keep their state in $T/st: the vault is a directory of
# files, scp keeps what it was sent, ssh answers the host key probe and records the PowerShell command. The
# data is the repo's own (hosts/windows/rex, home/omp, home/tern); the Mac's SSH settings, Tern host list, Tern
# known_hosts, own Tern identity (tern remote host-key) and skills library are fixtures. apply.ps1 itself runs only
# on Windows (README: Windows hosts).
# shellcheck disable=SC2088,SC2016 # a literal ~ and ${...} are the text these tests expect
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck source=../../home/secretspec/testlib.sh
. "$ROOT/home/secretspec/testlib.sh" || exit 1
# Fixture Tern endpoint ids: the Mac's own, one already in its host list, and two the Mac pinned: one with the
# key of a listed address (linked: its pin goes along), one with the key of an address not listed.
EID=$(printf 'a%.0s' $(seq 64))
EID2=$(printf 'b%.0s' $(seq 64))
EID3=$(printf 'c%.0s' $(seq 64))
EID4=$(printf 'd%.0s' $(seq 64))

write_stub() {
  cat >"$T/stub" <<'STUB'
#!/usr/bin/env bash
S=${STUB_STATE:?}
name=$(basename "$0")
printf '%s %s\n' "$name" "$*" >>"$S/argv"
case $name in
  secretspec)
    f=$S/vault/$2
    echo "secretspec $1 $2" >>"$S/calls"
    case $1 in
      get)
        if [ -f "$f" ]; then cat "$f"
        elif [ "$2" = WIN_SSH_KEYS ] || [ "$2" = WSL_LLM_KEYS ] || [ "$2" = VM_HINDSIGHT ]; then printf '{}'
        else echo "secret $2 not found" >&2; exit 1; fi ;;
      set) cat >"$f" ;;
    esac ;;
  nix) cat "$S/ssh-settings.json" ;;
  python3)
    if [[ ${1:-} == */vm-hindsight-health.py ]]; then cat >/dev/null; exit 0; fi
    exec "${REAL_PY:?}" "$@" ;;
  tern) printf '{"endpoint_id":"%s","fingerprint":"SHA256:mac"}\n' "$(cat "$S/eid")" ;;
  ssh)
    while [[ ${1:-} == -o ]]; do shift 2; done
    target=$1
    shift
    if [ "$*" = "exit 0" ]; then
      case $(cat "$S/probe") in
        unpinned) echo "Host key verification failed." >&2; exit 255 ;;
        down) echo "ssh: connect to host $target port 22: Operation timed out" >&2; exit 255 ;;
      esac
      exit 0
    fi
    printf '%s\n' "$*" >"$S/remote-cmd"
    echo "ssh $target apply" >>"$S/calls"
    exit "$(cat "$S/remote-rc")" ;;
  scp)
    while [[ ${1:-} == -* ]]; do case $1 in -o) shift 2 ;; *) shift ;; esac; done
    cp "$1" "$S/sent.tgz"
    echo "scp $2" >>"$S/calls" ;;
esac
STUB
  chmod +x "$T/stub"
}

# set_allow VALUE: the host's env file on the Mac (~/.config/dotfiles/win-sync-rex.env), WSL_ALLOW_SUBNETS=VALUE.
set_allow() {
  mkdir -p "$T_HOME/.config/dotfiles"
  printf 'OTHER=1\nWSL_ALLOW_SUBNETS=%s\n' "$1" >"$T_HOME/.config/dotfiles/win-sync-rex.env"
}

# world: the stubs, a vault with OMP_ENV, the Mac's SSH settings, Tern pins and a skills library.
world() {
  S=$T/st
  mkdir -p "$S/vault" "$T/tern" "$T/skills/alpha" "$T/skills/beta" "$T/skills/notes"
  write_stub
  for c in ssh scp secretspec nix tern python3; do ln -sf "$T/stub" "$T_SHIM/$c"; done
  REAL_PY=$(command -v python3)
  export REAL_PY
  unset SYNC_ROOT
  echo "$EID" >"$S/eid"
  mkdir -p "$T_HOME/.ssh"
  ssh-keygen -q -t ed25519 -N '' -C mac@fixture -f "$T_HOME/.ssh/id_ed25519" </dev/null >/dev/null
  printf 'A_KEY=one\nB_KEY=two\n' >"$S/vault/OMP_ENV"
  echo ok >"$S/probe"
  echo 0 >"$S/remote-rc"
  : >"$S/calls"
  : >"$S/argv"
  cat >"$S/ssh-settings.json" <<'JSON'
{
  "*": {"data": {"header": "Host *", "User": "root", "AddKeysToAgent": "yes", "UseKeychain": "yes", "StrictHostKeyChecking": "no"}},
  "dxc.0dl.me": {"data": {"header": "Host dxc.0dl.me", "ProxyCommand": "cloudflared access ssh --hostname %h"}},
  "github.com": {"data": {"header": "Host github.com", "HostName": "ssh.github.com", "Port": 443}},
  "home 198.51.100.249": {"data": {"header": "Host home 198.51.100.249", "HostName": "198.51.100.249", "User": "le", "IdentityFile": "~/.ssh/id_crypt"}},
  "pxc_hermes": {"data": {"header": "Host pxc_hermes", "HostName": "198.51.100.29", "User": "ubuntu", "IdentityFile": "~/.ssh/id_ed25519"}},
  "pxc_lab": {"data": {"header": "Host pxc_lab", "HostName": "198.51.100.20", "IdentityFile": "~/.ssh/id_crypt"}},
  "pxc_root": {"data": {"header": "Host pxc_root", "HostName": "198.51.100.10", "IdentityFile": "~/.ssh/id_crypt"}},
  "px_lab": {"data": {"header": "Host px_lab", "HostName": "203.0.113.20", "IdentityFile": "~/.ssh/id_crypt"}},
  "px_root": {"data": {"header": "Host px_root", "HostName": "203.0.113.179", "IdentityFile": "~/.ssh/id_crypt"}}
}
JSON
  printf '%s SHA256:pinB\n198.51.100.29:8376 SHA256:pinA\n198.51.100.249:8377 SHA256:pinB\n198.51.100.249:8376 SHA256:other\n%s SHA256:other\n203.0.113.40:8376 SHA256:pinC\n' "$EID3" "$EID4" >"$T/tern/known_hosts"
  printf '# Remote hosts Tern connects to\nubuntu@198.51.100.29\nle@198.51.100.249:8377\thome\nlex@203.0.113.40\nuser@192.0.2.10\nme@%s\tother\n' "$EID2" >"$T/tern/hosts"
  echo '# alpha' >"$T/skills/alpha/SKILL.md"
  echo 'body' >"$T/skills/alpha/notes.md"
  ln -s /etc/hosts "$T/skills/alpha/outside"
  echo '# beta' >"$T/skills/beta/SKILL.md"
  echo 'not a skill' >"$T/skills/notes/README.md"
  set_allow "198.51.100.122, 198.51.100.0/24"
  export STUB_STATE=$S WIN_SYNC_TERN_DIR=$T/tern SYNC_SKILLS_SRC=$T/skills
  export HOME=$T_HOME TMPDIR=$T/tmp PATH=$T_SHIM:$PATH
}

# sync [ARG...]: run win-sync for rex; rc in $rc, the bundle unpacked into $T/b (when one was sent).
sync() {
  rm -rf "$T/b" "$S/sent.tgz"
  bash "${SYNC_ROOT:-$ROOT}/hosts/windows/win-sync.sh" rex user@192.0.2.10 "$@" >"$T/out" 2>"$T/err"
  rc=$?
  if [ -f "$S/sent.tgz" ]; then mkdir -p "$T/b" && tar -xzf "$S/sent.tgz" -C "$T/b"; fi
}

test_the_bundle_holds_every_file_files_tsv_installs() {
  world
  sync
  assert_rc "sync" "$rc" 0
  assert_eq "every source of files.tsv is in the bundle" "" \
    "$(cut -f2 "$T/b/files.tsv" | while read -r s; do [ -f "$T/b/$s" ] || echo "$s"; done)"
  assert_eq "the destinations" "~/.omp/agent/config.yml ~/.omp/agent/models.yml ~/.omp/agent/mcp.json ~/.omp/.env ~/.omp/plugins/package.json ~/.omp/plugins/bun.lock ~/.omp/plugins/omp-plugins.lock.json %APPDATA%/Tern/settings.json ~/.ssh/config ~/.ssh/id_ed25519 ~/.ssh/id_ed25519.pub ~/.wslconfig" \
    "$(cut -f3 "$T/b/files.tsv" | tr '\n' ' ' | sed 's/ $//')"
  assert_eq "the two secrets are mode secret" "~/.omp/.env ~/.ssh/id_ed25519" \
    "$(awk -F'\t' '$1=="secret"{print $3}' "$T/b/files.tsv" | tr '\n' ' ' | sed 's/ $//')"
  assert_eq ".env is the vault's, byte for byte" "$(shasum -a 256 <"$S/vault/OMP_ENV")" "$(shasum -a 256 <"$T/b/omp/env")"
  assert_eq "config.yml is the repo's" "$(shasum -a 256 <"$ROOT/home/omp/config.yml")" "$(shasum -a 256 <"$T/b/omp/config.yml")"
  assert_eq "the .pub belongs to the key" "$(ssh-keygen -y -f "$T/b/ssh/id_ed25519")" "$(cat "$T/b/ssh/id_ed25519.pub")"
  assert_eq "the winget ids, without comments" "Git.Git OpenJS.NodeJS.LTS Oven-sh.Bun Google.Chrome DEVCOM.JetBrainsMonoNerdFont" \
    "$(tr '\n' ' ' <"$T/b/winget.txt" | sed 's/ $//')"
  assert_has "apply.ps1 travels with it" "$T/b/apply.ps1" "Sync-Files"
  assert_eq "no macOS metadata in the archive" "" "$(tar -tzf "$S/sent.tgz" | grep -E '(^|/)\._' || true)"
}

test_the_skills_are_the_librarys_skill_directories_without_links() {
  world
  sync
  assert_rc "sync" "$rc" 0
  assert_eq "skills.txt" "alpha beta" "$(tr '\n' ' ' <"$T/b/skills.txt" | sed 's/ $//')"
  assert_eq "a skill's files" "body" "$(cat "$T/b/skills/alpha/notes.md")"
  assert_absent "a directory without SKILL.md stays out" "$T/b/skills/notes"
  assert_absent "a symbolic link stays out" "$T/b/skills/alpha/outside"
  assert_has "and says so" "$T/err" "leaving out the symbolic link alpha/outside"
}

test_mcp_servers_get_the_hosts_overrides() {
  world
  sync
  local m=$T/b/omp/mcp.json mac=$ROOT/home/omp/mcp.json ov=$ROOT/hosts/windows/rex/mcp-overrides.json
  assert_eq "the host drops some servers" "true" "$(jq '.drop | length > 0' "$ov")"
  assert_eq "dropped servers are gone" "" "$(jq -r --slurpfile o "$ov" '.mcpServers | keys[] | select(. as $k | $o[0].drop | index($k))' "$m")"
  assert_eq "a dropped server leaves disabledServers too" "" "$(jq -r --slurpfile o "$ov" '(.disabledServers // [])[] | select(. as $k | $o[0].drop | index($k))' "$m")"
  assert_eq "codegraph is replaced" "npx -y @colbymchenry/codegraph@latest serve --mcp" "$(jq -r '.mcpServers.codegraph | [.command] + .args | join(" ")' "$m")"
  assert_eq "no \${HOME} is left" "0" "$(grep -c '\${HOME}' "$m")"
  assert_eq "a server with no override is the Mac's" "$(jq -c '.mcpServers.drawio' "$mac")" "$(jq -c '.mcpServers.drawio' "$m")"
  assert_eq "the servers keep the Mac's order" "$(jq -r --slurpfile o "$ov" '.mcpServers | keys_unsorted[] | select(. as $k | $o[0].drop | index($k) | not)' "$mac" | tr '\n' ' ')" \
    "$(jq -r '.mcpServers | keys_unsorted[]' "$m" | tr '\n' ' ')"
}

test_ssh_config_has_the_listed_hosts_with_the_hosts_own_key() {
  world
  sync
  local c=$T/b/ssh/config
  assert_eq "the Host lines, Host * last" "Host github.com|Host home 198.51.100.249|Host pxc_hermes|Host pxc_lab|Host pxc_root|Host px_lab|Host px_root|Host *" \
    "$(grep '^Host ' "$c" | tr '\n' '|' | sed 's/|$//')"
  assert_eq "every IdentityFile is the host's own key" "~/.ssh/id_ed25519" "$(awk '$1=="IdentityFile"{print $2}' "$c" | sort -u)"
  assert_eq "one IdentityFile per block that had one" "6" "$(grep -c 'IdentityFile' "$c")"
  assert_lacks "no macOS-only option" "$c" "UseKeychain"
  assert_lacks "an unlisted host stays out" "$c" "cloudflared"
  assert_has "other options stay" "$c" "  Port 443"
  assert_has "the Mac's defaults stay" "$c" "  StrictHostKeyChecking no"
}

test_tern_gets_the_macs_host_list_without_the_host_itself_plus_the_mac() {
  world
  sync
  assert_rc "sync" "$rc" 0
  assert_eq "the Mac's lines, comment and the Windows host left out, then the Mac by endpoint id" \
    "$(printf 'ubuntu@198.51.100.29\nle@198.51.100.249:8377\thome\nlex@203.0.113.40\nme@%s\tother\n%s@%s\t%s' "$EID2" "$(id -un)" "$EID" "$(hostname -s)")" \
    "$(cat "$T/b/tern-hosts.txt")"
  assert_eq "one pin per address line, port 8376 when none, then the endpoint ids pinned with its key; none for an endpoint id line" \
    "$(printf '198.51.100.29:8376 SHA256:pinA\n198.51.100.249:8377 SHA256:pinB\n%s SHA256:pinB\n203.0.113.40:8376 SHA256:pinC' "$EID3")" "$(cat "$T/b/tern-pins.txt")"
}

test_without_the_macs_tern_endpoint_id_nothing_is_sent() {
  world
  echo not-an-id >"$S/eid"
  sync
  assert_rc "sync" "$rc" 1
  assert_has "says why" "$T/err" "cannot read this Mac's Tern endpoint id"
  assert_lacks "nothing is sent" "$S/calls" "scp"
}

test_a_tern_host_the_mac_never_pinned_stops_the_sync() {
  world
  printf '198.51.100.29:8376 SHA256:pinA\n' >"$T/tern/known_hosts"
  sync
  assert_rc "sync" "$rc" 1
  assert_has "says which host" "$T/err" "no pinned Tern host key for 198.51.100.249:8377"
  assert_lacks "nothing is sent" "$S/calls" "scp"
}

test_the_first_sync_makes_a_key_and_stores_it_the_next_reuses_it() {
  world
  sync
  assert_rc "first sync" "$rc" 0
  assert_eq "one write to the vault" "1" "$(grep -c 'secretspec set WIN_SSH_KEYS' "$S/calls")"
  assert_eq "the bundle holds the stored key" "$(jq -r .rex "$S/vault/WIN_SSH_KEYS")" "$(cat "$T/b/ssh/id_ed25519")"
  assert_has "the key's comment names the user and the host" "$T/b/ssh/id_ed25519.pub" "user@rex"
  local first
  first=$(shasum -a 256 <"$T/b/ssh/id_ed25519")
  sync
  assert_rc "second sync" "$rc" 0
  assert_eq "still one write" "1" "$(grep -c 'secretspec set WIN_SSH_KEYS' "$S/calls")"
  assert_eq "the same key" "$first" "$(shasum -a 256 <"$T/b/ssh/id_ed25519")"
}

test_check_passes_the_flag_and_never_makes_a_key() {
  world
  sync --check
  assert_rc "check, no key yet" "$rc" 1
  assert_has "says why" "$T/err" "no SSH key for rex"
  assert_lacks "no vault write" "$S/calls" "secretspec set"
  assert_lacks "nothing is sent" "$S/calls" "scp"
  sync
  assert_lacks "an apply has no -Check" "$S/remote-cmd" "-Check"
  sync --check
  assert_rc "check" "$rc" 0
  assert_has "a check has -Check" "$S/remote-cmd" "-Bundle \$d -Check"
  assert_has "the host deletes its copies" "$S/remote-cmd" "Remove-Item -Recurse -Force -LiteralPath \$d,\$t"
}

test_an_unpinned_host_key_stops_the_sync_before_any_secret_is_read() {
  world
  echo unpinned >"$S/probe"
  sync
  assert_rc "sync" "$rc" 1
  assert_has "says why" "$T/err" "never trusts a key on first use"
  assert_lacks "no vault read" "$S/calls" "secretspec"
  assert_lacks "nothing is sent" "$S/calls" "scp"
}

test_the_hosts_exit_code_is_the_syncs() {
  world
  echo 1 >"$S/remote-rc"
  sync
  assert_rc "sync" "$rc" 1
}

test_the_bundle_holds_wsl_json_with_the_image_hash_and_allow() {
  world
  sync
  assert_rc "sync" "$rc" 0
  assert_eq "the image sha256 is the host file's" "$(jq -r .image.sha256 "$ROOT/hosts/windows/rex/wsl.json")" "$(jq -r .image.sha256 "$T/b/wsl.json")"
  assert_eq "allow is the env file's list, spaces trimmed" '["198.51.100.122","198.51.100.0/24"]' "$(jq -c .allow "$T/b/wsl.json")"
  assert_eq "the rest of the host file is kept" "$(jq -c 'del(.allow, .flake)' "$T/b/wsl.json")" "$(jq -c . "$ROOT/hosts/windows/rex/wsl.json")"
  assert_eq "the flake is NAME-wsl" "rex-wsl" "$(jq -r .flake "$T/b/wsl.json")"
  assert_eq ".wslconfig is delivered through files.tsv" "file	wsl/wslconfig	~/.wslconfig" "$(grep wslconfig "$T/b/files.tsv")"
  assert_eq ".wslconfig content" "$(printf '[wsl2]\nnetworkingMode=mirrored\nguiApplications=false\n\n[general]\ninstanceIdleTimeout=-1\n')" "$(cat "$T/b/wsl/wslconfig")"
}

test_without_allowed_subnets_the_bundle_still_goes_with_an_empty_allow_and_the_sync_fails() {
  world
  rm "$T_HOME/.config/dotfiles/win-sync-rex.env"
  sync
  assert_rc "unset" "$rc" 1
  assert_has "names the variable" "$T/err" "WSL_ALLOW_SUBNETS"
  assert_has "the bundle is still sent" "$S/calls" "scp"
  assert_eq "allow is empty" '[]' "$(jq -c .allow "$T/b/wsl.json")"
  assert_has "and applied" "$S/calls" "apply"
  printf 'OTHER=1\n' >"$T_HOME/.config/dotfiles/win-sync-rex.env"
  sync
  assert_rc "env file without the variable" "$rc" 1
  assert_eq "allow is empty" '[]' "$(jq -c .allow "$T/b/wsl.json")"
}

test_a_bad_allowed_subnet_is_refused_whatever_the_other_entries() {
  world
  local v
  for v in "" "0.0.0.0/0" "::/0" "198.51.100.122,0.0.0.0/0" "::/0,198.51.100.122" "0.0.0.0" "::" "10.0.0.0/00" "0.0.0.0/1" "::/1" "10.0.0.0/33" "abc" "dead" "198.51.100.122,,198.51.100.0/24" "198.51.100.122," "," " " "not-an-address"; do
    set_allow "$v"
    sync
    assert_rc "[$v]" "$rc" 1
    assert_has "[$v] names the variable" "$T/err" "WSL_ALLOW_SUBNETS"
    assert_eq "[$v] allow is empty" '[]' "$(jq -c .allow "$T/b/wsl.json")"
    assert_has "[$v] the bundle is still sent" "$S/calls" "scp"
  done
  printf 'WSL_ALLOW_SUBNETS="198.51.100.122"\n' >"$T_HOME/.config/dotfiles/win-sync-rex.env"
  sync
  assert_rc "a quoted value" "$rc" 0
  assert_eq "allow" '["198.51.100.122"]' "$(jq -c .allow "$T/b/wsl.json")"
}

test_allowed_subnets_may_be_separated_by_commas_whitespace_or_both_and_come_out_canonical() {
  world
  local v
  for v in "198.51.100.122 198.51.100.0/24" "198.51.100.122,198.51.100.0/24" "198.51.100.122, 198.51.100.0/24" "  198.51.100.122   198.51.100.0/24  " "198.51.100.122 ,198.51.100.0/24"; do
    set_allow "$v"
    sync
    assert_rc "[$v]" "$rc" 0
    assert_eq "[$v] allow" '["198.51.100.122","198.51.100.0/24"]' "$(jq -c .allow "$T/b/wsl.json")"
  done
  set_allow "198.51.100.5/24 2001:db8::1/64 198.51.100.7/32"
  sync
  assert_rc "non-canonical input" "$rc" 0
  assert_eq "a network is rendered as its canonical network, a host route as the bare address" '["198.51.100.0/24","2001:db8::/64","198.51.100.7"]' "$(jq -c .allow "$T/b/wsl.json")"
}

test_wsl_json_is_read_at_the_commit_the_guest_is_built_from() {
  world
  frepo true
  jq '.sshPort = 2299 | .llm.port = 8099' "$FR/hosts/windows/rex/wsl.json" >"$T/dirty.json"
  cp "$T/dirty.json" "$FR/hosts/windows/rex/wsl.json"
  sync
  assert_rc "sync with an uncommitted edit of wsl.json" "$rc" 0
  assert_eq "the bundle holds the committed sshPort" "2222" "$(jq -r .sshPort "$T/b/wsl.json")"
  assert_eq "the bundle holds the committed llm port" "8090" "$(jq -r .llm.port "$T/b/wsl.json")"
  git -C "$FR" rm -q --cached hosts/windows/rex/wsl.json
  git -C "$FR" -c user.name=t -c user.email=t@t commit -q -m untrack
  : >"$S/calls"
  sync
  assert_rc "wsl.json not at HEAD" "$rc" 1
  assert_has "says it is not committed" "$T/err" "is not committed"
  assert_lacks "nothing is sent" "$S/calls" "scp"
}

test_the_skills_tar_is_the_same_on_every_run_even_when_a_skill_holds_a_link() {
  world
  frepo false
  sync
  assert_rc "first" "$rc" 0
  assert_has "the link is left out" "$T/err" "leaving out the symbolic link alpha/outside"
  local first
  first=$(shasum -a 256 <"$(payload)/skills.tar")
  sleep 2
  sync
  assert_rc "second" "$rc" 0
  assert_eq "the same skills.tar" "$first" "$(shasum -a 256 <"$(payload)/skills.tar")"
}

test_a_host_without_wsl_json_gets_no_wsl_step() {
  render_repo
  render
  assert_rc "render" "$rc" 0
  assert_absent "no wsl.json" "$T/stage/wsl.json"
  assert_absent "no .wslconfig" "$T/stage/wsl"
  assert_lacks "nothing about wsl in files.tsv" "$T/stage/files.tsv" "wsl"
}

test_wslconfig_adds_memory_swap_and_processors_only_when_set() {
  render_repo
  echo '{"distro":"D","wslconfig":{"memory":"16GB","swap":null,"processors":8}}' >"$R/hosts/windows/x/wsl.json"
  render
  assert_rc "render, no allowed subnet" "$rc" 3
  assert_eq "the file" "$(printf '[wsl2]\nnetworkingMode=mirrored\nguiApplications=false\nmemory=16GB\nprocessors=8\n\n[general]\ninstanceIdleTimeout=-1\n')" "$(cat "$T/stage/wsl/wslconfig")"
  assert_eq "allow defaults to empty" '[]' "$(jq -c .allow "$T/stage/wsl.json")"
}

# frepo: a git repo of its own (SYNC_ROOT) with the files win-sync reads, rex's wsl.json with llm.expose $1, committed.
frepo() {
  FR=$T/frepo
  rm -rf "$FR"
  mkdir -p "$FR/infra" "$FR/home"
  cp -R "$ROOT/hosts" "$FR/hosts"
  cp -R "$ROOT/home/omp" "$ROOT/home/tern" "$FR/home/"
  cp "$ROOT/secretspec.toml" "$FR/"
  for f in vm-sync-lib.sh vault-map.sh vm-hindsight-entry.sh vm-hindsight-health.py secretspec.toml; do cp "$ROOT/infra/$f" "$FR/infra/"; done
  jq --argjson e "$1" '.llm.expose = $e' "$ROOT/hosts/windows/rex/wsl.json" >"$FR/hosts/windows/rex/wsl.json"
  git -C "$FR" init -q
  git -C "$FR" add -A
  git -C "$FR" -c user.name=t -c user.email=t@t commit -q -m fixture
  export SYNC_ROOT=$FR
  HS_TOKEN=hstoken_abcdefghijklmnopqrstuvwxyz
  printf '{"rex-wsl":{"url":"https://hindsight.fixture.example","token":"%s"}}' "$HS_TOKEN" >"$S/vault/VM_HINDSIGHT"
}

payload() { echo "$T/b/wsl-payload"; }

test_the_payload_dir_holds_the_six_files_with_the_right_content() {
  world
  frepo true
  sync
  assert_rc "sync" "$rc" 0
  assert_eq "the six files" "authorized_keys hindsight.env llm.env skills.tar src.rev src.tar" "$(ls "$(payload)" | tr '\n' ' ' | sed 's/ $//')"
  assert_eq "authorized_keys is the Mac's key" "$(cat "$T_HOME/.ssh/id_ed25519.pub")" "$(cat "$(payload)/authorized_keys")"
  assert_eq "src.rev is the commit" "$(git -C "$FR" rev-parse HEAD)" "$(cat "$(payload)/src.rev")"
  assert_eq "llm.env is one KEY=key line, the vault's key" "LLAMA_SWAP_API_KEY=$(jq -r .rex "$S/vault/WSL_LLM_KEYS")" "$(cat "$(payload)/llm.env")"
  assert_eq "the key has the shape the guard wants" "1" "$(grep -cE '^LLAMA_SWAP_API_KEY=sk-[A-Za-z0-9+/]{64}$' "$(payload)/llm.env")"
  assert_has "hindsight.env has the token" "$(payload)/hindsight.env" "HINDSIGHT_API_TOKEN='$HS_TOKEN'"
  assert_has "hindsight.env has the url" "$(payload)/hindsight.env" "HINDSIGHT_API_URL='https://hindsight.fixture.example'"
  assert_eq "skills.tar holds the skills" "alpha beta" "$(tar -tf "$(payload)/skills.tar" | sed -n 's|^\./\([a-z]*\)/\{0,1\}$|\1|p' | tr '\n' ' ' | sed 's/ $//')"
  assert_eq "src.tar is the commit's tree" "$(git -C "$FR" archive HEAD | shasum -a 256)" "$(shasum -a 256 <"$(payload)/src.tar")"
}

test_src_tar_is_head_not_the_working_tree_and_a_dirty_tree_warns() {
  world
  frepo false
  echo '# staged edit' >>"$FR/home/omp/config.yml"
  echo new >"$FR/staged-new.txt"
  git -C "$FR" add home/omp/config.yml staged-new.txt
  sync
  assert_rc "sync" "$rc" 0
  assert_eq "the archived config.yml is HEAD's" "$(git -C "$FR" show HEAD:home/omp/config.yml | shasum -a 256)" "$(tar -xOf "$(payload)/src.tar" home/omp/config.yml | shasum -a 256)"
  assert_eq "a staged new file is absent" "" "$(tar -tf "$(payload)/src.tar" | grep staged-new || true)"
  assert_eq "src.rev is still HEAD" "$(git -C "$FR" rev-parse HEAD)" "$(cat "$(payload)/src.rev")"
  assert_eq "one warn line" "1" "$(grep -c '^warn:' "$T/out")"
  assert_has "naming the changed file" "$T/out" "home/omp/config.yml"
  git -C "$FR" -c user.name=t -c user.email=t@t commit -q -m more
  sync
  assert_eq "a clean tree has no warn line" "0" "$(grep -c '^warn:' "$T/out")"
}

test_no_payload_file_or_secret_reaches_stdout_and_secret_files_are_mode_600() {
  world
  frepo true
  sync
  assert_rc "sync" "$rc" 0
  local k
  k=$(jq -r .rex "$S/vault/WSL_LLM_KEYS")
  assert_eq "the key is not printed" "0" "$(grep -cF "$k" "$T/out" "$T/err" | awk -F: '{s+=$2} END{print s+0}')"
  assert_eq "the Hindsight token is not printed" "0" "$(grep -cF "$HS_TOKEN" "$T/out" "$T/err" | awk -F: '{s+=$2} END{print s+0}')"
  assert_eq "no secret on any command line a stub saw (ssh, scp, secretspec, python3, nix, tern)" "0" "$(cat "$S/argv" "$S/calls" "$S/remote-cmd" | grep -cF -e "$k" -e "$HS_TOKEN" || true)"
  assert_has "the argv log is not empty (the check can fail)" "$S/argv" "scp "
  assert_eq "no payload file name on stdout" "" "$(grep -E 'llm\.env|hindsight\.env|authorized_keys|skills\.tar|src\.tar' "$T/out" || true)"
  assert_eq "llm.env is mode 600" "600" "$(stat -f %Lp "$(payload)/llm.env")"
  assert_eq "hindsight.env is mode 600" "600" "$(stat -f %Lp "$(payload)/hindsight.env")"
}

test_the_hindsight_mark_of_win_sync_is_the_mark_apply_ps1_removes_by() {
  world
  frepo false
  sync
  assert_rc "sync" "$rc" 0
  local ps sh written
  ps=$(sed -n "s/^\$wslPayloadMark = '\(.*\)'\$/\1/p" "$ROOT/hosts/windows/apply.ps1")
  sh=$(sed -n "s/.*'\(# win-sync: written[^']*\)'.*/\1/p" "$ROOT/hosts/windows/win-sync.sh")
  written=$(head -n 1 "$(payload)/hindsight.env")
  assert_eq "apply.ps1 holds one mark" "1" "$(printf '%s\n' "$ps" | grep -c '^# win-sync: ')"
  assert_eq "win-sync.sh's text is apply.ps1's" "$ps" "$sh"
  assert_eq "the first line of the file written is apply.ps1's mark" "$ps" "$written"
}

test_the_llm_key_is_made_once_and_kept() {
  world
  frepo true
  sync
  assert_rc "first" "$rc" 0
  assert_eq "one write to WSL_LLM_KEYS" "1" "$(grep -c 'secretspec set WSL_LLM_KEYS' "$S/calls")"
  local first
  first=$(cat "$(payload)/llm.env")
  sync
  assert_rc "second" "$rc" 0
  assert_eq "still one write" "1" "$(grep -c 'secretspec set WSL_LLM_KEYS' "$S/calls")"
  assert_eq "the same key" "$first" "$(cat "$(payload)/llm.env")"
  sync --check
  assert_rc "check with the key present" "$rc" 0
}

test_check_never_makes_the_llm_key() {
  world
  frepo true
  sync
  rm "$S/vault/WSL_LLM_KEYS"
  : >"$S/calls"
  sync --check
  assert_rc "check" "$rc" 1
  assert_has "says why" "$T/err" "WSL_LLM_KEYS"
  assert_lacks "no vault write" "$S/calls" "secretspec set"
  assert_lacks "nothing is sent" "$S/calls" "scp"
}

test_without_expose_there_is_no_llm_env_and_no_key_is_made() {
  world
  frepo false
  sync
  assert_rc "sync" "$rc" 0
  assert_absent "no llm.env" "$(payload)/llm.env"
  assert_lacks "WSL_LLM_KEYS is not even read" "$S/calls" "WSL_LLM_KEYS"
}

test_without_a_hindsight_entry_there_is_no_hindsight_env() {
  world
  frepo false
  printf '{}' >"$S/vault/VM_HINDSIGHT"
  sync
  assert_rc "sync" "$rc" 0
  assert_absent "no hindsight.env" "$(payload)/hindsight.env"
  assert_eq "the other files are there" "authorized_keys skills.tar src.rev src.tar" "$(ls "$(payload)" | tr '\n' ' ' | sed 's/ $//')"
}

test_apply_ps1_is_ascii() {
  assert_eq "no byte outside printable ASCII, tab and newline" "" "$(LC_ALL=C grep -n "$(printf '[^\t -~]')" "$ROOT/hosts/windows/apply.ps1" || true)"
}

# render_repo: a small repo for win-render.py itself, with one host x.
render_repo() {
  R=$T/repo
  mkdir -p "$R/home/omp/plugins" "$R/home/tern" "$R/hosts/windows/x" "$T/stage/omp" "$T/stage/ssh"
  echo 'a: 1' >"$R/home/omp/config.yml"
  echo 'b: 2' >"$R/home/omp/models.yml"
  echo '{"mcpServers": {"one": {"command": "${HOME}/one"}, "two": {"command": "two"}}, "disabledServers": ["two"]}' >"$R/home/omp/mcp.json"
  for f in package.json bun.lock omp-plugins.lock.json; do echo "$f" >"$R/home/omp/plugins/$f"; done
  echo '{}' >"$R/home/tern/settings.json"
  echo '{"drop": ["two"], "replace": {}}' >"$R/hosts/windows/x/mcp-overrides.json"
  echo 'h1' >"$R/hosts/windows/x/ssh-hosts.txt"
  mkdir -p "$T/rt"
  printf 'me@box\n' >"$T/rt/hosts"
  echo 'Some.Id' >"$R/hosts/windows/x/winget.txt"
  echo '{"h1": {"data": {"header": "Host h1", "HostName": "box"}}}' >"$T/ssh.json"
  echo 'box:8376 SHA256:pin' >"$T/rt/known_hosts"
  for f in omp/env ssh/id_ed25519 ssh/id_ed25519.pub; do echo x >"$T/stage/$f"; done
}

render() {
  python3 "$ROOT/hosts/windows/win-render.py" "$R" x "$T/stage" "$T/ssh.json" "$T/rt" 192.0.2.10 "${MAC_LINE:-mac@$EID}" >"$T/out" 2>"$T/err"
  rc=$?
}

test_the_render_drops_a_disabled_server_and_rewrites_home() {
  render_repo
  render
  assert_rc "render" "$rc" 0
  assert_eq "the result" '{"mcpServers":{"one":{"command":"${USERPROFILE}/one"}},"disabledServers":[]}' "$(jq -c . "$T/stage/omp/mcp.json")"
}

test_the_render_refuses_overrides_for_servers_the_mac_lacks() {
  render_repo
  echo '{"drop": ["ghost"], "replace": {}}' >"$R/hosts/windows/x/mcp-overrides.json"
  render
  assert_rc "render" "$rc" 1
  assert_has "names it" "$T/err" "does not have: ghost"
}

test_the_render_refuses_a_host_alias_the_mac_lacks() {
  render_repo
  echo 'nowhere' >"$R/hosts/windows/x/ssh-hosts.txt"
  render
  assert_rc "render" "$rc" 1
  assert_has "names it" "$T/err" "nowhere matches 0 Host blocks"
}

test_the_render_refuses_a_tern_line_it_cannot_read() {
  render_repo
  printf 'me@box\nme@bad host!\n' >"$T/rt/hosts"
  render
  assert_rc "render" "$rc" 1
  assert_has "names it" "$T/err" "not [user@]host[:port]: 'me@bad host!'"
}

test_the_macs_own_line_must_be_an_endpoint_id() {
  render_repo
  MAC_LINE=mac@203.0.113.7 render
  assert_rc "an address" "$rc" 1
  assert_has "says why" "$T/err" "the Mac's own Tern line is not <user>@<endpoint id>"
  MAC_LINE=$(printf 'mac@%s\tmac' "$EID") render
  assert_rc "an endpoint id" "$rc" 0
  assert_eq "it ends the list, with no pin" "$(printf 'me@box\nmac@%s\tmac' "$EID")" "$(cat "$T/stage/tern-hosts.txt")"
  assert_eq "the other line's pin" "box:8376 SHA256:pin" "$(cat "$T/stage/tern-pins.txt")"
}

test_the_render_needs_the_secret_files_first() {
  render_repo
  rm "$T/stage/omp/env"
  render
  assert_rc "render" "$rc" 1
  assert_has "names it" "$T/err" "the bundle has no omp/env"
}

tl_init_pure
tl_run_all
tl_done
