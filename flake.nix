{
  description = "Modular macOS Nix configuration with Darwin and Home Manager";

  inputs = {
    # Core Nixpkgs - using Darwin-specific branch for macOS compatibility
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-25.11-darwin";

    # Unstable packages for latest software
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    # Darwin-specific nixpkgs (follows unstable for macOS compatibility)
    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    # nix-darwin for macOS system configuration
    nix-darwin = {
      url = "github:lnl7/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };

    # Home Manager for user environment management
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };

    # Homebrew integration for macOS packages.
    # Do not override `inputs.brew-src`: nix-homebrew generates bin/brew for the
    # brew release it pins, and the two drift apart (a 6.0.22 override under a
    # nix-homebrew built for 7.0.4 died in `brew bundle` with
    # KeyError: HOMEBREW_ORIGINAL_BREW_FILE). If the taps ever need a newer
    # brew DSL than nix-homebrew's pin ("unknown keyword: :<kw>"), update
    # nix-homebrew itself.
    nix-homebrew.url = "github:zhaofengli-wip/nix-homebrew";

    # Homebrew taps (non-flake inputs)
    # homebrew-core is pinned to 2026-10-08 09:34 UTC (the last rev before
    # formulae adopted `resource "...", :test do`). That DSL needs brew >= 7.0.9
    # and nix-homebrew still pins brew 7.0.4, so newer revs fail every formula
    # load with "undefined method 'new' for an instance of Symbol" (175 formulae
    # at 2026-10-10, incl. dav1d/zlib). Drop the pin once nix-homebrew pins
    # brew >= 7.0.9 (open PR zhaofengli-wip/nix-homebrew#191 only reaches 7.0.8).
    homebrew-core = {
      url = "github:homebrew/homebrew-core/3580efd52d92c2e3c3da5b9c79553f6e88002426";
      flake = false;
    };
    homebrew-cask = {
      url = "github:homebrew/homebrew-cask";
      flake = false;
    };
    homebrew-bundle = {
      url = "github:homebrew/homebrew-bundle";
      flake = false;
    };
    homebrew-telepresenceio-telepresence = {
      url = "github:telepresenceio/homebrew-telepresence";
      flake = false;
    };
    homebrew-alexsjones-llmfit = {
      url = "github:AlexsJones/homebrew-llmfit";
      flake = false;
    };
    homebrew-xykong-tap = {
      url = "github:xykong/homebrew-tap";
      flake = false;
    };
    homebrew-zennotes-tap = {
      url = "github:zennotes/homebrew-tap";
      flake = false;
    };
    homebrew-barutsrb-tap = {
      url = "github:BarutSRB/homebrew-tap";
      flake = false;
    };
    homebrew-zseven-w-openpencil = {
      url = "github:zseven-w/homebrew-openpencil";
      flake = false;
    };
    homebrew-kgarner7-feishin = {
      url = "github:kgarner7/homebrew-feishin";
      flake = false;
    };
    homebrew-abue-ammar-tinycast = {
      url = "github:abue-ammar/homebrew-tinycast";
      flake = false;
    };
    homebrew-lightpanda-io-browser = {
      url = "github:lightpanda-io/homebrew-browser";
      flake = false;
    };

    # SOPS for secrets management
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Neovim nightly overlay for latest Neovim features
    neovim-nightly-overlay = {
      url = "github:nix-community/neovim-nightly-overlay";
    };

    # NixOS guests are not darwin: stable NixOS nixpkgs for hosts/nixos
    nixpkgs-nixos.url = "github:NixOS/nixpkgs/nixos-25.11";

    # disko lays out the NixOS guest disk declaratively
    disko = {
      url = "github:nix-community/disko/v1.13.0";
      inputs.nixpkgs.follows = "nixpkgs-nixos";
    };

    # nixos-anywhere supplies the CLI that installs the guest over SSH
    nixos-anywhere = {
      url = "github:nix-community/nixos-anywhere/1.13.0";
      inputs.nixpkgs.follows = "nixpkgs-nixos";
      inputs.disko.follows = "disko";
    };

    # Home Manager for the NixOS guests (the agent role): the release branch that matches
    # nixpkgs-nixos. The `home-manager` input above is master, and its modules need
    # nixpkgs-unstable's lib/services/lib.nix, which nixos-25.11 does not have: evaluating a NixOS
    # system with it fails (measured 2026-10-07).
    home-manager-nixos = {
      url = "github:nix-community/home-manager/release-25.11";
      inputs.nixpkgs.follows = "nixpkgs-nixos";
    };

    # NixOS-WSL: the base of the WSL2 distro of a Windows machine (the agent role on top). It follows
    # nixpkgs-nixos, and its release branch matches nixos-25.11.
    nixos-wsl = {
      url = "github:nix-community/NixOS-WSL/release-25.11";
      inputs.nixpkgs.follows = "nixpkgs-nixos";
    };
  };

  outputs = {self, ...} @ inputs: let
    inherit (self) outputs;

    # Configuration constants
    stateVersion = "25.11";
    defaultSystem = "aarch64-darwin";
    supportedSystems = ["aarch64-darwin" "x86_64-darwin" "x86_64-linux" "aarch64-linux"];

    # Import our custom library with enhanced builders and utilities
    lib = import ./lib {inherit inputs outputs stateVersion;};

    # Helper to generate packages for each supported system
    forAllSystems = inputs.nixpkgs.lib.genAttrs supportedSystems;

    # Get nixpkgs for a specific system
    nixpkgsFor = system:
      import inputs.nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };

    # Every Mac this flake manages, keyed by hostname: the name `just` and
    # darwin-rebuild select by default, applied as the Mac's hostname on
    # switch. `username` is the macOS account short name (`id -un`); its home
    # directory, system.primaryUser, the Home Manager user, the Homebrew owner
    # and nix trusted-users all derive from it, so nothing else in the repo
    # names a user. Set `homeDirectory` only when the home folder is not
    # /Users/<username>. Optional host-only tweaks: hosts/<hostname>/default.nix.
    hosts = {
      le = {username = "le";};
      lex = {username = "lex";};
    };

    # Every Linux machine that is not NixOS (Arch/CachyOS and the like), keyed by hostname: a
    # standalone Home Manager configuration each, applied on the machine with `just switch` from
    # its clone of this repo (README: Non-NixOS Linux hosts). `username` is the login account;
    # `homeDirectory` defaults to /home/<username>. Which pieces it turns on: hosts/linux/<hostname>.nix.
    linuxHosts = {
      rex = {
        username = "rex";
        system = "x86_64-linux";
      };
    };

    # Every Windows machine that gets a NixOS-WSL distro, keyed by name: nixosConfigurations.<name>-wsl.
    # Its values (ssh port, image, ...) are hosts/windows/<name>/wsl.json, read by hosts/windows/<name>/wsl.nix.
    wslHosts = {
      rex = {};
    };

    # What every NixOS guest role is built from.
    guestModules = [inputs.disko.nixosModules.disko ./hosts/nixos/proxmox-guest];
  in {
    # Export our custom library for use by other flakes
    inherit lib;

    # Darwin system configurations
    darwinConfigurations =
      builtins.mapAttrs (
        hostname: host:
          lib.mkDarwin ({
              inherit hostname;
              system = defaultSystem;
              profiles = {
                development = true;
                personal = true;
              };
            }
            // host)
      )
      hosts;

    # Standalone Home Manager configurations of the non-NixOS Linux machines.
    homeConfigurations =
      builtins.mapAttrs (hostname: host: lib.mkLinuxHome ({inherit hostname;} // host))
      linuxHosts;

    nixosConfigurations =
      {
        # The clean NixOS guest for Proxmox VMs: the role a VM entry gets without a `role`.
        proxmox-guest = inputs.nixpkgs-nixos.lib.nixosSystem {
          specialArgs = {inherit stateVersion;};
          modules = guestModules;
        };

        # The same guest with the agent-dev module on: the role `agent` of a VM entry.
        proxmox-agent = inputs.nixpkgs-nixos.lib.nixosSystem {
          specialArgs = {inherit stateVersion;};
          modules = guestModules ++ [self.nixosModules.agent-dev {dotfiles.agent.enable = true;}];
        };
      }
      # The agent role as a NixOS-WSL distro on a Windows machine: one per wslHosts entry.
      // inputs.nixpkgs-nixos.lib.mapAttrs' (
        name: _:
          inputs.nixpkgs-nixos.lib.nameValuePair "${name}-wsl" (inputs.nixpkgs-nixos.lib.nixosSystem {
            specialArgs = {inherit stateVersion;};
            modules = [
              inputs.nixos-wsl.nixosModules.wsl
              self.nixosModules.agent-dev
              self.nixosModules.wsl-rocm
              self.nixosModules.wsl-llm
              {dotfiles.agent.enable = true;}
              ./hosts/nixos/wsl-guest
              (./hosts/windows + "/${name}/wsl.nix")
            ];
          })
      )
      wslHosts;

    # Pickable on its own: import it, then set dotfiles.agent.enable (and the piece options).
    nixosModules.agent-dev = import ./modules/nixos/agent-dev.nix inputs;
    nixosModules.wsl-rocm = import ./modules/nixos/wsl-rocm.nix inputs;
    nixosModules.wsl-llm = import ./modules/nixos/wsl-llm.nix inputs;

    # Development shells for contributors
    devShells = forAllSystems (
      system: let
        pkgs = nixpkgsFor system;
      in {
        default = pkgs.mkShell {
          name = "nix-config-dev";

          buildInputs = with pkgs;
            [
              # Nix development tools
              nixd # Nix language server
              alejandra # Nix formatter
              statix # Nix linter
              deadnix # Dead code detection

              # Documentation tools
              mdbook # Documentation generation

              # Git and development utilities
              git
              just # Command runner

              # SOPS for secrets management
              sops
              age

              # Shell utilities
              direnv
            ]
            ++ pkgs.lib.optionals (system == "aarch64-darwin" || system == "x86_64-darwin") [
              # Darwin rebuild for testing (Darwin systems only)
              inputs.nix-darwin.packages.${system}.darwin-rebuild
            ];

          shellHook = ''
            echo "🚀 Welcome to the Nix Configuration Development Environment!"
            echo ""
            echo "Available commands:"
            echo "  just --list          # Show available commands"
            echo "  alejandra **/*.nix   # Format Nix files"
            echo "  statix check .       # Lint Nix files"
            echo "  deadnix .            # Find dead code"
            echo ""
            echo "Documentation:"
            echo "  just docs            # Build documentation"
            echo "  just docs-serve      # Serve documentation locally"
            echo ""
            echo "Testing:"
            echo "  just check           # Check flake"
            echo "  just build           # Build configuration"
            echo ""
          '';

          # Environment variables for development
          NIX_CONFIG = "experimental-features = nix-command flakes";
        };

        # Minimal shell for quick tasks
        minimal = pkgs.mkShell {
          name = "nix-config-minimal";
          buildInputs = with pkgs; [
            alejandra
            just
            git
          ];
        };

        # Documentation shell for writers
        docs = pkgs.mkShell {
          name = "nix-config-docs";
          buildInputs = with pkgs; [
            mdbook
            mdbook-mermaid
            mdbook-linkcheck
            python3Packages.mkdocs
            python3Packages.mkdocs-material
          ];
        };
      }
    );

    # Packages for utilities and tools
    packages = forAllSystems (
      system: let
        pkgs = nixpkgsFor system;
      in {
        # Configuration validation script
        validate-config = pkgs.writeShellScriptBin "validate-config" ''
          set -euo pipefail

          echo "🔍 Validating Nix configuration..."

          # Check flake syntax
          echo "Checking flake syntax..."
          nix flake check --no-build

          # Format check
          echo "Checking formatting..."
          if ! alejandra --check **/*.nix; then
            echo "❌ Formatting issues found. Run 'alejandra **/*.nix' to fix."
            exit 1
          fi

          # Lint check
          echo "Running linter..."
          statix check .

          # Dead code check
          echo "Checking for dead code..."
          deadnix .

          echo "✅ Configuration validation complete!"
        '';

        # Documentation builder
        build-docs = pkgs.writeShellScriptBin "build-docs" ''
          set -euo pipefail

          echo "📚 Building documentation..."

          if [ -d "docs" ]; then
            cd docs
            mdbook build
            echo "✅ Documentation built in docs/book/"
          else
            echo "❌ No docs directory found"
            exit 1
          fi
        '';

        # System update script
        update-system = pkgs.writeShellScriptBin "update-system" ''
          set -euo pipefail

          echo "🔄 Updating Nix configuration..."

          # Update flake inputs
          echo "Updating flake inputs..."
          nix flake update

          # Rebuild system
          echo "Rebuilding Darwin configuration..."
          darwin-rebuild switch --flake .

          echo "✅ System update complete!"
        '';
      }
    );

    # Formatter for `nix fmt`
    formatter = forAllSystems (
      system:
        (nixpkgsFor system).alejandra
    );

    # Templates for creating new configurations
    templates = {
      default = {
        path = ./templates/default;
        description = "Basic modular Nix configuration template";
      };

      minimal = {
        path = ./templates/minimal;
        description = "Minimal Nix configuration template";
      };

      development = {
        path = ./templates/development;
        description = "Development-focused Nix configuration template";
      };
    };

    # Checks for CI/CD
    checks = forAllSystems (
      system: let
        pkgs = nixpkgsFor system;
      in {
        # Flake check
        flake-check = pkgs.runCommand "flake-check" {} ''
          cd ${./.}
          ${pkgs.nix}/bin/nix flake check --no-build
          touch $out
        '';

        # Format check
        format-check = pkgs.runCommand "format-check" {} ''
          cd ${./.}
          ${pkgs.alejandra}/bin/alejandra --check **/*.nix
          touch $out
        '';

        # Lint check
        lint-check = pkgs.runCommand "lint-check" {} ''
          cd ${./.}
          ${pkgs.statix}/bin/statix check .
          touch $out
        '';
      }
    );
  };
}
