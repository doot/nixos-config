{host}: let
  inherit (host) lib pkgs;
  cfg = host.config.containers.hermes.config.services.hermes-agent;
  lcm = lib.findFirst (plugin: (plugin.repo or null) == "hermes-lcm") (throw "Missing hermes-lcm plugin") cfg.extraPlugins;
  python = cfg.package.python.withPackages (_: cfg.extraPythonPackages);
in
  pkgs.runCommand "hermes-lcm-config" {
    configText = builtins.unsafeDiscardStringContext cfg.configFile.text;
  } ''
    export HERMES_HOME="$TMPDIR"
    printf '%s' "$configText" > "$HERMES_HOME/config.yaml"
    cd ${lcm}
    ${python}/bin/python3 -B - <<'PY'
    from config import LCMConfig

    lcm = LCMConfig.from_env()
    assert lcm.context_threshold == ${builtins.toJSON cfg.settings.lcm.context_threshold}, lcm.context_threshold
    assert lcm.config_sources["context_threshold"] == "config_yaml:lcm.context_threshold"
    PY
    touch "$out"
  ''
