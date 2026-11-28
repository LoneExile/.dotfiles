# The values of rex's WSL distro that Nix reads from hosts/windows/rex/wsl.json (the same file the
# Windows sync reads): the host name and the sshd port.
_: let
  wsl = builtins.fromJSON (builtins.readFile ./wsl.json);
in {
  networking.hostName = "rex-wsl";
  dotfiles.wsl = {
    inherit (wsl) sshPort;
    rocm.enable = true;
  };
}
