#!/usr/bin/env bash
# Guards the WSL guest (rex-wsl, the agent role on NixOS-WSL): the login user stays outside wheel,
# the distro does not reach into Windows (no interop, no Windows PATH, no automount), sshd listens on
# TCP 2222 by key only, the firewall opens TCP 2222 and no UDP port, and the Tern, jumphost and Blender pieces and
# zram stay off. One `nix eval` of the configuration, then plain assertions. No WSL, no network beyond
# what evaluating the flake needs (the toplevel is evaluated, never built). Run it from anywhere: wsl-check.sh [flake-dir].
set -uo pipefail
repo=${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}

facts=$(nix eval --json "$repo#nixosConfigurations" --apply '
  c: let
    summary = cfg: {
      user = cfg.dotfiles.agent.user;
      wheel = builtins.filter (n: builtins.elem "wheel" cfg.users.users.${n}.extraGroups) (builtins.attrNames cfg.users.users);
      wslConf = cfg.wsl.wslConf;
      sshPorts = cfg.services.openssh.ports;
      rootLogin = cfg.services.openssh.settings.PermitRootLogin;
      passwordAuth = cfg.services.openssh.settings.PasswordAuthentication;
      kbdAuth = cfg.services.openssh.settings.KbdInteractiveAuthentication;
      tcp = cfg.networking.firewall.allowedTCPPorts;
      udp = cfg.networking.firewall.allowedUDPPorts;
      tern = cfg.dotfiles.agent.tern.enable;
      jumphost = cfg.dotfiles.agent.jumphost.enable;
      blender = cfg.dotfiles.agent.blender.enable;
      zram = cfg.zramSwap.enable;
      hostName = cfg.networking.hostName;
      drv = cfg.system.build.toplevel.drvPath;
    };
    rocm = cfg: {
      useWindowsDriver = cfg.wsl.useWindowsDriver;
      hsa = cfg.environment.sessionVariables.HSA_ENABLE_DXG_DETECTION or null;
      ldPath = cfg.environment.sessionVariables.LD_LIBRARY_PATH or null;
      sysPkgs = map (p: p.pname or p.name) cfg.environment.systemPackages;
      gfxPkgs = map (p: p.pname or p.name) cfg.hardware.graphics.extraPackages;
      rocminfo = let l = builtins.filter (p: (p.pname or "") == "rocminfo") cfg.environment.systemPackages; in if l == [] then null else (builtins.head l).version;
    };
    llm = cfg: let
      s = cfg.systemd.user.services.llama-swap;
    in {
      exists = cfg.systemd.user.services ? llama-swap;
      listenFlag = if cfg.systemd.user.services ? llama-swap then s.serviceConfig.ExecStart else null;
      pre = if cfg.systemd.user.services ? llama-swap then s.serviceConfig.ExecStartPre else null;
      envFile = if cfg.systemd.user.services ? llama-swap then s.serviceConfig.EnvironmentFile or null else null;
      env = if cfg.systemd.user.services ? llama-swap then s.environment else null;
      unit = if cfg.systemd.user.services ? llama-swap then s.unitConfig else null;
      wantedBy = if cfg.systemd.user.services ? llama-swap then s.wantedBy else null;
      system = cfg.systemd.services ? llama-swap;
      tcp = cfg.networking.firewall.allowedTCPPorts;
      configText = cfg.dotfiles.wsl.llm.configText;
      guardText = cfg.dotfiles.wsl.llm.guardText;
    };
    rex = c."rex-wsl";
    lib = rex.pkgs.lib;
    mk = v: (rex.extendModules {modules = [{dotfiles.wsl.rocm.enable = lib.mkForce v;}];}).config;
    mkLlm = m: (rex.extendModules {modules = [{dotfiles.wsl.llm = lib.mapAttrs (_: lib.mkForce) m;}];}).config;
  in {
    rex = summary rex.config;
    rocmOn = rocm (mk true);
    rocmOff = rocm (mk false);
    llmDefault = llm rex.config;
    llmExpose = llm (mkLlm {expose = true; apiKeyFile = "/home/lex/.config/dotfiles/llm.env";});
    llmOff = llm (mkLlm {enable = false;});
  }

') || {
  echo "wsl-check: nix eval failed" >&2
  exit 2
}

fail=0
check() { # check LABEL JQ-EXPRESSION [JQ-ARGS...]
  if printf '%s' "$facts" | jq -e "${@:3}" "$2" >/dev/null; then
    printf '  ok   %s\n' "$1"
  else
    printf '  FAIL %s\n' "$1"
    fail=1
  fi
}
check "rex-wsl: the login user is lex and no user is in wheel" '.rex | .user == "lex" and .wheel == []'
check "rex-wsl: no interop, no Windows PATH, no automount" '.rex.wslConf | .interop.enabled == false and .interop.appendWindowsPath == false and .automount.enabled == false'
check "rex-wsl: sshd on TCP 2222 only, root login off, no password or keyboard-interactive login" '.rex | .sshPorts == [2222] and .rootLogin == "no" and .passwordAuth == false and .kbdAuth == false'
check "rex-wsl: firewall TCP 2222 only and no UDP port" '.rex | .tcp == [2222] and .udp == []'
check "rex-wsl: Tern, jumphost, Blender and zram off" '.rex | [.tern, .jumphost, .blender, .zram] | any | not'
check "rex-wsl: the host name is rex-wsl" '.rex.hostName == "rex-wsl"'
check "rex-wsl: the toplevel evaluates" '.rex.drv | test("^/nix/store/[a-z0-9]{32}-nixos-system-rex-wsl-.*\\.drv$")'
check "rex-wsl: ROCm off: no librocdxg, no HSA flag, no Windows driver" '.rocmOff | .hsa == null and .useWindowsDriver == false and ((.sysPkgs + .gfxPkgs) | index("librocdxg") | not)'
check "rex-wsl: ROCm on: HSA flag 1, LD_LIBRARY_PATH to the driver dir, Windows driver, librocdxg in system and graphics packages" '.rocmOn | .hsa == "1" and .ldPath == "/run/opengl-driver/lib" and .useWindowsDriver == true and (.sysPkgs | index("librocdxg")) != null and (.gfxPkgs | index("librocdxg")) != null'
check "rex-wsl: ROCm on: rocminfo is 7.2 or newer, not 6.4.3" '.rocmOn.rocminfo | (. != null) and (. != "6.4.3") and (split(".") | (.[0]|tonumber) * 100 + (.[1]|tonumber) >= 702)'

