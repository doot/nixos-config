{
  description = "fuck you, that's who";

  nixConfig = {
    extra-substituters = [
      "https://cachix.cachix.org"
      "https://devenv.cachix.org"
      "https://nix-community.cachix.org"
      "https://wezterm.cachix.org"
      "https://hermes-agent.cachix.org/"
    ];
    extra-trusted-public-keys = [
      "cachix.cachix.org-1:eWNHQldwUO7G2VkjpnjDbWwy4KQ/HNxht7H4SSoMckM="
      "devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9TZLr6cv/Hm9XgU50cw="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "wezterm.cachix.org-1:kAbhjYUC9qvblTE+s7S+kl5XM1zVa4skO+E/1IDWdH0="
      "hermes-agent.cachix.org-1:jN3pjR50Mxi4SESKC/FIMNM6/LCosvPk2VUwzVvebzU="
    ];
  };

  inputs = {
    nixpkgs.url = "https://channels.nixos.org/nixos-26.11/nixexprs.tar.zst";
    nixpkgs-unstable.url = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.zst";
    nixpkgs-unstable-small.url = "https://channels.nixos.org/nixos-unstable-small/nixexprs.tar.zst";

    # Keep upstream's dependency pins for ABI compatibility and cache hits.
    devenv.url = "github:cachix/devenv";

    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
    };
    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        pyproject-nix.follows = "pyproject-nix";
        uv2nix.follows = "uv2nix";
      };
    };

    arion = {
      url = "github:hercules-ci/arion";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    priv = {
      # TODO: For some reason the relative path stopped working only in the nix-flake-update github action
      # It works fine locally on nix 2.24.12, maybe nix-flake-update was updated to a newer version?
      # I am not sure why this broke, but for now setting the url to the github repo + directory with the sub flake seems to work :/
      # url = "path:./priv";
      url = "github:doot/nixos-config?dir=priv";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    wezterm = {
      url = "github:wezterm/wezterm?dir=nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    neovim-nightly-overlay = {
      url = "github:nix-community/neovim-nightly-overlay";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # TODO: Upstream breaks nix build, using docker image for now
    # gitea-mirror = {
    #   url = "github:RayLabsHQ/gitea-mirror";
    #   inputs.nixpkgs.follows = "nixpkgs-unstable";
    # };

    hermes-agent.url = "github:NousResearch/hermes-agent";

    hermes-holographic = {
      url = "github:itpartypattaya/hermes-plugin-holographic";
      flake = false;
    };

    hermes-labs-plugins = {
      url = "github:NousResearch/hermes-labs-plugins";
      flake = false;
    };
  };

  outputs = {
    self,
    nixpkgs,
    nixpkgs-unstable,
    nixpkgs-unstable-small,
    arion,
    priv,
    home-manager,
    wezterm,
    # deadnix: skip
    neovim-nightly-overlay,
    # gitea-mirror,
    hermes-agent,
    ...
  } @ inputs: let
    inherit (self) outputs;
    toolsConfig = inputs.devenv.lib.mkConfig {
      inherit inputs;
      pkgs = nixpkgs-unstable.legacyPackages.x86_64-linux;
      modules = [
        ./scripts/devenv.nix
        {languages.python.enable = true;}
      ];
    };
    host_nmd = "nix-media-docker";
    host_nsf = "nix-shitfucker";
    host_slop = "nix-slopfucker";
    systemPackage = config: name:
      nixpkgs.lib.findSingle (pkg: pkg.pname or null == name)
      (throw "Missing system package: ${name}")
      (throw "Multiple system packages named ${name}")
      config.environment.systemPackages;
    inherit (import ./common/network.nix) domain;
    unstableOverlay = {
      nixpkgs.overlays = [
        (_: prev: {
          unstable = import nixpkgs-unstable {
            inherit (prev.stdenv.hostPlatform) system;
            inherit (prev) config;
          };
          unstable-small = import nixpkgs-unstable-small {
            inherit (prev.stdenv.hostPlatform) system;
            inherit (prev) config;
          };
        })
      ];
    };
    mkHost = {
      hostname,
      shortname,
      hostNixpkgs,
      extraModules ? [],
    }: let
      fqdn = "${shortname}.${domain}";
    in
      hostNixpkgs.lib.nixosSystem {
        specialArgs = {
          inherit inputs outputs hostname fqdn domain;
        };
        modules =
          [
            ./systems/${hostname}
            ./modules
            ./common
            ./common/users
            unstableOverlay
            # gitea-mirror.nixosModules.default
            {nix.registry.nixpkgs.flake = hostNixpkgs;}
          ]
          ++ extraModules;
      };
  in {
    nix.nixPath = ["nixpkgs=${inputs.nixpkgs}"]; # Setting this may help nixd resolve
    # Set the formatter for `nix fmt`
    formatter.x86_64-linux = nixpkgs.legacyPackages.x86_64-linux.alejandra;

    checks.x86_64-linux = {
      homelab-tools = toolsConfig.outputs.homelab-tools-tests;
      jellyfin-source = self.nixosConfigurations.${host_nmd}.config.services.jellyfin.package.src;
      nixos-changelog = import ./tests/nixos-changelog.nix {
        inherit inputs;
        host = self.nixosConfigurations.${host_nmd};
      };
      neovim-nmd = self.nixosConfigurations.${host_nmd}.config.programs.neovim.finalPackage;
      neovim-role = import ./tests/neovim-role.nix {host = self.nixosConfigurations.${host_slop};};
      neovim-treesitter = import ./tests/neovim-treesitter.nix {host = self.nixosConfigurations.${host_slop};};
      tempo = import ./tests/tempo.nix {host = self.nixosConfigurations.${host_nmd};};
      hermes-webapp = import ./tests/hermes-webapp.nix {inherit inputs;};
      alloy-logs = import ./tests/alloy-logs.nix {host = self.nixosConfigurations.${host_nmd};};
      otel-collector = self.nixosConfigurations.${host_nmd}.config.system.build.opentelemetryCollectorConfig;
      hermes-state-init = import ./tests/hermes-state-init.nix {inherit inputs;};
      hermes-catalog = import ./tests/hermes-catalog.nix {inherit inputs;};
      hermes-otlp = import ./tests/hermes-otlp.nix {
        inherit hermes-agent;
        host = self.nixosConfigurations.${host_slop};
      };
      hermes-lcm = import ./tests/hermes-lcm.nix {host = self.nixosConfigurations.${host_slop};};
      hermes-skill-snapshot = import ./tests/hermes-skill-snapshot.nix {inherit inputs;};
      hermes-firewall = (import ./tests/hermes-firewall.nix {inherit inputs;}).check;
      karakeep-mcp = import ./tests/karakeep-mcp.nix {host = self.nixosConfigurations.${host_slop};};
      mcp-nixos = systemPackage self.nixosConfigurations.${host_slop}.config.containers.hermes.config "mcp-nixos";
      waypaper = systemPackage self.nixosConfigurations.${host_nsf}.config "waypaper";
    };

    nixosConfigurations = {
      ${host_nmd} = mkHost {
        hostname = host_nmd;
        shortname = "nmd";
        hostNixpkgs = nixpkgs;
        extraModules = [
          ./common/monitoring
          arion.nixosModules.arion
          # Private overlay bundle for this host: sops bootstrap + borg key +
          # nmd's own services. Excludes the agent credentials, which slop alone
          # is a sops recipient of.
          priv.nixosModules.nmdPriv
          {environment.systemPackages = [toolsConfig.outputs.jellyfin-people-images];}
        ];
      };

      ${host_nsf} = mkHost {
        hostname = host_nsf;
        shortname = "nsf";
        hostNixpkgs = nixpkgs-unstable;
        extraModules = [
          ./common/sunshine
          ./systems/nix-shitfucker/proxmox.nix
          priv.nixosModules.nsfPriv
          home-manager.nixosModules.home-manager
          {
            home-manager = {
              useGlobalPkgs = true;
              useUserPackages = true;
              users.doot = import ./common/home/desktop.nix;
              extraSpecialArgs = {inherit inputs wezterm;};
            };
          }
        ];
      };

      ${host_slop} = mkHost {
        hostname = host_slop;
        shortname = "nhm";
        hostNixpkgs = nixpkgs-unstable;
        extraModules = [
          ./systems/nix-slopfucker/proxmox.nix
          hermes-agent.nixosModules.default
          # Private overlay bundle for this host: sops bootstrap + the agent's
          # credentials. Overridden at deploy (--override-input priv <url>);
          # without this import the override has nothing to consume and
          # /run/secrets stays empty.
          priv.nixosModules.slopPriv
        ];
      };
    };

    packages.x86_64-linux = {
      nsf-proxmox = self.nixosConfigurations.nix-shitfucker.config.system.build.images.proxmox;
      slop-proxmox = self.nixosConfigurations.nix-slopfucker.config.system.build.images.proxmox;
    };
  };
}
