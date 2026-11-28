# The values of rex's WSL distro that Nix reads from hosts/windows/rex/wsl.json (the same file the
# Windows sync reads): the host name, the sshd port, the LLM port and exposure, and the model list.
_: let
  wsl = builtins.fromJSON (builtins.readFile ./wsl.json);
in {
  networking.hostName = "rex-wsl";
  dotfiles.wsl = {
    inherit (wsl) sshPort;
    rocm.enable = true;
    llm = {
      enable = true;
      inherit (wsl.llm) port expose;
      apiKeyFile = "/home/lex/.config/dotfiles/llm.env";
      models.qwen3-14b = {
        file = "/home/lex/models/Qwen3-14B-Q4_K_M.gguf";
        args = ["-ngl" "99" "-c" "16384"];
      };
    };
  };
}
