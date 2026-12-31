{
  config,
  pkgs,
  lib,
  unstablePkgs,
  ...
}: let
  # This checkout, target of the writable out-of-store links below. Those
  # need an absolute path and a pure eval cannot see where the flake was
  # cloned, so the repo lives at ~/.dotfiles on every Mac (README).
  dotfiles = "${config.home.homeDirectory}/.dotfiles";

  # Secret sync with OpenBao: home/secretspec/materialize.sh behind one command
  # that carries its own bao, jq and coreutils.
  # The activation step runs with home.emptyActivationPath, so it sees only the wrapper's
  # own tools (openbao, jq, coreutils) plus Home Manager's: no awk, and not the
  # gawk/gnugrep in home.packages below, which only reach the login shell's PATH.
  dotfilesSecrets = pkgs.callPackage ./secretspec/package.nix {};

  # The jumphost's HostName and User: one source with the agent VMs (home/linux/agent.nix, jumphost piece).
  jumphost = import ./ssh/jumphost.nix;

  # atuin maps ATUIN_AI__API_TOKEN to ai.api_token (only when config.toml sets
  # none). ~/.config/atuin/ai-token is materialized from OpenBao (ATUIN_AI_TOKEN).
  # Only shells with a TTY export it; ones spawned without (agents, CI) don't.
  atuinAiTokenExport = ''
    if [[ -t 0 && -t 1 && -r $HOME/.config/atuin/ai-token ]]; then
      export ATUIN_AI__API_TOKEN="$(<"$HOME/.config/atuin/ai-token")"
    fi
  '';
