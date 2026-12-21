{host}: let
  inherit (host) lib pkgs;
  fixture = host.extendModules {
    modules = [{containers.hermes.bindMounts."/var/lib/hermes-secrets/karakeep/config.json" = {};}];
  };
  cfg = fixture.config.containers.hermes.config.services.hermes-agent;
  # Keep only the launcher's build dependency, not every tool in config.yaml.
  settings = builtins.fromJSON (builtins.unsafeDiscardStringContext cfg.configFile.text);
  server = settings.mcp_servers.karakeep;
  launcher = cfg.settings.mcp_servers.karakeep.command;
in
  assert lib.assertMsg (server.enabled && server.command == launcher && !server.sampling.enabled)
  "Karakeep MCP must be enabled without sampling when the credential is mounted";
  assert lib.assertMsg (lib.sort builtins.lessThan server.tools.include == ["get-bookmark" "get-bookmark-content" "search-bookmarks"])
  "Karakeep MCP must expose only bookmark search, metadata and content reads";
    pkgs.runCommand "karakeep-mcp-check" {} ''
      test -x ${lib.escapeShellArg launcher}
      touch "$out"
    ''