# The local LLM service (llama-swap): a user service of lex, loopback by default, key by file when exposed.
check "llm: default: a user service of lex on default.target, no system service" '.llmDefault | .exists and .system == false and .wantedBy == ["default.target"] and .unit.ConditionUser == "lex"'
check "llm: default: listens on 127.0.0.1:8090, the firewall lacks the port, no key file" '.llmDefault | (.listenFlag | endswith("-listen 127.0.0.1:8090")) and (.tcp | index(8090) | not) and .envFile == null'
check "llm: default: no apiKeys in the config, one model qwen3-14b on the GGUF with -ngl 99 -c 16384" '.llmDefault.configText | fromjson | (has("apiKeys") | not) and (.models | keys == ["qwen3-14b"]) and (.models["qwen3-14b"].cmd | test("/bin/llama-server --host 127.0.0.1 --port \\$\\{PORT\\} -m /home/lex/models/Qwen3-14B-Q4_K_M.gguf -ngl 99 -c 16384$"))'
check "llm: the unit sets HSA_ENABLE_DXG_DETECTION=1 and LD_LIBRARY_PATH=/run/opengl-driver/lib itself" '.llmDefault.env | .HSA_ENABLE_DXG_DETECTION == "1" and .LD_LIBRARY_PATH == "/run/opengl-driver/lib"'
check "llm: ExecStartPre checks the librocdxg bridge" '.llmDefault.pre | endswith(" /run/opengl-driver/lib/librocdxg.so")'
check "llm: disabled: no service and no firewall port" '.llmOff | .exists == false and (.tcp | index(8090) | not)'
check "llm: expose: listens on 0.0.0.0:8090 and the firewall has TCP 8090" '.llmExpose | (.listenFlag | endswith("-listen 0.0.0.0:8090")) and (.tcp | index(8090) != null)'
check "llm: expose: EnvironmentFile is the key file, outside /nix/store; the key is not in Environment=" '.llmExpose | .envFile == "/home/lex/.config/dotfiles/llm.env" and (.envFile | startswith("/nix/store") | not) and ((.env | tojson) | contains("LLAMA_SWAP_API_KEY") | not)'
check "llm: expose: the store config names only the env macro, nothing key-shaped, no key on any command line" '.llmExpose | (.configText | fromjson | .apiKeys == ["${env.LLAMA_SWAP_API_KEY}"]) and ((.configText | gsub("/nix/store/[a-z0-9]{32}"; "") | gsub("\\$\\{env\\.LLAMA_SWAP_API_KEY\\}"; "") | test("[A-Za-z0-9+=_]{32,}")) | not) and ((.listenFlag + .pre) | test("KEY=|Bearer") | not)'

# expose without a key file must fail the toplevel evaluation.
expose_err=$(nix eval --raw "$repo#nixosConfigurations" --apply '
  c: let rex = c."rex-wsl"; l = rex.pkgs.lib; in
    (rex.extendModules {modules = [{dotfiles.wsl.llm = {expose = l.mkForce true; apiKeyFile = l.mkForce null;};}];}).config.system.build.toplevel.drvPath
' 2>&1 >/dev/null)
if grep -qF 'dotfiles.wsl.llm.expose needs dotfiles.wsl.llm.apiKeyFile' <<<"$expose_err"; then
  echo "  ok   llm: expose without apiKeyFile fails the toplevel evaluation"
else
  echo "  FAIL llm: expose without apiKeyFile fails the toplevel evaluation"
  fail=1
fi

# Run the real ExecStartPre guard body against temp files: empty, whitespace-only, wrong shape, valid.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '%s' "$facts" | jq -r '.llmExpose.guardText' >"$tmp/guard.sh"
touch "$tmp/bridge"
printf '' >"$tmp/empty"
printf '   \n\t\n' >"$tmp/blank"
printf 'LLAMA_SWAP_API_KEY=\n' >"$tmp/nokey"
printf 'LLAMA_SWAP_API_KEY=   \n' >"$tmp/spaces"
printf 'LLAMA_SWAP_API_KEY=abc123def\n' >"$tmp/valid"
guard() { bash "$tmp/guard.sh" "$@" >/dev/null 2>&1; }
guard_ok=1
for f in empty blank nokey spaces missing; do guard "$tmp/bridge" "$tmp/$f" && guard_ok=0; done
guard "$tmp/bridge" "$tmp/valid" || guard_ok=0
guard "$tmp/nobridge" "$tmp/valid" && guard_ok=0
guard "$tmp/bridge" "" || guard_ok=0
if [ "$guard_ok" = 1 ]; then
  echo "  ok   llm: the guard refuses a missing, empty, blank or keyless key file and a missing bridge, and accepts a valid one"
else
  echo "  FAIL llm: the guard refuses a missing, empty, blank or keyless key file and a missing bridge, and accepts a valid one"
  fail=1
fi
exit "$fail"
