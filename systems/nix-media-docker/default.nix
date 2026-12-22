{
  lib,
  pkgs,
  modulesPath,
  config,
  outputs,
  fqdn,
  ...
}: let
  arionCommon = import ../../arion/common.nix;
  network = import ../../common/network.nix;
  watchstate = config.virtualisation.arion.projects.watchstate.settings.watchstate;
  streamystats = config.virtualisation.arion.projects.streamystats.settings.streamystats;
  tracearr = config.virtualisation.arion.projects.tracearr.settings.tracearr;
  jellydash = config.virtualisation.arion.projects.jellydash.settings.jellydash;
  jellyglance = config.virtualisation.arion.projects.jellyglance.settings.jellyglance;
  jellyfinTranscodeDir = "/run/jellyfin-transcodes";
in {
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ./hardware-configuration.nix # Include the results of the hardware scan.
    ./hermes.nix
  ];

  environment.systemPackages = with pkgs; [
    arion
    distrobox
    docker-compose
    python3
  ];

  system = {
    stateVersion = "23.11";

    # This system is in lxc container, so it will never have kernel upgrades. All upgrades fail when this is enabled due to trying to read boot symlinks that don't exist.
    autoUpgrade.allowReboot = lib.mkForce false;
  };

  boot = {
    isContainer = true;
  };

  # Disable stub and override default nameservers, pihole use port 53 instead
  networking = {
    nameservers = [network.ips.nix-media-docker network.ips.shitholder]; # override due to disabled stub listener
    firewall = {
      checkReversePath = "strict";
      allowedTCPPorts = [
        32400 # Plex
      ];
    };
  };
  services.resolved.settings.Resolve.DNSStubListener = "no";

  virtualisation = {
    docker = {
      enable = true;
      enableOnBoot = true;
      autoPrune = {
        enable = true;
        dates = "daily";
        flags = ["--all"];
      };
      # rootless = {
      #   enable = true;
      #   # setSocketVariable = true;
      # };
      daemon = {
        settings = {
          metrics-addr = "0.0.0.0:9323";
          ipv6 = true;
          fixed-cidr-v6 = "fd18:9732:5931:1::/64";
        };
      };
    };

    arion = {
      backend = "docker";
      projects =
        lib.genAttrs
        ["pihole" "freshrss" "librenms" "plex" "monitoring" "scrobble" "watchstate" "streamystats" "tracearr" "jellydash" "jellyglance"]
        (name: {
          serviceName = name; # systemd service name
          settings.imports = [../../arion/${name}];
        });
    };
  };

  fileSystems."${jellyfinTranscodeDir}" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [
      "size=12G"
      "mode=0700"
      "uid=${config.services.jellyfin.user}"
      "gid=${config.services.jellyfin.group}"
      "nodev"
      "nosuid"
      "noexec"
      "nofail"
    ];
  };

  # Supress systemd units that don't work because of LXC
  systemd = {
    tmpfiles.rules = [
      "d ${watchstate.dataDir} 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
      # The image assigns PostgreSQL ownership; preserve it on rebuild.
      "d ${streamystats.dataDir} 0700 - - -"
      "d ${jellydash.dataDir} 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
      "d ${tracearr.dataDir} 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
      "d ${tracearr.dataDir}/data 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
      "d ${tracearr.dataDir}/postgres 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
      "d ${tracearr.dataDir}/redis 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
      "d ${jellyglance.dataDir} 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
      "d ${jellyglance.dataDir}/config 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
      "f ${jellyglance.dataDir}/config/client-env.js 0600 ${arionCommon.puid} ${arionCommon.pgid} -"
      "d ${jellyglance.dataDir}/backups 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
      "d ${jellyglance.dataDir}/postgres 0700 ${arionCommon.puid} ${arionCommon.pgid} -"
    ];

    suppressedSystemUnits = [
      "dev-mqueue.mount"
      "sys-kernel-debug.mount"
      "sys-fs-fuse-connections.mount"
    ];

    # Start tty0 on serial console (needed for proxmox console)
    services = {
      jellyfin.unitConfig.RequiresMountsFor = [jellyfinTranscodeDir];

      "getty@tty1" = {
        enable = lib.mkForce true;
        wantedBy = ["getty.target"]; # to start at boot
        serviceConfig.Restart = "always"; # restart when session is closed
      };

      # Prevent netbird from starting a resolver on port 53, because that fucks shit up, especially on this host that runs a dns server
      netbird.serviceConfig.Environment = [
        "NB_DNS_RESOLVER_ADDRESS=127.0.0.1:4053"
      ];

      # Ensure that mediaDir is not mounted read-only. Systemd unit sets DynamicUser=yes, which implicitly sets ProtectSystem=strict, which mounts everything
      # read-only
      pinchflat.serviceConfig.ReadWritePaths = config.services.pinchflat.mediaDir;

      # TODO: This appears to be required for karakeep-browser to work at the moment. Move this into a module and into a VM rather than container
      karakeep-browser.serviceConfig.PrivateDevices = lib.mkForce "no";
    };
  };

  programs.git.config = {
    # Prevent errors due to ownership of this special override repo
    safe.directory = [
      "/home/doot/nixos-config-priv/.git"
      "/home/doot/nixos-config-priv"
    ];
  };

  # TODO: This appears to be required for karakeep-browser to work at the moment. Move this into a module and into a VM rather than container
  hardware.graphics = {
    enable = true;
    enable32Bit = true;
    extraPackages = with pkgs; [
      # Jellyfin needs VA-API and legacy OpenCL for HDR trickplay on Coffee Lake.
      intel-media-driver
      intel-compute-runtime-legacy1
    ];
  };

  services = {
    nginx.workerProcesses = 4;

    ntfy-sh = {
      enable = true;
      # A newer fallback could migrate the database past the stable backport.
      package = let
        patchedVersion = "2.38.3";
        fallback = pkgs.unstable-small.ntfy-sh;
      in
        lib.mkIf (lib.versionOlder pkgs.ntfy-sh.version patchedVersion) (
          assert lib.assertMsg (fallback.version == patchedVersion) "ntfy: expected fallback ${patchedVersion}, got ${fallback.version}; review database compatibility"; fallback
        );
      # Secret env file providing NTFY_AUTH_USERS + NTFY_AUTH_TOKENS. Generate
      # with `ntfy user hash` (bcrypt) and `ntfy token generate`:
      #   NTFY_AUTH_USERS='hermes...user'
      #   NTFY_AUTH_TOKENS='herme...gent comms'
      environmentFile = "/home/doot/secret_test/ntfy/env";
      settings = {
        base-url = "https://ntfy.${fqdn}";
        listen-http = ":2586";
        behind-proxy = true;
        cache-duration = "720h";
        message-size-limit = "32K";
        # Private instance: deny by default, grant per topic. Users and tokens
        # come from environmentFile above.
        auth-default-access = "deny-all";
        auth-access = [
          # Agent comms channel: agent (token) + phone (password), read-write.
          "hermes:hermes-agent:rw"
          "doot:hermes-agent:rw"
          # Anonymous read-write for the changelog flow: every host's notifier
          # publishes here and the atom reader on this host polls it. Without
          # this explicit grant the server-global deny-all would break it.
          "everyone:nixos-changelog:rw"
        ];
      };
    };

    audiobookshelf = {
      enable = true;
      package = pkgs.unstable-small.audiobookshelf;
    };

    karakeep = {
      package = pkgs.unstable-small.karakeep;
      enable = true;
      browser.enable = true;
      meilisearch.enable = true;
      extraEnvironment = {
        PORT = "3004";
        NODE_OPTIONS = "--max-old-space-size=8192";
        DISABLE_SIGNUPS = "true";
        DB_WAL_MODE = "true";
        SEARCH_NUM_WORKERS = "2";
        SEARCH_JOB_TIMEOUT_SEC = "60";
        WEBHOOK_NUM_WORKERS = "2";
        ASSET_PREPROCESSING_NUM_WORKERS = "3";
        # Crawler Configs
        CRAWLER_NUM_WORKERS = "3";
        CRAWLER_JOB_TIMEOUT_SEC = "300";
        CRAWLER_NAVIGATE_TIMEOUT_SEC = "60";
        CRAWLER_STORE_PDF = "true";
      };
    };

    readeck = {
      package = pkgs.unstable.readeck;
      enable = false; # TODO: Temporarily disable as I am not actively using it
      # READECK_SECRET_KEY must be set:
      environmentFile = "/home/doot/secret_test/readeck/env";
      settings = {
        server = {
          port = 8002;
        };
      };
    };

    pinchflat = {
      enable = true;
      mediaDir = "/media-nfs/pinchflat/";
      secretsFile = "/home/doot/secret_test/pinchflat/env";
      package = pkgs.unstable-small.pinchflat-ngx;
    };

    actual = {
      enable = true;
      settings.port = 9345;
      package = pkgs.unstable-small.actual-server;
    };

    jellyfin = {
      # Jellyfin #16228 keeps sidecar edits from refreshing the whole movie library.
      package = pkgs.unstable-small.jellyfin.overrideAttrs (old: {
        src = pkgs.applyPatches {
          inherit (old) src;
          patchFlags = ["-p1" "--forward" "--fuzz=0"];
          patches = [
            (pkgs.fetchpatch {
              name = "jellyfin-16228.patch";
              url = "https://github.com/jellyfin/jellyfin/commit/7ea2828de337a4a6be1afe8bc62e7bf15aa2aec0.diff";
              hash = "sha256-pvxONU6YHrnPYCI3QJPb6BriYilWuwLz/1c1Vx717GI=";
            })
          ];
        };
      });
      enable = true;
      cacheDir = "/plex/jellyfin/cache";
      # metadata dir is manually configured to "/plex/jellyfin/metadata", but cannot be configured in the service.
      hardwareAcceleration = {
        enable = true;
        type = "vaapi";
        device = "/dev/dri/renderD128";
      };
      transcoding.enableHardwareEncoding = true;
    };

    seerr = {
      enable = true;
      package = pkgs.unstable-small.seerr;
    };
  };

  # Host specific settings for certain roles
  roles = {
    alloy = {
      withSyslogListener = true;
      nginxLogRoutes = lib.concatMap (path: [path "${path}/" "/emby${path}" "/emby${path}/"]) [
        "/Library/Refresh"
        "/Library/Media/Updated"
        "/Library/Movies/Added"
        "/Library/Movies/Updated"
        "/Library/Series/Added"
        "/Library/Series/Updated"
      ];
    };

    # Extra offsite backup for a small subset of data
    borg = {
      enable = true;
      jobName = "borg-nmd";
      verifyAt = "Sat *-*-01..07 08:00";
      repo = "ssh://proxmox-borg@192.168.1.60:2222/volume1/proxmox-nfs/borg-nmd";
      # freshrss/grafana/etc. sqlite DBs are copied live, so borg warns "file
      # changed while we backed it up" (exit 1) and every run is marked failed
      # even though the archive uploads fine. Tolerate the warning here.
      failOnWarnings = false;
      paths = [
        "/var/lib/karakeep"
        "/var/lib/grafana/data"
        "/var/lib/actual"
        "/var/lib/nixos"
        "/etc/group"
        "/etc/machine-id"
        "/etc/passwd"
        "/docker-local/freshrss"
        watchstate.dataDir
        "/home/doot/secret_test"
        "/home/doot/nixos-config-priv"
        "/root/media-nfs.files.txt"
      ];
      # Back up the directory structure of /media-nfs to a file (the media itself is not backed up here)
      preHook = ''
        echo "Backing up directory structure of /media-nfs..."
        find /media-nfs/ 2>/dev/null > /root/media-nfs.files.txt || true
        echo "Done listing files to /root/media-nfs.files.txt."
      '';
    };

    navidrome.enable = true;

    nixos-changelog.atomFeed.enable = true;

    nginx-proxy = {
      enable = true;
      workerConnections = 10000;
      openFileLimit = {
        soft = 65536;
        hard = 524288;
      };
      acme = {
        enable = true;
        email = "jeremy@jhauschildt.com";
        dnsProvider = "digitalocean";
        dnsResolver = "8.8.8.8";
        environmentFile = "/home/doot/secret_test/acme/env";
      };
      proxies = [
        {
          name = "pihole";
          port = 2000;
          extraConfig = ''rewrite ^/$ /admin permanent;'';
        }
        {
          name = "pihole2";
          proxyPassHost = "http://${network.ips.shitholder}";
          port = 2000;
          extraConfig = ''rewrite ^/$ /admin permanent;'';
        }
        {
          name = "freshrss";
          port = 8666;
        }
        {
          name = "librenms";
          port = 7000;
          extraConfig = ''
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        }
        {
          name = "maloja";
          port = 42010;
        }
        {
          name = "ms";
          port = 9078;
          extraConfig = ''
            proxy_buffering off;
          '';
        }
        {
          name = "cadvisor";
          port = 8080;
        }
        {
          name = "plex";
          port = 32400;
          extraConfig = ''
            proxy_buffering off;
          '';
        }
        (import ./jellyfin-proxy.nix)
        {
          name = "seerr";
          inherit (config.services.seerr) port;
        }
        {
          name = "streamystats";
          inherit (streamystats) port;
          extraConfig = ''
            proxy_buffering off;
            proxy_read_timeout 3600s;
          '';
        }
        {
          name = "tracearr";
          inherit (tracearr) port;
          allowAddresses = network.localClientCidrs;
          replaceForwardedHeaders = true;
          extraConfig = ''
            proxy_buffering off;
            proxy_read_timeout 3600s;
            client_max_body_size 512M;
          '';
        }
        {
          name = "jellydash";
          inherit (jellydash) port;
          allowAddresses = network.localClientCidrs;
          replaceForwardedHeaders = true;
          extraConfig = ''
            proxy_buffering off;
            proxy_read_timeout 600s;
            client_max_body_size 24M;
          '';
        }
        {
          name = "jellyglance";
          inherit (jellyglance) port;
          allowAddresses = network.localClientCidrs;
          replaceForwardedHeaders = true;
          # Upstream matches case-insensitively and writes uploads before checking setup.
          extraLocations."~* ^/backup/first-run/restore".return = "403";
          extraConfig = ''
            proxy_buffering off;
            proxy_read_timeout 3600s;
            client_max_body_size 512M;
            # Block upstream's third-party analytics script.
            add_header Content-Security-Policy "script-src 'self' 'unsafe-inline'" always;
          '';
        }
        {
          name = "tautulli";
          port = 8181;
        }
        {
          name = "watchstate";
          inherit (watchstate) port;
          # First-account signup is available only through the loopback port.
          extraLocations."^~ /v1/api/system/auth/signup".return = "403";
          extraConfig = ''
            proxy_set_header X-WatchState-Client-IP $remote_addr;
          '';
        }
        {
          name = "audiobook";
          inherit (config.services.audiobookshelf) port;
        }
        {
          name = "immich";
          proxyPassHost = "http://${network.hosts.nix-shitfucker.fqdn}";
          inherit (config.services.immich) port;
          extraConfig = ''
            client_max_body_size    50000M;
            proxy_request_buffering off;
            proxy_read_timeout      600s;
            proxy_send_timeout      600s;
            send_timeout            600s;
          '';
        }
        {
          name = "readeck";
          inherit (config.services.readeck.settings.server) port;
        }
        {
          name = "karakeep";
          port = config.services.karakeep.extraEnvironment.PORT;
          extraConfig = ''
            client_max_body_size 100M;
            proxy_request_buffering off;
          '';
        }
        {
          name = "pinchflat";
          inherit (config.services.pinchflat) port;
        }
        {
          name = "git";
          proxyPassHost = "http://${network.hosts.nix-shitfucker.fqdn}";
          port = outputs.nixosConfigurations.nix-shitfucker.config.services.forgejo.settings.server.HTTP_PORT;
          extraConfig = ''
            client_max_body_size 512M;
          '';
        }
        {
          name = "navidrome";
          port = config.services.navidrome.settings.Port;
        }
        {
          name = "actual";
          inherit (config.services.actual.settings) port;
        }
        {
          name = "ntfy";
          port = 2586;
          # ntfy's subscribe stream is a long-lived chunked response; default
          # proxy_buffering withholds it from HTTP/1.1 clients (the agent), and a
          # long read timeout stops nginx cutting the idle-but-alive stream.
          extraConfig = ''
            proxy_buffering off;
            proxy_read_timeout 3600s;
          '';
        }
        # {
        #   name = "gitea-mirror";
        #   proxyPassHost = "http://${outputs.nixosConfigurations.nix-shitfucker._module.specialArgs.fqdn}";
        #   port = outputs.nixosConfigurations.nix-shitfucker.config.services.gitea-mirror.port;
        # }
        {
          name = "gitea-mirror";
          port = 4321;
        }
        {
          name = "nc";
          proxyPassHost = "http://${network.hosts.nix-shitfucker.fqdn}";
          port = 80; # TODO: Put into variable to share with nextcloud setup in nsf, move to another port
          extraConfig = ''
            client_max_body_size 512M;
            proxy_request_buffering off;
          ''; # TODO: Move into variable to share with nextcloud setup in nsf so that they don't drift
        }
        {
          name = "wealthfolio";
          port = 8088; # TODO: Put into variable
        }
      ];
    };
  };
}
