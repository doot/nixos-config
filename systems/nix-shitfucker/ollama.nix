{pkgs, ...}: {
  services.ollama = {
    enable = true;
    package = pkgs.ollama-cpu;
    host = "127.0.0.1";
    loadModels = ["qwen2.5:1.5b"];
    environmentVariables = {
      OLLAMA_NO_CLOUD = "1";
      OLLAMA_NUM_PARALLEL = "1";
      OLLAMA_CONTEXT_LENGTH = "2048";
      OLLAMA_KEEP_ALIVE = "1m";
    };
  };

  systemd.services.ollama.serviceConfig = {
    CPUQuota = "200%";
    MemoryMax = "3G";
    Nice = 10;
  };
}
