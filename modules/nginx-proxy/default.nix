# Module to generate nginx reverse proxy vhosts from a list of proxy entries
{
  config,
  lib,
  options,
  fqdn,
  ...
}: let
  cfg = config.roles.nginx-proxy;
  defaultProxyHost = "http://127.0.0.1";
in {
  options.roles.nginx-proxy = {
    enable = lib.mkEnableOption "nginx reverse proxy role";
    workerConnections = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Connection limit per worker, including upstream connections; null leaves nginx unchanged";
    };
    openFileLimit = lib.mkOption {
      type = lib.types.nullOr (lib.types.submodule {
        options = {
          soft = lib.mkOption {
            type = lib.types.ints.positive;
            description = "Soft file-descriptor limit";
          };
          hard = lib.mkOption {
            type = lib.types.ints.positive;
            description = "Hard file-descriptor limit";
          };
        };
      });
      default = null;
      description = "nginx service file-descriptor limits; null preserves the systemd defaults";
    };
    acme = {
      enable = lib.mkEnableOption "ACME wildcard certificate";
      email = lib.mkOption {
        type = lib.types.str;
        description = "Email for ACME account";
      };
      dnsProvider = lib.mkOption {
        type = lib.types.str;
        description = "DNS provider for ACME DNS-01 challenge";
      };
      dnsResolver = lib.mkOption {
        type = lib.types.str;
        default = "8.8.8.8";
        description = "DNS resolver for propagation checks. Needed due to using a wildcard and the fact that we hijack these DNS entries locally.";
      };
      environmentFile = lib.mkOption {
        type = lib.types.str;
        description = "Path to environment file with DNS provider credentials";
      };
    };
    proxies = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Subdomain name for the vhost";
          };
          onlySSL = lib.mkEnableOption "HTTPS without an HTTP redirect server";
          proxyRoot = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Proxy / to the upstream. Disable to return 404 outside extraLocations.";
          };
          port = lib.mkOption {
            type = lib.types.nullOr (lib.types.either lib.types.int lib.types.str);
            default = null;
            description = "Port to proxy to (int or string)";
          };
          unixSocket = lib.mkOption {
            type = lib.types.nullOr lib.types.path;
            default = null;
            description = "Unix socket upstream, mutually exclusive with port";
          };
          proxyPassHost = lib.mkOption {
            type = lib.types.str;
            default = defaultProxyHost;
            description = "Host to proxy to";
          };
          extraConfig = lib.mkOption {
            type = lib.types.str;
            default = "";
            description = "Extra nginx config for the location block";
          };
          replaceForwardedHeaders = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Replace client forwarding headers when nginx is the sole ingress proxy";
          };
          allowAddresses = lib.mkOption {
            type = lib.types.listOf (lib.types.strMatching "[0-9a-fA-F.:/]+");
            default = [];
            description = "Allowed client IPs or CIDRs; empty permits all clients";
          };
          extraLocations = lib.mkOption {
            type =
              lib.types.addCheck
              (options.services.nginx.virtualHosts.type.getSubOptions []).locations.type
              (locations: !(locations ? "/"));
            default = {};
            description = "Additional nginx locations; / is reserved for the generated proxy or fallback";
          };
          default = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Whether this is the default vhost";
          };
        };
      });
      default = [];
      description = "List of reverse proxy entries";
    };
  };
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      assertions =
        map (proxy: {
          assertion =
            if proxy.proxyRoot
            then (proxy.port != null) != (proxy.unixSocket != null)
            else
              proxy.extraLocations
              != {}
              && proxy.port == null
              && proxy.unixSocket == null
              && proxy.proxyPassHost == defaultProxyHost
              && proxy.extraConfig == ""
              && !proxy.replaceForwardedHeaders;
          message =
            if proxy.proxyRoot
            then "nginx proxy ${proxy.name} must set exactly one of port or unixSocket"
            else "nginx proxy ${proxy.name} requires extraLocations and no root proxy settings when proxyRoot is disabled";
        })
        cfg.proxies;
      networking.firewall.allowedTCPPorts = [80 443];
      services.nginx = {
        enable = true;
        statusPage = true;
        eventsConfig = lib.mkIf (cfg.workerConnections != null) ''
          worker_connections ${toString cfg.workerConnections};
        '';
        virtualHosts = builtins.listToAttrs (
          builtins.map (proxy: {
            name = "${proxy.name}.${fqdn}";
            value = {
              inherit (proxy) default onlySSL;
              useACMEHost = fqdn;
              forceSSL = !proxy.onlySSL;
              extraConfig = lib.optionalString (proxy.allowAddresses != []) (
                lib.concatMapStringsSep "\n" (address: "allow ${address};") proxy.allowAddresses
                + "\ndeny all;"
              );
              locations =
                proxy.extraLocations
                // {
                  "/" =
                    if !proxy.proxyRoot
                    then {return = "404";}
                    else {
                      proxyPass =
                        if proxy.unixSocket != null
                        then "http://unix:${proxy.unixSocket}:"
                        else "${proxy.proxyPassHost}:${toString proxy.port}";
                      proxyWebsockets = true;
                      recommendedProxySettings = !proxy.replaceForwardedHeaders && config.services.nginx.recommendedProxySettings;
                      extraConfig =
                        lib.optionalString proxy.replaceForwardedHeaders ''
                          proxy_set_header Host $host;
                          proxy_set_header X-Real-IP $remote_addr;
                          proxy_set_header X-Forwarded-For $remote_addr;
                          proxy_set_header X-Forwarded-Proto $scheme;
                          proxy_set_header X-Forwarded-Host $host;
                          proxy_set_header X-Forwarded-Server $hostname;
                        ''
                        + proxy.extraConfig;
                    };
                };
            };
          })
          cfg.proxies
        );
      };
    })
    (lib.mkIf (cfg.enable && cfg.openFileLimit != null) {
      assertions = [
        {
          assertion = cfg.openFileLimit.soft <= cfg.openFileLimit.hard;
          message = "roles.nginx-proxy.openFileLimit.soft must not exceed the hard limit";
        }
        {
          assertion = cfg.workerConnections == null || cfg.openFileLimit.soft >= cfg.workerConnections;
          message = "roles.nginx-proxy.openFileLimit.soft must cover workerConnections";
        }
      ];
      systemd.services.nginx.serviceConfig.LimitNOFILE = "${toString cfg.openFileLimit.soft}:${toString cfg.openFileLimit.hard}";
    })
    (lib.mkIf (cfg.enable && cfg.acme.enable) {
      security.acme = {
        acceptTerms = true;
        defaults.email = cfg.acme.email;
        defaults.dnsResolver = cfg.acme.dnsResolver;
        certs.${fqdn} = {
          domain = "*.${fqdn}";
          inherit (cfg.acme) dnsProvider environmentFile;
        };
      };
      users.users.nginx.extraGroups = ["acme"];
    })
  ];
}
