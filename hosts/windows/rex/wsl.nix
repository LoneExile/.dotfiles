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
      # Ling-3.0-tiny (7.9B total, 1.3B active; llama.cpp arch bailingmoe3), the official Q8_0 GGUF
      # (7.83 GiB) from https://huggingface.co/inclusionAI/Ling-3.0-tiny-GGUF. --jinja: its chat template
      # (thinking, tool calls) needs llama.cpp's jinja renderer.
      models."ling-3.0-tiny" = {
        file = "/home/lex/models/Ling-3.0-tiny-Q8_0.gguf";
        args = ["-ngl" "99" "-c" "32768" "--jinja"];
      };
    };
  };
}
