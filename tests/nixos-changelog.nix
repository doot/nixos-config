{
  host,
  inputs,
}: let
  inherit (host) pkgs lib;
  inherit (pkgs.stdenv.hostPlatform) system;
  cfg =
    (host.extendModules {
      modules = [
        {
          roles.nixos-changelog = {
            ntfyUrl = "http://localhost";
            atomFeed.feedDir = ".";
          };
        }
      ];
    }).config;
  inherit (cfg.systemd) services;
  upgrade = services.nixos-upgrade.serviceConfig;
  notifier = lib.removePrefix "-" (lib.removeSuffix " start" (lib.last upgrade.ExecStartPre));
  atom = lib.last (lib.splitString " " services.nixos-changelog-atom.serviceConfig.ExecStart);
  ntfy = cfg.services.ntfy-sh;
  server = pkgs.writeText "server.yml" (builtins.toJSON {
    inherit (ntfy.settings) message-size-limit cache-duration;
    base-url = cfg.roles.nixos-changelog.ntfyUrl;
    listen-http = "-";
    listen-unix = "ntfy.sock";
    attachment-cache-dir = "attachments";
  });
  nightly = inputs.neovim-nightly-overlay.packages.${system}.default;
  wezterm = inputs.wezterm.packages.${system}.default.version;
  versions = package: let
    testHost = host.extendModules {
      modules = [
        {
          roles.neovim.enable = lib.mkForce true;
          programs.neovim.package = lib.mkForce package;
        }
      ];
    };
  in
    builtins.fromJSON testHost.config.environment.etc."nixos-changelog/nightlies.json".text;
in
  assert lib.assertMsg (
    upgrade.Type
    == "oneshot"
    && lib.hasPrefix "-" (lib.last upgrade.ExecStartPre)
    && lib.any (cmd: lib.hasPrefix "-" cmd && lib.hasSuffix "${notifier} report" cmd) upgrade.ExecStopPost
    && !(services ? nixos-changelog-notify)
  ) "Run best-effort changelog hooks on the upgrade itself";
  assert versions nightly
  == {
    inherit wezterm;
    neovim = nightly.version;
  };
  assert versions pkgs.neovim-unwrapped == {inherit wezterm;};
    pkgs.runCommand "nixos-changelog" {nativeBuildInputs = [pkgs.python3 pkgs.curl ntfy.package];} ''
      mkdir modules
      ln -s ${../modules/nixos-changelog} modules/nixos-changelog
      python3 -B ${./test_nightlies.py} -v
      substitute ${notifier} notify \
        --replace-fail /nix/var/nix/profiles "$PWD/profiles" \
        --replace-fail /var/lib/nixos-upgrade-report "$PWD/state"
      bash ${./nixos-upgrade-report.sh} ${server}
      python3 -B ${./changelog-inline.py} ${atom} ${../modules/nixos-changelog/changelog.py} ${ntfy.settings.message-size-limit}
      touch "$out"
    ''
