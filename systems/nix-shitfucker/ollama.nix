{pkgs, ...}: let
  model = import ../../common/karakeep-model.nix;
in {
  services.ollama = {
    enable = true;
    package = pkgs.ollama-cpu;
    host = "127.0.0.1";
    loadModels = [model.name];
    environmentVariables = {
      OLLAMA_NO_CLOUD = "1";
      OLLAMA_NUM_PARALLEL = "1";
      OLLAMA_CONTEXT_LENGTH = toString model.contextLength;
      OLLAMA_KEEP_ALIVE = "1m";
    };
  };

  systemd.services.ollama.serviceConfig = {
    CPUQuota = "200%";
    MemoryMax = "3G";
    Nice = 10;
  };
}
