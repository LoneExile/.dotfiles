# The agent role as a NixOS-WSL distro (WSL2 on a Windows machine). Which machine it is: the
# hosts/windows/<name>/wsl.nix of that machine, which sets the host name and `dotfiles.wsl.sshPort`.
#
# The distro does not reach into Windows: no interop (no running .exe from Linux), no Windows
# directories on PATH, no automount of the Windows drives. The login user is not in `wheel` (the
# NixOS-WSL image puts its default user there; measured on rex, 2026-11), has no sudo, and sshd is the
# way in: TCP only, keys only, root login off. There is no UDP port (no Tern service), no zram
# (WSL2 has its own memory and swap settings in .wslconfig), no jumphost and no Blender.
{
  config,
  lib,
  stateVersion,
  ...
}: let
  inherit (config.dotfiles.wsl) sshPort;
in {
  options.dotfiles.wsl.sshPort = lib.mkOption {
    type = lib.types.port;
    default = 2222;
    description = "The TCP port of sshd in the distro (WSL2 shares the Windows network stack: it must not be 22, which Windows may use).";
  };

  config = {
    nixpkgs.hostPlatform = "x86_64-linux";

    wsl = {
      enable = true;
      defaultUser = config.dotfiles.agent.user;
      wslConf = {
        interop = {
          enabled = false;
          appendWindowsPath = false;
        };
        automount.enabled = false;
      };
    };

    # NixOS-WSL puts the default user in wheel: the agent role has no sudo.
    users.users.${config.dotfiles.agent.user}.extraGroups = lib.mkForce [];

    # NixOS-WSL sets this to mkDefault false, which makes any wheel member root without a password.
    # Nobody is in wheel here; the password stays required as on the VMs, in case one ever is.
    security.sudo.wheelNeedsPassword = true;

    services.openssh = {
      enable = true;
      ports = [sshPort];
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "no";
      };
    };
    networking.firewall = {
      enable = true;
      allowedTCPPorts = [sshPort];
    };

    # agent-dev turns zram on for the VMs.
    zramSwap.enable = lib.mkForce false;

    dotfiles.agent = {
      tern.enable = false;
      jumphost.enable = false;
      blender.enable = false;
    };

    nix.settings.experimental-features = ["nix-command" "flakes"];

    system.stateVersion = stateVersion;
  };
}
