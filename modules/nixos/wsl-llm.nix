# A local LLM service in a NixOS-WSL distro: llama-swap (nixpkgs-unstable) starting llama.cpp built for
# ROCm (gfx1201) per model. `nixosModules.wsl-llm` in the flake. Off until `dotfiles.wsl.llm.enable = true`.
#
# A user service of the agent user (`llama-swap.service`), never a system service. It listens on
# 127.0.0.1:<port>; with `expose` it listens on all addresses, opens the port in the firewall, and
# llama-swap then requires an API key (clients send `Authorization: Bearer <key>`).
#
# The key never enters the Nix store, the unit's Environment= or any command line. The store config only
# says `apiKeys: ["${env.LLAMA_SWAP_API_KEY}"]`, which llama-swap substitutes at load time; the unit reads
# the value through EnvironmentFile= from `apiKeyFile`, a file outside the store with one line
# `LLAMA_SWAP_API_KEY=<key>` (mode 600). ExecStartPre refuses to start on a missing key file, a mode
# other than 600/400, anything but exactly one such line, a key under 32 characters, and on a missing librocdxg bridge (which would otherwise segfault in a loop).
#
# ROCm needs both HSA_ENABLE_DXG_DETECTION=1 and LD_LIBRARY_PATH=/run/opengl-driver/lib in the unit's own
# environment: systemd user units do not read environment.sessionVariables.
inputs: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.dotfiles.wsl.llm;
  unstable = inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  llamaServer = "${unstable.llama-cpp-rocm}/bin/llama-server";
  keyVar = "LLAMA_SWAP_API_KEY";
  bridge = "/run/opengl-driver/lib/librocdxg.so";

  configText = builtins.toJSON ({
      models =
        lib.mapAttrs (_: m: {
          cmd = "${llamaServer} --host 127.0.0.1 --port \${PORT} -m ${lib.escapeShellArg m.file} ${lib.escapeShellArgs m.args}";
        })
        cfg.models;
    }
    // lib.optionalAttrs cfg.expose {apiKeys = ["\${env.${keyVar}}"];});

  # $1: the librocdxg bridge, $2: the key file (empty when the service is not exposed).
  guardText = ''
    if [ ! -e "$1" ]; then
      echo "llama-swap: $1 is missing: enable dotfiles.wsl.rocm and link the Windows driver" >&2
      exit 1
    fi
    if [ -n "''${2:-}" ]; then
      if [ ! -r "$2" ]; then
        echo "llama-swap: API key file $2 is missing or unreadable" >&2
        exit 1
      fi
      mode=$(stat -c %a "$2")
      if [ "$mode" != 600 ] && [ "$mode" != 400 ]; then
        echo "llama-swap: $2 has mode $mode: it must be 600 or 400" >&2
        exit 1
      fi
      re='^${keyVar}=[A-Za-z0-9._~+/=-]{32,}$'
      count=0
      line=
      while IFS= read -r l || [ -n "$l" ]; do
        if [[ $l =~ [^[:space:]] ]]; then
          count=$((count + 1))
          line=$l
        fi
      done < "$2"
      if [ "$count" -ne 1 ] || [[ ! $line =~ $re ]]; then
        echo "llama-swap: $2 must hold exactly one non-blank line ${keyVar}=<key> with a key of 32 or more characters" >&2
        exit 1
      fi
    fi
  '';
  guard = pkgs.writeShellScript "llama-swap-guard" guardText;
  configFile = pkgs.writeText "llama-swap.yaml" configText;
  listen = "${
    if cfg.expose
    then "0.0.0.0"
    else "127.0.0.1"
  }:${toString cfg.port}";
in {
  options.dotfiles.wsl.llm = {
    enable = lib.mkEnableOption "the local LLM service (llama-swap with llama.cpp on ROCm)";
    port = lib.mkOption {
      type = lib.types.port;
      default = 8090;
      description = "TCP port llama-swap listens on.";
    };
    expose = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Listen on all addresses and open the port in the firewall. Needs apiKeyFile.";
    };
    apiKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Absolute path outside the Nix store of an env file (mode 600) with one line LLAMA_SWAP_API_KEY=<key>. Ignored unless expose is true: on loopback the service is unauthenticated.";
    };
    models = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          file = lib.mkOption {
            type = lib.types.str;
            description = "Path of the GGUF file, under /home/lex/models.";
          };
          args = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
            description = "Extra llama-server arguments.";
          };
        };
      });
      default = {};
      description = "The models llama-swap serves, by name.";
    };
    configText = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      default = configText;
      description = "The rendered llama-swap config (JSON, a YAML subset).";
    };
    guardText = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      default = guardText;
      description = "The body of the ExecStartPre guard script.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.expose || cfg.apiKeyFile != null;
        message = "dotfiles.wsl.llm.expose needs dotfiles.wsl.llm.apiKeyFile";
      }
      {
        assertion = cfg.apiKeyFile == null || (lib.hasPrefix "/" cfg.apiKeyFile && !lib.hasPrefix "/nix/store" cfg.apiKeyFile);
        message = "dotfiles.wsl.llm.apiKeyFile must be an absolute path outside /nix/store";
      }
      {
        assertion = config.dotfiles.wsl.rocm.enable;
        message = "dotfiles.wsl.llm.enable needs dotfiles.wsl.rocm.enable";
      }
    ];

    networking.firewall.allowedTCPPorts = lib.optional cfg.expose cfg.port;

    systemd.user.services.llama-swap = {
      description = "llama-swap (local LLM, llama.cpp on ROCm)";
      wantedBy = ["default.target"];
      unitConfig = {
        ConditionUser = config.dotfiles.agent.user;
        StartLimitIntervalSec = 300;
        StartLimitBurst = 5;
      };
      environment = {
        HSA_ENABLE_DXG_DETECTION = "1";
        LD_LIBRARY_PATH = "/run/opengl-driver/lib";
      };
      serviceConfig =
        {
          ExecStartPre = "${guard} ${bridge}${lib.optionalString cfg.expose " ${cfg.apiKeyFile}"}";
          ExecStart = "${unstable.llama-swap}/bin/llama-swap -config ${configFile} -listen ${listen}";
          Restart = "on-failure";
          RestartSec = 5;
        }
        // lib.optionalAttrs cfg.expose {EnvironmentFile = cfg.apiKeyFile;};
    };
  };
}
