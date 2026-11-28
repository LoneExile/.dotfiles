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
    rex = c."rex-wsl";
    mk = v: (rex.extendModules {modules = [{dotfiles.wsl.rocm.enable = rex.pkgs.lib.mkForce v;}];}).config;
  in {
    rex = summary rex.config;
    rocmOn = rocm (mk true);
    rocmOff = rocm (mk false);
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
exit "$fail"
