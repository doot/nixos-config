{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (import ../../common/karakeep-tunnel.nix {inherit lib;}) user endpoint ed25519Key;
  cfg = config.services.karakeep.inferenceTunnel;
  nsf = (import ../../common/network.nix).hosts.nix-shitfucker;
  hostPin = config.programs.ssh.knownHosts.nsf-forgejo;
  socket = "/run/${user}/generate.sock";
  group = "karakeep-inference-access";
in {
  options.services.karakeep.inferenceTunnel = {
    enable = lib.mkEnableOption "the restricted SSH transport to nsf for Karakeep";
    baseURL = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "unix://${socket}";
      description = "Worker HTTP transport over the local SSH forwarding socket.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.elem nsf.fqdn hostPin.hostNames && ed25519Key.check hostPin.publicKey;
        message = "Karakeep requires the verified nsf OS ed25519 key under its system known-hosts alias.";
      }
    ];
    users.groups.${group} = {};
    systemd.services = {
      karakeep-workers = {
        wants = ["karakeep-inference-tunnel.service"];
        after = ["karakeep-inference-tunnel.service"];
        # Web and workers share a UID; grant access to the worker unit, not the account.
        serviceConfig.SupplementaryGroups = [group];
      };
      karakeep-inference-tunnel = {
        description = "Karakeep inference over SSH to nsf";
        wantedBy = ["multi-user.target"];
        wants = ["network-online.target"];
        after = ["network-online.target"];
        restartTriggers = [config.environment.etc."ssh/ssh_known_hosts".source];
        startLimitIntervalSec = 0;
        serviceConfig = {
          DynamicUser = true;
          Group = group;
          RuntimeDirectory = user;
          RuntimeDirectoryMode = "0750";
          LoadCredential = "identity:${config.sops.secrets.karakeep-inference-tunnel-key.path}";
          ExecStart = lib.concatStringsSep " " [
            "${pkgs.openssh}/bin/ssh -F none -NT"
            "-o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none -i %d/identity"
            "-o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519 -o UpdateHostKeys=no"
            "-o HostKeyAlias=${nsf.fqdn} -o GlobalKnownHostsFile=/etc/ssh/ssh_known_hosts -o UserKnownHostsFile=none"
            "-o ExitOnForwardFailure=yes -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=3"
            "-o StreamLocalBindMask=0117 -o StreamLocalBindUnlink=yes"
            "-L ${socket}:${endpoint} ${user}@${nsf.ip}"
          ];
          Restart = "always";
          RestartSec = "5s";
          NoNewPrivileges = true;
          ProtectHome = true;
          PrivateTmp = true;
          CapabilityBoundingSet = "";
          RestrictAddressFamilies = ["AF_INET" "AF_UNIX"];
        };
      };
    };
  };
}