in {
  home.stateVersion = "25.11";

  # Development tools packages
  home.packages = with pkgs; [
    terraform
    neovim
    dua
    unstablePkgs.duf

    unstablePkgs.lazygit
    unstablePkgs.pgformatter
    unstablePkgs.pngpaste
    unstablePkgs.tree-sitter
    #julia
    unstablePkgs.ripgrep
    unstablePkgs.ripgrep-all
    unstablePkgs.lynx
    unstablePkgs.xmlformat
    # unstablePkgs.terragrunt
    unstablePkgs.nixpkgs-fmt
    unstablePkgs.wget
    unstablePkgs.nmap
    unstablePkgs.cloudflared
    unstablePkgs.gnutar
    unstablePkgs.gnused
    unstablePkgs.gawk
    unstablePkgs.gnugrep
    unstablePkgs.git-filter-repo
    dotfilesSecrets

    # terragrunt
  ];

  # list of programs
  # https://mipmip.github.io/home-manager-option-search

  # nvim config
  home.file = lib.mkMerge [
    {
      # User-global secretspec config (provider aliases, default profile).
      # Copied from ~/.config/secretspec/config.toml so a new machine gets it
      # automatically; secrets themselves stay in OpenBao, never in this repo.
      ".config/secretspec/config.toml".source = ./secretspec/config.toml;
      # Reproducible non-secret config (verbatim copies). Tool secrets (atuin
      # ai token, npm token) live in OpenBao, materialized by secretspecSecrets.
      ".config/yazi/yazi.toml".source = ./yazi/yazi.toml;
      ".config/yazi/keymap.toml".source = ./yazi/keymap.toml;
      ".config/yazi/package.toml".source = ./yazi/package.toml;
      ".config/yazi/plugins/what-size.yazi" = {
        source = ./yazi/plugins/what-size.yazi;
        recursive = true;
      };
      # btop rewrites btop.conf on in-TUI option changes; declarative here means
      # those tweaks won't persist — edit this repo file instead.
      ".config/btop/btop.conf".source = ./btop/btop.conf;
      ".config/gh/config.yml".source = ./gh/config.yml;
      ".config/herdr/config.toml".source = ./herdr/config.toml;
      # herdr-plus plugin quick-actions (per-action TOMLs). recursive keeps the
      # dir writable (plugin can add actions); the managed ones are pinned.
      ".config/herdr/plugins/config/cloudmanic.herdr-plus/quick-actions" = {
        source = ./herdr/quick-actions;
        recursive = true;
      };
      # OMP mutates these (TUI settings, models, mcp). Store copies would be
      # 0444 and break writes; out-of-store links target this working tree.
      # .env is not here — OpenBao blob, written by secretspecSecrets.
      ".omp/agent/config.yml" = {
        source = config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/omp/config.yml";
        force = true;
      };
      ".omp/agent/models.yml" = {
        source = config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/omp/models.yml";
        force = true;
      };
      ".omp/agent/mcp.json" = {
        source = config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/omp/mcp.json";
        force = true;
      };
    }
    (lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
      # OmniWM writes settings.toml from its Settings UI. Store copies would be
      # 0444 and break writes; out-of-store link targets this working tree.
      # Runtime state stays in ~/.local/state/omniwm (not tracked).
      ".config/omniwm/settings.toml" = {
        source = config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/omniwm/settings.toml";
        force = true;
      };

      # LinearMouse (cask in profiles/personal.nix) saves its Settings window
      # here. It resolves the symlink and writes the target, so the link stays
      # and the changes land in this working tree.
      ".config/linearmouse/linearmouse.json" = {
        source = config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/linearmouse/linearmouse.json";
        force = true;
      };

      # Ghostty (installed as a Homebrew cask in profiles/personal.nix) is kept
      # in lockstep with the wezterm config below; see the header of
      # ./ghostty/config for the option-by-option mapping.
      ".config/ghostty/config".source = ./ghostty/config;
      ".config/wezterm/wezterm.lua".text = builtins.readFile ./wezterm/wezterm.lua;
      # ".config/tmux/tmux.conf".text = builtins.readFile ./tmux/tmux.conf;
      ".config/zsh/aliases.zsh".text = builtins.readFile ./zsh/config/aliases.zsh;
      ".config/zsh/keybindings.zsh".text = builtins.readFile ./zsh/config/keybindings.zsh;
      ".config/zsh/options.zsh".text = builtins.readFile ./zsh/config/options.zsh;
      "Library/Application Support/MTMR/items.json".text = builtins.readFile ./mtmr/items.json;
      # Tern's settings.json is NOT linked here: Tern saves atomically (temp +
      # rename), which replaces a symlink with a plain file, and the repo copy
      # silently stops tracking (seen 2026-10-06 with Tern 0.5.1).
      # home.activation.ternSettings installs a real writable copy instead;
      # `just tern-capture` pulls preferences-UI changes back into the repo.
      # Tern plugins, unlike settings.json, are read-only store paths: a
      # plugin writes to its own data folder, never to its package folder, and
      # Tern loads a package from a symlink to a directory. remote-open
      # (github.com/LoneExile/tern-remote-open) is pinned to a commit. Bump it
      # with `nix flake prefetch github:LoneExile/tern-remote-open/<rev>`:
      # new rev here, the printed hash here, then `just home`. Do not also
      # `tern plugin link` it: two packages with one id are a duplicate-id error.
      "Library/Application Support/Tern/plugins/remote-open".source = pkgs.fetchFromGitHub {
        owner = "LoneExile";
        repo = "tern-remote-open";
        rev = "8d54b739facc9512a327f586ebfc5d7ea289c25a"; # v0.3.1
        hash = "sha256-O9iKiTS8dN6W+AILqmUixwsTxFxset1gBE2ith9k/CI=";
      };
      # No Traffic Lights (./tern/plugins/no-traffic-lights): a style sheet that
      # hides the window buttons Tern draws when settings.json has
      # "system_traffic_lights": false. macOS's own buttons are not in the page,
      # so the setting and the plugin only work together.
      "Library/Application Support/Tern/plugins/no-traffic-lights".source = ./tern/plugins/no-traffic-lights;
      # Scrollback Editor (./tern/plugins/scrollback-editor): Open scrollback in
      # editor (ctrl+a e) opens the pane's scrollback in nvim, or vim when the
      # host has no nvim, in a new tab, in place of Tern's TextEdit.
      "Library/Application Support/Tern/plugins/scrollback-editor".source = ./tern/plugins/scrollback-editor;
      # keymap is tmux with prefix ctrl+a, plus Herdr's pane/tab chords
      # (home/herdr/config.toml): hjkl focus, | / - splits, 1–9 select tabs.
      "Library/Keyboard\ Layouts/English.bundle" = {
        source = ./keyboard-layouts/English.bundle;
        recursive = true;
      };
      "Library/Keyboard\ Layouts/Thai.bundle" = {
        source = ./keyboard-layouts/Thai.bundle;
        recursive = true;
      };
    })
  ];

  # Pull secrets from OpenBao on every switch (home/secretspec/materialize.sh,
  # through the pinned dotfiles-secrets wrapper). It pulls what is safe, never
  # writes the vault and never prompts; anything that needs a human prints one
  # banner and the switch goes on. An unreachable vault is tolerated for 7 days
  # after the last contact; a missing file or rejected credentials fail the
  # switch. Review and push: `just secretspec-sync`. State lives in
  # ~/.local/state/dotfiles/secretspec (not the nix store). Values stay in
  # OpenBao, never in this repo.
  home.activation.secretspecSecrets = lib.hm.dag.entryAfter ["writeBoundary"] ''
    ${dotfilesSecrets}/bin/dotfiles-secrets apply
  '';

  # Log in to the atuin sync server (atuin.home.0dl.me) as loneexile. Needs the
  # key (secretspecSecrets) and config.toml (linkGeneration): run before the
  # link, atuin would write its default config and log in to Atuin's hosted
  # server instead. Silent when `atuin status` works; otherwise ATUIN_PASSWORD
  # from OpenBao → `atuin login`. Login/network failures warn and never fail
  # the switch; next run retries.
  home.activation.atuinLogin = lib.hm.dag.entryAfter ["secretspecSecrets" "linkGeneration"] ''
    export SECRETSPEC_BIN="$HOME/.cargo/bin/secretspec"
    export SECRETSPEC_FILE="${../secretspec.toml}"
    export SECRETSPEC_REASON="home-manager activation (atuin login)"
    bash ${./secretspec/atuin-login.sh} ${config.programs.atuin.package}/bin/atuin loneexile
  '';

  # herdr-plus is a herdr plugin (https://github.com/cloudmanic/herdr-plus),
  # not a brew formula — the tap only puts a binary on PATH and does not
  # register actions. Config/keybindings/quick-actions are home.file above;
  # this registers the plugin itself. Idempotent: skip if already in
  # plugins.json. herdr lives at ~/.local/bin (mise). Keep mise/go off PATH
  # so the plugin build downloads the GitHub release instead of compiling
  # during activation. Missing herdr is a skip, not a failure — `mise install`
  # is after the first switch.
  home.activation.herdrPlusPlugin = lib.hm.dag.entryAfter ["writeBoundary"] ''
    herdrBin=""
    if [ -x "$HOME/.local/bin/herdr" ]; then
      herdrBin="$HOME/.local/bin/herdr"
    fi
    pluginsJson="$HOME/.config/herdr/plugins.json"
    if [ -z "$herdrBin" ]; then
      echo "skip herdr-plus: herdr not found at ~/.local/bin/herdr (mise install)" >&2
    elif [ -f "$pluginsJson" ] && grep -q '"plugin_id": "cloudmanic.herdr-plus"' "$pluginsJson"; then
      echo "herdr-plus already registered"
    else
      echo "installing herdr plugin cloudmanic/herdr-plus"
      PATH="/usr/bin:/bin:/usr/sbin:/sbin:$HOME/.local/bin" run "$herdrBin" plugin install --yes cloudmanic/herdr-plus
    fi
  '';

  # herdr ships no screen-detection manifest for omp, so omp's working/idle/
  # blocked state comes only from this herdr-managed extension
  # (~/.omp/agent/extensions/herdr-omp-agent-state.ts). Without it every omp
  # pane reads idle and resume_agents_on_restore has no session to resume.
  # Skip while `integration status` says current (herdr also reports a newer
  # file as current, so a lagging binary never downgrades it); reinstall when
  # missing or outdated. Running omp sessions load it only on restart. Same
  # herdr lookup and missing-herdr skip as herdrPlusPlugin.
  home.activation.herdrOmpIntegration = lib.hm.dag.entryAfter ["writeBoundary"] ''
    herdrBin=""
    if [ -x "$HOME/.local/bin/herdr" ]; then
      herdrBin="$HOME/.local/bin/herdr"
    fi
    if [ -z "$herdrBin" ]; then
      echo "skip herdr omp integration: herdr not found at ~/.local/bin/herdr (mise install)" >&2
    elif grep -q '^omp: current ' <<<"$("$herdrBin" integration status 2>/dev/null || true)"; then
      echo "herdr omp integration current"
    else
      echo "installing herdr omp integration"
      run "$herdrBin" integration install omp
    fi
  '';

  # HeyGen's command-line tool (https://developers.heygen.com/cli). The
  # HyperFrames media-use skill shells out to it for HeyGen's music, image and
  # icon catalog. Installed the way HeyGen documents it: the official installer
  # checks the release against HeyGen's checksums.txt and puts one binary in
  # ~/.local/bin, so `heygen update` keeps working. Only a missing binary is
  # installed (a fresh Mac gets the release pinned here); an existing one is
  # never replaced or downgraded. A failed download warns and never fails the
  # switch; the next switch retries.
  home.activation.heygenCli = let
    version = "v0.13.0";
  in
    lib.mkIf pkgs.stdenv.hostPlatform.isDarwin (
      lib.hm.dag.entryAfter ["writeBoundary"] ''
        if [ -x "$HOME/.local/bin/heygen" ]; then
          echo "heygen present: $("$HOME/.local/bin/heygen" --version 2>/dev/null || echo "version unknown")"
        else
          echo "installing heygen ${version} with HeyGen's official installer"
          heygenTmp="$(/usr/bin/mktemp -d)"
          if /usr/bin/curl -fsSL https://static.heygen.ai/cli/install.sh -o "$heygenTmp/install.sh"; then
            PATH="/usr/bin:/bin:/usr/sbin:/sbin" run ${pkgs.bash}/bin/bash "$heygenTmp/install.sh" --version ${version} \
              || echo "heygen install failed; the next switch retries" >&2
          else
            echo "could not download the heygen installer; the next switch retries" >&2
          fi
          /bin/rm -rf "$heygenTmp"
        fi
      ''
    );

  # Tern's preferences UI rewrites settings.json with an atomic save (temp +
  # rename), so the home.file symlink of old generations never survived — see
  # the note at the home.file block above. Install the repo copy as a real,
  # writable file instead: `just home` pushes the repo version, and
  # `just tern-capture` pulls the live file back after a UI change. A live file
  # that differs is kept as settings.json.dotfiles-backup, never dropped
  # silently. Machine-local files (host_key, host_cert.der, daemon.state,
  # hosts, known_hosts) stay untouched here on purpose — only settings.json
  # travels between machines.
  home.activation.ternSettings = lib.hm.dag.entryAfter ["writeBoundary"] ''
    ternDir="$HOME/Library/Application Support/Tern"
    ternLive="$ternDir/settings.json"
    ternRepo="${./tern/settings.json}"
    if [ -f "$ternLive" ] && ! cmp -s "$ternLive" "$ternRepo"; then
      run mv -f "$ternLive" "$ternLive.dotfiles-backup"
      echo "tern settings: live file differed, kept as settings.json.dotfiles-backup (just tern-capture restores it)"
    fi
    if [ ! -f "$ternLive" ] || ! cmp -s "$ternLive" "$ternRepo"; then
      run mkdir -p "$ternDir"
      run cp -f "$ternRepo" "$ternLive"
      run chmod u+w "$ternLive"
      echo "tern settings: installed. A running Tern keeps its old settings in memory: run Reload settings (command palette) or restart Tern before opening Preferences, or its next save writes them back over this file"
    fi
  '';

  # OmniWM opens its command palette on Control+Option+Space
  # (openCommandPalette in omniwm/settings.toml). macOS ships the same chord as
  # "Select next source in Input menu" (symbolic hotkey 61), so both fire and
  # OmniWM's Health page warns. Turn the macOS one off. `-dict-add` rewrites
  # key 61 only: setting AppleSymbolicHotKeys through CustomUserPreferences or
  # targets.darwin.defaults replaces the whole dict and resets every other
  # system shortcut to its default. activateSettings -u applies it without a
  # logout. The read ends in "|| true": a Mac that never stored key 61 makes
  # plutil fail, and activation runs under set -eu -o pipefail, so the failure
  # would stop it before the later steps.
  home.activation.omniwmPaletteChord = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin (
    lib.hm.dag.entryAfter ["writeBoundary"] ''
      enabled="$(/usr/bin/defaults export com.apple.symbolichotkeys - 2>/dev/null | /usr/bin/plutil -extract AppleSymbolicHotKeys.61.enabled raw -o - - 2>/dev/null || true)"
      if [ "$enabled" != false ]; then
        echo "disabling macOS Control+Option+Space (Select next source in Input menu) for the OmniWM command palette"
        run /usr/bin/defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add 61 \
          '<dict><key>enabled</key><false/><key>value</key><dict><key>parameters</key><array><integer>32</integer><integer>49</integer><integer>786432</integer></array><key>type</key><string>standard</string></dict></dict>'
        run /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u
      fi
    ''
  );

  programs.gpg.enable = true;

  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
    mise.enable = true;
  };

  programs.mise = {
    enable = true;
    enableZshIntegration = true;
    enableBashIntegration = true;
    globalConfig = {
      tools = {
        dotnet = "latest";
        elixir = "latest";
        erlang = "latest";
        go = "latest";
        java = "latest";
        lua = "latest";
        node = "latest";
        python = "3";
        rust = "latest";
        uv = "latest";
        "npm:pnpm" = "latest";
        yarn = "latest";
        deno = "latest";
        bun = "latest";
        herdr = "latest";
        gup = "latest";
        nub = "latest";
      };
      settings = {
        not_found_auto_install = true;
        plugin_autoupdate_last_check_duration = "0";
        idiomatic_version_file_enable_tools = [];
      };
    };
  };

  programs.eza = {
    enable = true;
    enableZshIntegration = true;
    icons = "auto";
    git = true;
    extraOptions = [
      "--group-directories-first"
      "--header"
      "--color=auto"
    ];
  };

  programs.fzf = {
    enable = true;
    enableBashIntegration = true;
    enableZshIntegration = true;
    tmux.enableShellIntegration = true;
    # Atuin owns Ctrl-R (sourced last); disable fzf's history widget to
    # avoid the home-manager Ctrl-R binding conflict. fzf keeps Ctrl-T / Alt-C.
    historyWidget.command = "";
    defaultOptions = [
      "--no-mouse"
    ];
  };

  programs.git = {
    enable = true;
    settings = {
      user = {
        email = "Hello@Apinant.dev";
        name = "Apinant U-suwantim";
      };
      diff-so-fancy = {
        enable = true;
      };
      lfs = {
        enable = true;
      };
      init = {
        defaultBranch = "main";
      };
      merge = {
        conflictStyle = "diff3";
        tool = "meld";
      };
      pull = {
        rebase = true;
      };
      # Portable OcinCloud URL rewrite (folded from the stray ~/.gitconfig).
      url."git@private-git.ocin.cloud:OpenCloud/".insteadOf = "http://gitea-http.gitea.svc.cluster.local:3000/OpenCloud/";
      # Machine-local git config (e.g. the firstmate gitea credential helper,
      # whose path is per-clone) lives in ~/.config/git/config.local — a
      # writable, uncommitted file. A missing include is silently ignored, so
      # this is a portable no-op on machines that don't have it.
      include.path = "~/.config/git/config.local";
    };
  };

  programs.htop = {
    enable = true;
    settings.show_program_path = true;
  };

  programs.lf.enable = true;

  programs.starship = {
    enable = true;
    enableZshIntegration = true;
    enableBashIntegration = true;
    settings = pkgs.lib.importTOML ./starship/starship.toml;
  };

  programs.bash = {
    enable = true;
    initExtra = atuinAiTokenExport;
  };

  programs.zsh = {
    enable = true;
    # We run compinit ourselves in zshrc (cached, daily) — HM's default
    # `autoload -U compinit && compinit` is uncached and slower.
    enableCompletion = false;
    # Early bailout must run before tools that need a TTY (order 500),
    # so non-interactive shells (omp ! commands, CI, scripted `zsh -i`)
    initContent = lib.mkMerge [
      (lib.mkOrder 500 ''
        # Non-TTY / agent path (omp ! commands, CI, scripted zsh -i)
        if [[ ! -t 0 || ! -t 1 ]]; then
          export PATH="$HOME/.local/bin:$HOME/.bun/bin:$HOME/bin:/opt/homebrew/opt/libpq/bin:/opt/homebrew/opt/postgresql@18/bin:$PATH"
          export PNPM_HOME="$HOME/Library/pnpm"
          case ":$PATH:" in
            *":$PNPM_HOME/bin:"*) ;;
            *) export PATH="$PNPM_HOME/bin:$PATH" ;;
          esac
          [[ -x "$(command -v mise)" ]] && eval "$(mise activate zsh)" 2>/dev/null || true
          return 2>/dev/null || true
        fi
      '')
      (lib.mkOrder 1000 (builtins.readFile ./zsh/zshrc))
      # Before atuin's init (order 1500); the TTY check is inside the snippet.
      (lib.mkOrder 1400 atuinAiTokenExport)
      # atuin's zsh init unconditionally PREPENDS itself to
      # ZSH_AUTOSUGGEST_STRATEGY, so suggestions come from `atuin search`
      # (its own SQLite DB, prefix mode, --author '$all-user') instead of
      # zsh's own $history — and the `history` strategy only runs when atuin
      # returns nothing. Result: the suggestion is atuin's newest match, not
      # necessarily the command you last ran in this shell. Re-pin the order
      # AFTER atuin's integration (order 1500) so local recency wins and
      # atuin only fills gaps.
      (lib.mkOrder 2000 ''
        if [[ $options[zle] = on ]]; then
          ZSH_AUTOSUGGEST_STRATEGY=(history atuin)
        fi
      '')
      # Real fzf (github.com/junegunn/fzf) as the Ctrl-R picker, piped from
      # Atuin's synced history instead of Atuin's own TUI. Atuin stays the
      # store (sync, dedup, cross-machine, host/exit-code metadata); fzf
      # becomes the interactive picker. Must land after atuin's own ^R
      # binding (order 1500) to win the keymap.
      (lib.mkOrder 2000 ''
        if [[ $options[zle] = on ]]; then
          atuin-fzf-widget() {
            local selected
            selected=$(atuin history list --cmd-only --reverse=false \
              | fzf --scheme=history --query "$BUFFER")
            if [[ -n $selected ]]; then
              BUFFER=$selected
              CURSOR=$#BUFFER
            fi
            zle reset-prompt
          }
          zle -N atuin-fzf-widget
          bindkey -M emacs '^r' atuin-fzf-widget
          bindkey -M viins '^r' atuin-fzf-widget
        fi
      '')
    ];
    # mise activates only in interactive shells (.zshrc). Login/non-interactive
    # shells (`zsh -lc`) used by GUI apps — e.g. ZenNotes' Raycast/CLI installer
    # probing for node/npm — skip .zshrc, so expose mise's shims here too.
    # Hermes bootstrap appends ~/.local/bin to this file and treats a failed
    # write as a failed install. Home Manager publishes it as a nix-store
    # symlink, so the line has to already be here (installer matches
    # PATH=.*\.local/bin and skips the write).
    profileExtra = ''
      export PATH="$HOME/.local/share/mise/shims:$PATH"
      export PATH="$HOME/.local/bin:$PATH"
    '';
    # Usage reporting off for HyperFrames (its CLI and the media-use scripts) and HeyGen's CLI, in
    # every zsh (.zshenv: also `zsh -c` and the shells that start omp and the agents). HyperFrames
    # reads HYPERFRAMES_NO_TELEMETRY, and its skills then skip their usage beacon and feedback
    # reports; HeyGen's CLI reads only HEYGEN_NO_ANALYTICS, not DO_NOT_TRACK.
    envExtra = ''
      export HYPERFRAMES_NO_TELEMETRY=1
      export HEYGEN_NO_ANALYTICS=1
    '';
  };

  programs.tmux = {
    enable = true;
    #keyMode = "vi";
    # clock24 = true;
    # historyLimit = 10000;
    prefix = "C-a";
    plugins = with pkgs.tmuxPlugins; [
      # gruvbox
      vim-tmux-navigator
      # sensible
      pain-control
      open
      copycat
      resurrect
      continuum
      cpu
      battery
      vim-tmux-navigator
    ];
    extraConfig = ''
      new-session -s main
      set -g base-index 1
      set -g mouse on
      set-option -g mouse on

      setw -g xterm-keys on
      set -g default-terminal "tmux-256color"
      set-option -g default-terminal "screen-256color"
      set -g default-terminal "screen-256color"
      set-option -sa terminal-features ',xterm-256color:RGB'
      set-option -g focus-events on
      set-option -sg escape-time 10

      unbind-key n
      unbind-key e
      unbind-key y
      unbind-key o

      set-window-option -g mode-keys vi
      bind-key -T copy-mode-vi v send -X begin-selection
      bind-key -T copy-mode-vi V send -X select-line
      set -s copy-command 'pbcopy'
      bind-key -T copy-mode-vi y send -X copy-pipe-and-cancel 'pbcopy'

      set -g status-justify "left"
      set -g status "on"
      set -g status-style "none"
      set -g message-command-style "bg=colour31"
      set -g status-left-length "100"
      set -g pane-active-border-style "fg=colour254"
      set -g message-command-style "fg=colour231"
      set -g pane-border-style "fg=colour240"
      set -g message-style "bg=colour31"
      set -g status-left-style "none"
      set -g status-right-style "none"
      set -g status-right-length "100"
      set -g message-style "fg=colour231"
      setw -g window-status-style "fg=colour250,bg=default,none"
      setw -g window-status-activity-style "fg=colour250,bg=default,none"
      setw -g window-status-separator ""
      set -g status-left "#[fg=colour16,bg=colour254,bold] #S #[fg=colour254,bg=default,nobold,nounderscore,noitalics]"
      set -g status-right ""
      setw -g window-status-format "#[fg=colour244,bg=default] #I #[fg=colour250,bg=default] #W#{?window_zoomed_flag,[Z],} "
      setw -g window-status-current-format "#[fg=colour234,bg=colour31,nobold,nounderscore,noitalics]#[fg=colour117,bg=colour31] #I #[fg=colour231,bg=colour31,bold] #W#{?window_zoomed_flag,[Z],} #[fg=colour31,bg=default,nobold,nounderscore,noitalics]"
      set -g status-position top

      set -g default-shell /bin/zsh
    '';
  };

  programs.home-manager.enable = true;
  programs.nix-index.enable = false;

  # programs.alacritty.enable = true;

  programs.bat.enable = true;
  programs.bat.config.theme = "Nord";
  #programs.zsh.shellAliases.cat = "${pkgs.bat}/bin/bat";

  programs.zoxide.enable = true;

  programs.atuin = {
    enable = true;
    enableZshIntegration = true;
    enableBashIntegration = true;
    flags = ["--disable-up-arrow" "--disable-ctrl-r"];
    # config.toml is a read-only store symlink: `/model`, `atuin setup` and
    # `atuin config set` cannot save into it, so change settings here.
    # forceOverwriteSettings lets the link replace a regular file (atuin
    # writes a default config.toml whenever it runs and finds none).
    forceOverwriteSettings = true;
    settings = {
      sync_address = "https://atuin.home.0dl.me";
      enter_accept = true;
      # Tolerate a llama-swap cold model load (~30s) behind Atuin AI.
      network_timeout = 180;
      search_mode = "daemon-fuzzy";
      sync.records = true;
      daemon = {
        enabled = true;
        autostart = true;
      };
      # No api_token: a value here would override ATUIN_AI__API_TOKEN, which
      # the shells export from the secretspec-managed ~/.config/atuin/ai-token.
      ai = {
        enabled = true;
        endpoint = "https://atuin-ai.home.0dl.me";
        model = "qwen3.5-9b";
      };
    };
  };

  programs.k9s = {
    enable = true;
    settings = {
      k9s = {
        ui = {
          headless = true;
          logoless = true;
          skin = "transparent";
        };
      };
    };
    skins = {
      transparent = {
        k9s = {
          body.bgColor = "default";
          prompt.bgColor = "default";
          info.sectionColor = "default";
          dialog = {
            bgColor = "default";
            labelFgColor = "default";
            fieldFgColor = "default";
          };
          frame = {
            crumbs.bgColor = "default";
            title = {
              bgColor = "default";
              counterColor = "default";
            };
            menu.fgColor = "default";
          };
          views = {
            charts.bgColor = "default";
            table = {
              bgColor = "default";
              header = {
                fgColor = "default";
                bgColor = "default";
              };
            };
            xray.bgColor = "default";
            logs = {
              bgColor = "default";
              indicator = {
                bgColor = "default";
                toggleOnColor = "default";
                toggleOffColor = "default";
              };
            };
            yaml = {
              colonColor = "default";
              valueColor = "default";
            };
          };
        };
      };
    };
  };

  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    settings = {
      # Global defaults (Host *)
      "*" = {
        User = "root";
        StrictHostKeyChecking = "no";
        AddKeysToAgent = "yes";
        UseKeychain = "yes";
      };

      # ~/.ssh/config
      "github.com" = {
        HostName = "ssh.github.com";
        Port = 443;
        # The synced key ~/.ssh/id_ed25519 also lies on the VM, so GitHub gets one key per computer.
        IdentityFile = ["~/.ssh/id_ed25519_github" "~/.ssh/id_ed25519"];
        IdentitiesOnly = "yes";
      };

      ## office
      ${jumphost.alias} = {
        HostName = jumphost.hostname;
        User = jumphost.user;
        IdentityFile = "~/.ssh/id_ed25519_unit_px";
      };
      "jumphost_server_lab" = {
        HostName = "192.168.50.12";
        User = "ubuntu";
        IdentityFile = "~/.ssh/id_crypt";
      };
      "th-dc" = {
        HostName = "10.159.0.63";
        User = "root";
      };
      "th-dc2" = {
        HostName = "10.152.16.63";
        User = "root";
      };
      "private-git.ocin.cloud" = {
        HostName = "10.159.0.65";
        User = "git";
        IdentityFile = "~/.ssh/id_ed25519";
      };
      "work" = {
        HostName = "lex.local";
        User = "lex";
        IdentityFile = "~/.ssh/id_crypt";
      };

      ## homelab
      "pxc_lab" = {
        HostName = "10.0.10.180";
        User = "root";
        IdentityFile = "~/.ssh/id_crypt";
      };
      "pxc_root" = {
        HostName = "10.0.10.10";
        User = "root";
        IdentityFile = "~/.ssh/id_crypt";
      };
      "pxc_llm" = {
        HostName = "10.0.10.79";
        User = "root";
        IdentityFile = "~/.ssh/id_crypt";
      };
      "pxc_hermes" = {
        HostName = "10.0.10.29";
        User = "ubuntu";
        IdentityFile = "~/.ssh/id_ed25519";
      };
      "px_root" = {
        HostName = "192.168.1.179";
        User = "root";
        IdentityFile = "~/.ssh/id_crypt";
      };
      "px_lab" = {
        HostName = "192.168.1.31";
        User = "root";
        IdentityFile = "~/.ssh/id_crypt";
      };
      "home 10.0.10.249" = {
        HostName = "10.0.10.249";
        User = "le";
        IdentityFile = "~/.ssh/id_crypt";
      };
      "office-home 10.0.10.126" = {
        HostName = "10.0.10.126";
        User = "le";
        IdentityFile = "~/.ssh/id_crypt";
      };

      ## homelab-remote
      "dxc.0dl.me" = {
        ProxyCommand = "cloudflared access ssh --hostname %h";
        User = "root";
      };
      "hs.0dl.me" = {
        ProxyCommand = "cloudflared access ssh --hostname %h";
        User = "ubuntu";
      };
      "sxc.voidbox.io" = {
        ProxyCommand = "cloudflared access ssh --hostname %h";
        User = "root";
      };
      "ps.voidbox.io" = {
        ProxyCommand = "cloudflared access ssh --hostname %h";
        User = "root";
      };
    };
  };
}
