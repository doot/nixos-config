{
  inputs,
  unstableOverlay,
}: let
  inherit (inputs.nixpkgs) lib;
  inherit (import ../common/network.nix) hosts;
  inherit (import ../common/karakeep-tunnel.nix {inherit lib;}) user addr port endpoint;
  # RFC 8032 §7.1 test vector, never a deployment identity.
  publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea";
  identityFile = "/run/karakeep-test/identity";
  fixture = nixpkgs: modules:
    nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules =
        [
          {
            boot.isContainer = true;
            system.stateVersion = "26.11";
          }
        ]
        ++ modules;
    };
  client = fixture inputs.nixpkgs [
    unstableOverlay
    ../systems/nix-media-docker/karakeep-inference.nix
    ../systems/nix-media-docker/karakeep-inference-tunnel.nix
    {
      options.sops.secrets.karakeep-inference-tunnel-key.path = lib.mkOption {
        type = lib.types.str;
        default = identityFile;
      };
      config = {
        services.karakeep = {
          enable = true;
          inferenceTunnel.enable = true;
        };
        programs.ssh.knownHosts.nsf-forgejo = {
          inherit publicKey;
          hostNames = [hosts.nix-shitfucker.fqdn];
        };
      };
    }
  ];
  server = fixture inputs.nixpkgs-unstable [
    ../systems/nix-shitfucker/ollama.nix
    ../systems/nix-shitfucker/karakeep-inference-tunnel.nix
    {
      services.openssh = {
        enable = true;
        hostKeys = lib.mkForce []; # sshd -T receives a disposable host key.
      };
      services.ollama.karakeepClientPublicKey = publicKey;
    }
  ];
  c = client.config;
  s = server.config;
  tunnel = c.systemd.services.karakeep-inference-tunnel.serviceConfig;
  service = name: c.systemd.services.${name}.serviceConfig;
  vhost = s.services.nginx.virtualHosts.karakeep-inference;
  generate = vhost.locations."= /api/generate";
  nmdIP = hosts.nix-media-docker.ip;
  package = c.services.karakeep.package;
in
  assert lib.assertMsg (package.drvPath != client.pkgs.unstable-small.karakeep.drvPath)
  "Tagging requires the patched worker";
  assert lib.assertMsg (tunnel.LoadCredential
    == "identity:${identityFile}"
    && lib.elem tunnel.Group (service "karakeep-workers").SupplementaryGroups
    && !lib.elem tunnel.Group ((service "karakeep-web").SupplementaryGroups or []))
  "Only the worker unit may use the inference socket";
  assert lib.assertMsg (s.users.users.${user}.openssh.authorizedKeys.keys == [''from="${nmdIP}",restrict,port-forwarding,permitopen="${endpoint}" ${publicKey}''])
  "Restrict the forwarding key to nmd and the gateway";
  assert lib.assertMsg (map (l: {inherit (l) addr port;}) vhost.listen
    == [{inherit addr port;}]
    && s.services.ollama.host == addr
    && !s.services.ollama.openFirewall)
  "Keep the gateway and Ollama on loopback";
  assert lib.assertMsg (builtins.attrNames vhost.locations
    == ["/" "= /api/generate"]
    && toString vhost.locations."/".return == "404"
    && generate.proxyPass == "http://${addr}:${toString s.services.ollama.port}/api/generate"
    && lib.hasInfix ''if ($request_method != POST) { return 405; }'' generate.extraConfig
    && lib.hasInfix ''if ($request_uri != /api/generate) { return 404; }'' generate.extraConfig)
  "Proxy only exact POST /api/generate requests";
    client.pkgs.runCommand "karakeep-inference-check" {
      nativeBuildInputs = [s.services.openssh.package];
      sshdConfig = client.pkgs.writeText "karakeep-test-sshd.conf" s.services.openssh.extraConfig;
    } ''
      ssh-keygen -q -t ed25519 -N "" -f "$TMPDIR/host-key"
      sshd -T -h "$TMPDIR/host-key" -f "$sshdConfig" -C user=${user},host=localhost,addr=${nmdIP} > effective
      for setting in 'authenticationmethods publickey' 'allowtcpforwarding local' 'allowstreamlocalforwarding no' 'permitlisten none' 'permittunnel no' 'maxsessions 0' 'permitopen ${endpoint}'; do
        grep -Fxi "$setting" effective || { echo "Missing sshd setting: $setting" >&2; exit 1; }
      done
      ${package}/bin/karakeep --version > "$out"
    ''
