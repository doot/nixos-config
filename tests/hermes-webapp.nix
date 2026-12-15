{inputs}: let
  inherit (inputs.nixpkgs) lib;
  pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
  network = import ../common/network.nix;
  fqdn = network.hosts.nix-media-docker.fqdn;
  hermes = inputs.self.nixosConfigurations.nix-slopfucker.config.containers.hermes.config;
  inherit (hermes.services.hermes-agent) settings;
  package = lib.findFirst (p: p.pname or null == "hermes-agent") (throw "Missing Hermes CLI") hermes.environment.systemPackages;
  stamp = builtins.fromJSON (builtins.unsafeDiscardStringContext package.installStampFile.text);
  cfg =
    (lib.nixosSystem {
      system = "x86_64-linux";
      specialArgs = {
        inherit fqdn;
        outputs.nixosConfigurations.nix-slopfucker.config.containers.hermes = {
          localAddress = "10.100.0.2";
          config.services.hermes-agent.settings.webapp = {
            port = 9120;
            public_url = "https://hermes.${fqdn}";
          };
        };
      };
      modules = [
        ../modules/nginx-proxy
        ../systems/nix-media-docker/hermes.nix
        {
          roles.nginx-proxy.enable = true;
          environment.etc."ssh/ssh_known_hosts".text = "";
          security.acme = {
            acceptTerms = true;
            defaults.email = "test@example.invalid";
            certs.${fqdn}.domain = "*.${fqdn}";
          };
          system.stateVersion = "26.05";
        }
      ];
    }).config;
in
  assert lib.assertMsg (lib.hasPrefix "${package}/bin/hermes " hermes.systemd.services.hermes-agent.serviceConfig.ExecStart)
  "The gateway and CLI must use the same Hermes package";
  assert lib.assertMsg (stamp.commit == inputs.hermes-agent.rev && lib.versionAtLeast stamp.baseVersion "0.21.3")
  "Hermex requires Hermes to report at least 0.21.3 from /api/status";
  assert lib.assertMsg (lib.elem "dashboard_auth/basic" settings.plugins.enabled)
  "The password authentication provider must be explicitly enabled";
  assert lib.assertMsg (!settings.dashboard.session_token_auth.enabled
    && lib.all (name: lib.elem "dashboard_auth/${name}" settings.plugins.disabled) ["nous" "self_hosted" "session_token" "drain"])
  "Alternative authentication providers must remain disabled";
  assert lib.assertMsg (!settings.telemetry.shared_metrics.enabled && !settings.telemetry.shared_metrics.send)
  "Shared metrics collection and sending must remain disabled";
    pkgs.runCommand "hermes-webapp-tests" {
      nativeBuildInputs = [pkgs.python3 pkgs.nginx pkgs.openssl pkgs.apacheHttpd];
      TEST_CONFIG = builtins.toJSON {
        command = cfg.systemd.services.nginx.serviceConfig.ExecStart;
        authFile = cfg.services.nginx.virtualHosts."hermes.${fqdn}".basicAuthFile;
        upstream = cfg.services.nginx.virtualHosts."hermes.${fqdn}".locations."/".proxyPass;
        nginxGroups = cfg.users.users.nginx.extraGroups;
        tunnel = cfg.systemd.services.hermes-webapp-tunnel.serviceConfig;
        nginxPrivateDevices = cfg.systemd.services.nginx.serviceConfig.PrivateDevices;
      };
    } ''
      python ${./hermes-webapp.py}
      touch "$out"
    ''
