{inputs}: let
  pkgs = inputs.nixpkgs-unstable.legacyPackages.x86_64-linux;
  inherit (pkgs) lib;
  config = inputs.self.nixosConfigurations.nix-slopfucker.config.containers.hermes.config;
  cfg = config.services.hermes-agent;
  gateway = config.systemd.services.hermes-agent;
  service = gateway.serviceConfig;
  rule = "d ${cfg.stateDir}/.hermes/skills 0700";
  migrate = lib.getExe (import ../systems/nix-slopfucker/hermes-migrate-skills.nix {inherit pkgs;});
in
  assert lib.assertMsg (builtins.elem "${rule} ${cfg.user} ${cfg.group} - -" config.systemd.tmpfiles.rules) "Hermes skills must not inherit setgid";
  assert lib.hasInfix (builtins.unsafeDiscardStringContext migrate) gateway.preStart;
  assert service.RestrictSUIDSGID && service.UMask == "0007";
    pkgs.runCommand "hermes-skill-snapshot" {
      nativeBuildInputs = [
        pkgs.systemd
        (cfg.package.python.withPackages (ps: [ps.packaging ps.psutil ps.python-dotenv ps.ruamel-yaml]))
      ];
      PYTHONPATH = inputs.hermes-agent.outPath;
    } ''
      umask ${service.UMask}
      mkdir "$TMPDIR/root"
      cd "$TMPDIR/root"
      export HOME="$PWD${cfg.stateDir}" HERMES_MANAGED=nixos
      export HERMES_HOME="$HOME/.hermes" HERMES_BUNDLED_PLUGINS="$PWD/plugins"
      mkdir -p "$HERMES_HOME" "$HERMES_BUNDLED_PLUGINS"
      printf 'nixos' > "$HERMES_HOME/.managed"
      printf '%s\n' '${rule} - - - -' | systemd-tmpfiles --root="$PWD" --create -
      ${migrate}
      python -BP ${./hermes-skill-snapshot.py}
      ${migrate}
      install -m644 /dev/null "$out"
    ''
