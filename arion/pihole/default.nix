let
  common = import ../common.nix;
  network = import ../../common/network.nix;
in {
  project.name = "pihole";

  services = {
    pihole = {
      service = {
        image = "pihole/pihole:latest";
        restart = "unless-stopped";
        volumes = [
          "/docker-local/pihole_md/etc-pihole:/etc/pihole"
          "/docker-local/pihole_md/etc-dnsmasq.d/:/etc/dnsmasq.d"
        ];
        ports = [
          "53:53/tcp"
          "53:53/udp"
          "2000:80/tcp"
        ];
        environment = {
          TZ = common.tz;
          FTLCONF_dns_listeningMode = "all";
          # FTLCONF_dns_upstreams = "9.9.9.9;149.112.112.112;2620:fe::fe;2620:fe::9";
          FTLCONF_dns_upstreams = network.ips.gateway;
          FTLCONF_dns_dnssec = "false"; # Temporarily disabled as it causes some issues with plex and other services
        };
        capabilities.NET_ADMIN = true;
        capabilities.SYS_NICE = true;
        networks = ["piholenet"];
      };
      out.service = common.outDefaults // {shm_size = "250mb";};
    };

    nebula-sync = {
      service = {
        image = "ghcr.io/lovelaze/nebula-sync:latest";
        restart = "unless-stopped";
        environment = {
          FULL_SYNC = "true";
          RUN_GRAVITY = "false";
          # RUN_GRAVITY = "true";
          TZ = common.tz;
          CRON = "37 3-23/4 * * *";
        };
        env_file = [
          # Sets the following:
          # - PRIMARY=http://ph1.example.com|password
          # - REPLICAS=http://ph2.example.com|password,http://ph3.example.com|password
          "/home/doot/secret_test/nebula-sync/env"
        ];
        depends_on = {
          pihole.condition = "service_healthy";
        };
      };
      out.service = common.outDefaults;
    };
  };

  networks = {
    piholenet = {
      enable_ipv6 = true;
      ipam = {
        config = [
          {
            subnet = "fd18:9732:5931:3::/64";
          }
        ];
      };
    };
  };
}
