{
  lib,
  pkgs,
  config,
  ...
}: {
  imports = [
    ./hardware-configuration.nix # Include the results of the hardware scan.
    ./ollama.nix
  ];

  environment.systemPackages = with pkgs; [
    distrobox
    kitty
    podman-compose
    python3
    awww
    # The source packaged as 2.8 still reports 2.7 (NixOS/nixpkgs#607469).
    (waypaper.overrideAttrs (old:
      lib.optionalAttrs (old.version == "2.8") {
        inherit (waypaper) src;
        version = "2.7";
      }))
    wl-clipboard
    wofi
    unstable-small.immich-cli

    # are these necessary?
    meson
    wayland-protocols
    wayland-utils
    wlroots
    xdg-desktop-portal-gtk
    xdg-desktop-portal-hyprland

    # notification daemon
    dunst
    libnotify

    # try out
    foot
    ghostty
  ];

  boot.kernelPackages = pkgs.linuxPackages_latest;

  system.stateVersion = "23.11";

  services = {
    qemuGuest.enable = true;

    emacs = {
      enable = true;
      package = pkgs.emacs;
    };

    getty.autologinUser = lib.mkDefault "doot";

    immich = let
      network = import ../../common/network.nix;
    in {
      enable = true;
      package = pkgs.unstable-small.immich;
      host = network.ips.nix-shitfucker;
      openFirewall = true;
      mediaLocation = "/mnt/pictures-nfs/immich/";
      accelerationDevices = null; # `null` gives access to all devices.
    };

    displayManager = {
      enable = true;
      defaultSession = "hyprland";
      sddm = {
        enable = true;
        wayland.enable = true;
        settings.Users.HideUsers = "docker-media";
      };
    };

    xserver = {
      enable = true;
      # dummy screen
      monitorSection = ''
        VendorName     "Unknown"
        HorizSync   30-85
        VertRefresh 48-120

        ModelName      "Unknown"
        Option         "DPMS"
      '';
    };

    nextcloud = {
      # TODO: Create a nextcloud module and set up as a nixos container
      # TODO: Migrate from sqlite to postgres
      # TODO: Move to another port, instead of default of 80
      enable = true;
      hostName = "nc.nmd.jhauschildt.com";
      # database.createLocally = true;
      package = pkgs.unstable-small.nextcloud35;
      phpPackage = pkgs.unstable-small.pkgs.php84;
      config = {
        # dbtype = "pgsql";
        dbtype = "sqlite";
      };
    };
  };

  users = {
    users = {
      root.password = "nixos"; # Initial password, must be changed after first login
      immich.extraGroups = ["video" "render"]; # Extra immich settings (move into module later)
    };
  };

  programs = {
    hyprland = {
      enable = true;
      xwayland.enable = true;
    };

    # niri.enable = true;
    # Need to get working niri config before we can switch. Default keybindings don't work with RDP and I don't have them memorized.

    # waybar.enable = true;

    thunar.enable = true;

    firefox = {
      enable = true;
    };

    dux-shell = {
      enable = true;
      package = pkgs.unstable-small.dux-shell;
      systemd.enable = true;
    };
  };

  virtualisation = {
    containers.enable = true;

    podman = {
      enable = true;
      dockerCompat = true;

      # Required for containers under podman-compose to be able to talk to each other.
      defaultNetwork.settings.dns_enabled = true;

      autoPrune = {
        enable = true;
        dates = "daily";
        flags = ["--all" "--build"];
      };
    };
  };

  networking = {
    firewall.allowedTCPPorts = [
      config.services.forgejo.settings.server.HTTP_PORT
      80 # nextcloud
    ];
  };

  # Pre-create the immich dump staging dir: the borg job (root) writes here in
  # its preHook, and systemd requires every ReadWritePaths entry to exist before
  # the unit starts.
  systemd.tmpfiles.rules = ["d /var/backup/immich 0700 root root -"];

  roles = {
    # Enable forgejo service
    forgejo.enable = true;

    # Offsite backup of the irreplaceable state on this host. Distinct repo from nmd's
    # (borg does not support multiple machines sharing one repo).
    borg = {
      enable = true;
      jobName = "borg-nsf";
      verifyAt = "Sun *-*-01..07 08:00";
      repo = "ssh://proxmox-borg@192.168.1.60:2222/volume1/proxmox-nfs/borg-nsf";
      paths = [
        "/var/lib/forgejo" # git repos, LFS, and the forgejo sqlite DB
        "/var/lib/nextcloud" # nextcloud data + sqlite DB
        "/var/backup/immich" # immich Postgres dump written by preHook below
      ];
      # ProtectSystem=strict makes the FS read-only, so the preHook's dump dir
      # must be whitelisted. systemd also requires the path to already exist, and
      # the borg module only tmpfiles-creates its own cache/config — hence the
      # tmpfiles rule below.
      readWritePaths = ["/var/backup/immich"];
      # Immich uses Postgres, so a live file copy would be inconsistent — dump it instead.
      # forgejo/nextcloud are sqlite and backed up at the file level (same approach as nmd's
      # other sqlite services); point-in-time, with the usual live-sqlite caveat.
      preHook = ''
        install -d -m 0700 /var/backup/immich
        ${pkgs.util-linux}/bin/runuser -u ${config.services.postgresql.superUser} -- \
          ${config.services.postgresql.package}/bin/pg_dump ${config.services.immich.database.name} \
          > /var/backup/immich/immich.sql
      '';
    };
  };
}
