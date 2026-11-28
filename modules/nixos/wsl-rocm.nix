# ROCm in a NixOS-WSL distro, through librocdxg (the AMD DXG bridge to the Windows GPU driver).
# `nixosModules.wsl-rocm` in the flake. Off until `dotfiles.wsl.rocm.enable = true`.
#
# The runtime is nixpkgs-unstable's rocmPackages (7.2.x), never nixos-25.11's 6.4.3.
# Measured on rex (the Task 1 gate record): ROCm 7.2.4 dlopens "librocdxg.so" by bare name, and only
# when HSA_ENABLE_DXG_DETECTION=1; librocdxg then dlopens libdxcore.so. Both session variables are
# required: without the flag ROCm finds no GPU; without LD_LIBRARY_PATH it prints "Cannot load
# librocdxg.so" and then segfaults. librocdxg sits in hardware.graphics.extraPackages, so
# /run/opengl-driver/lib holds it next to the libdxcore.so that `wsl.useWindowsDriver` links there.
# The session variables are the shell side; a service sets both in its own unit.
inputs: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.dotfiles.wsl.rocm;
  unstable = inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  librocdxg = pkgs.callPackage ./wsl-rocm/librocdxg.nix {};
in {
  options.dotfiles.wsl.rocm.enable = lib.mkEnableOption "ROCm over the Windows GPU driver through librocdxg";

  config = lib.mkIf cfg.enable {
    wsl.useWindowsDriver = true;

    nixpkgs.config.allowUnfreePredicate = p: lib.getName p == "librocdxg";

    hardware.graphics.extraPackages = [librocdxg];

    environment.sessionVariables = {
      HSA_ENABLE_DXG_DETECTION = "1";
      LD_LIBRARY_PATH = "/run/opengl-driver/lib";
    };

    environment.systemPackages = [
      unstable.rocmPackages.rocminfo
      unstable.rocmPackages.clr
      librocdxg
    ];
  };
}
