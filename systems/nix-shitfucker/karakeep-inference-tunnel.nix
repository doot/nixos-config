{
  config,
  lib,
  ...
}: let
  inherit (import ../../common/karakeep-tunnel.nix {inherit lib;}) user addr port endpoint ed25519Key;
  nmd = (import ../../common/network.nix).hosts.nix-media-docker.ip;
  ollama = config.services.ollama;
  key = ollama.karakeepClientPublicKey;
in {
  options.services.ollama.karakeepClientPublicKey = lib.mkOption {
    type = lib.types.nullOr ed25519Key;
    default = null;
    description = "Verified nmd tunnel public key (algorithm and key only); null disables Karakeep access.";
  };

  config = lib.mkIf (key != null) {
    assertions = [
      {
        assertion = ollama.enable && ollama.host == addr && !ollama.openFirewall && ollama.port != port;
        message = "The Karakeep gateway requires a separate loopback-only Ollama upstream.";
      }
      {
        assertion = config.services.openssh.enable && lib.elem 22 config.services.openssh.ports;
        message = "The Karakeep tunnel uses nsf's existing OS SSH listener on port 22.";
      }
    ];

    users.groups.${user} = {};
    users.users.${user} = {
      isSystemUser = true;
      group = user;
      hashedPassword = "*";
      openssh.authorizedKeys.keys = [''from="${nmd}",restrict,port-forwarding,permitopen="${endpoint}" ${key}''];
    };

    services.openssh.extraConfig = ''
      Match User ${user}
        AuthenticationMethods publickey
        AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
        AuthorizedKeysCommand none
        TrustedUserCAKeys none
        AllowTcpForwarding local
        AllowStreamLocalForwarding no
        PermitOpen ${endpoint}
        PermitListen none
        PermitTunnel no
        MaxSessions 0
      Match all
    '';

    services.nginx = {
      enable = true;
      virtualHosts.karakeep-inference = {
        listen = [{inherit addr port;}];
        extraConfig = "access_log off;";
        locations."/".return = 404;
        locations."= /api/generate" = {
          recommendedProxySettings = false;
          proxyPass = "http://${ollama.host}:${toString ollama.port}/api/generate";
          extraConfig = ''
            if ($request_method != POST) { return 405; }
            if ($request_uri != /api/generate) { return 404; }
            proxy_pass_request_headers off;
            proxy_set_header Host 127.0.0.1;
            proxy_set_header Content-Type application/json;
            proxy_http_version 1.1;
            proxy_buffering off;
            proxy_read_timeout 180s;
          '';
        };
      };
    };
  };
}
