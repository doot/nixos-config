{
  lib,
  pkgs,
  inputs,
  config,
  ...
}: let
  # Single source of truth for the hermes uid/gid. The host hermes user is
  # pinned to these, and the container's hermes user mirrors the SAME bindings
  # (threaded in via specialArgs), so both independent NixOS systems agree on
  # the numeric owner of the shared state. See the host users block below for
  # why pinning is necessary (privateUsers = "no" + activation-time uid
  # allocation makes the value unreadable across the boundary otherwise).
  # Value adopted from this host's existing allocation; the number is incidental.
  hermesUid = 994;
  hermesGid = 992;

  # nmd's fqdn — fronts the agent's observability endpoints (Grafana/Prom/Loki).
  nmdFqdn = (import ../../common/network.nix).hosts.nix-media-docker.fqdn;
  karakeepUrl = "https://karakeep.${nmdFqdn}";
  karakeepConfigHome = "/var/lib/hermes-secrets";
  karakeepConfig = "${karakeepConfigHome}/karakeep/config.json";
  hasKarakeepConfig = builtins.hasAttr karakeepConfig config.containers.hermes.bindMounts;

  # ── The agent's git identity ───────────────────────────────────────────────
  # Path INSIDE the container where the private SSH key is mounted
  agentKeyPath = "/var/lib/hermes-secrets/id_hermes";

  # Email used to sign git commits
  agentEmail = "slop@jhauschildt.com";

  # Public half of the sops-encrypted SSH signing key, for local verification only.
  # Kept here because the private half is unreadable at eval time.
  agentSigningKeyPub = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC0ybf62lh60glDS8hMnqtkknBZFUPFVqOWZrfgATZWZ";

  # Allow verifying specific SSH signatures locally
  allowedSigners = pkgs.writeText "hermes-allowed-signers" ''
    ${agentEmail} namespaces="git" ${agentSigningKeyPub}
    jhauschildt@linkedin.com namespaces="git" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID2faMGyx7bfdnVYtXrqEJicP/q0HV441nPR9hIz8cJ7 jeremy@jhauschildt.com
  '';

  forgejoSshHost = (import ../../common/network.nix).hosts.nix-shitfucker.fqdn;

  # nmd is whole-host: the agent uses several of its services (Forgejo, ntfy, …).
  allowedInternalHosts = [(import ../../common/network.nix).ips.nix-media-docker];

  # Port-scoped ACCEPTs: {host, ports} grants only those TCP ports on that host.
  # nsf hosts the private Forgejo repo the agent pushes to — SSH only.
  allowedInternalServices = [
    {
      host = (import ../../common/network.nix).ips.nix-shitfucker;
      ports = [22];
    }
  ];

  # Private IPv4 ranges are blocked after the explicit grants; unprovisioned
  # container IPv6 is blocked without changing other host interfaces.
  lanDenyCidrs = [
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "169.254.0.0/16" # link-local / cloud metadata
    "100.64.0.0/10" # CGNAT
  ];

  firewallTable = import ./hermes-firewall.nix {
    inherit lib vethHost hostAddress allowedInternalHosts allowedInternalServices lanDenyCidrs;
  };

  # Host↔container point-to-point veth (a /30 link, never forwarded → not LAN).
  # Both addresses are consumed by containers.hermes below (nixos-containers
  # configures the veth pair and the container's default route from them).
  hostAddress = "10.100.0.1";
  localAddress = "10.100.0.2";
  externalInterface = "ens18";
  vethHost = "ve-hermes";
  webappPort = toString config.containers.hermes.config.services.hermes-agent.settings.webapp.port;

  # Forwarded into the container so the TUI can identify the terminal and enable
  # modified-key reporting (Shift+Enter). Every hop must cooperate: the client
  # sends them via SendEnv, sshd accepts them (services.openssh in
  # common/default.nix), and machinectl forwards only TERM without this list.
  terminalIdentityEnv = [
    "TERM"
    "TERM_PROGRAM"
    "TERM_PROGRAM_VERSION"
    "COLORTERM"
    "WEZTERM_REMOTE_PANE"
  ];

  # Interactive TUI for regular users: drops into the container as the hermes
  # user with a real PTY, so they drive the SAME agent the gateway runs — one
  # config, one state dir, one boundary. No separate native CLI path to bypass.
  # `hermes@hermes` = user `hermes` @ machine `hermes`. (machinectl shell does
  # not propagate the child's exit code — fine for an interactive TUI.)
  hermesTui = pkgs.writeShellScriptBin "hermes" ''
    set -euo pipefail
    if [ "$(${pkgs.systemd}/bin/machinectl show hermes -p State --value 2>/dev/null)" != "running" ]; then
      echo "hermes container is not running. Start it with: sudo machinectl start hermes" >&2
      exit 1
    fi

    # Resolve values here rather than passing bare `--setenv=NAME`, which
    # inherits from this environment and would forward unset vars as empty.
    setenv=()
    for var in ${lib.concatStringsSep " " terminalIdentityEnv}; do
      if [ -n "''${!var-}" ]; then
        setenv+=("--setenv=$var=''${!var}")
      fi
    done

    exec ${pkgs.systemd}/bin/machinectl shell "''${setenv[@]}" hermes@hermes \
      /run/current-system/sw/bin/hermes "$@"
  '';
in {
  # Neovim role pulls in npm, which we do not want anywhere on this host.
  roles.neovim.extraTools = lib.mkForce false;

  # Host-side hermes user/group: owns the bind-mounted state on disk and lets
  # regular users in the hermes group share the workspace.
  #
  # The uid/gid are pinned here and the container mirrors these SAME values by
  # reference (see hermesUid/hermesGid below), so host and container agree on
  # the numeric owner. This is required because privateUsers = "no" shares the
  # uid namespace 1:1, yet host and container are independent NixOS systems that
  # would otherwise each auto-allocate a DIFFERENT hermes uid (they drifted to
  # 994 vs 999 — and 999 collides with the host's dhcpcd). Auto-allocated system
  # uids are assigned at activation, so they are null at eval time and cannot be
  # read across the container boundary; pinning is the only way both sides can
  # share one value. This host's hermes already owns its state at 994:992, so we
  # adopt those — the specific number is incidental; what matters is one
  # definition, referenced, not duplicated.
  #
  # createHome + homeMode 2770 are REQUIRED: on a fresh deploy /var/lib/hermes
  # may not exist host-side, and systemd-nspawn would auto-create the bind
  # source as root:root → the agent (hermes) couldn't write its state. createHome
  # makes activation create it owned hermes:hermes BEFORE the container binds it.
  # homeMode 2770 (setgid + group-rwx) is essential: the default 0700 would lock
  # the hermes group out, so users like doot could not access the shared state.
  users = {
    groups = {
      hermes.gid = hermesGid;
      hermes-webapp-tunnel = {};
    };
    users = {
      hermes = {
        isSystemUser = true;
        uid = hermesUid;
        group = "hermes";
        home = "/var/lib/hermes";
        createHome = true;
        homeMode = "2770";
      };
      doot.extraGroups = ["hermes"];
      hermes-webapp-tunnel = {
        isSystemUser = true;
        group = "hermes-webapp-tunnel";
        hashedPassword = "*";
      };
    };
  };

  # Forwarding needs no session channel; reject shells, commands, and SFTP.
  services.openssh.extraConfig = ''
    Match User hermes-webapp-tunnel
      AuthenticationMethods publickey
      AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      AllowTcpForwarding local
      AllowStreamLocalForwarding no
      PermitOpen ${localAddress}:${webappPort}
      PermitListen none
      GatewayPorts no
      AllowAgentForwarding no
      X11Forwarding no
      PermitTTY no
      PermitUserRC no
      PermitTunnel no
      MaxSessions 0
      ForceCommand ${pkgs.coreutils}/bin/false
    Match all
  '';

  # ── The agent runs ONLY inside this declarative container ─────────────────
  # The ~5 GB hermes uv2nix closure is excluded from the Proxmox IMAGE build in
  # proxmox.nix (boot.enableContainers = false there), which keeps the 1 GB
  # cptofs builder from OOMing. The live VM builds it fine (4 G RAM); the agent
  # arrives on first post-boot autoUpgrade. `nix flake check` only evaluates.
  containers.hermes = {
    autoStart = true;

    # Ephemeral root: the container boots from an empty root filesystem each
    # start, so its /var/lib/nixos uid-map is regenerated from THIS config every
    # time. Without this, the map persists the uid the container first
    # auto-allocated (999) and NixOS honours that existing entry over the
    # declared uid = 994 below — so the pin never takes effect and the agent
    # can't read its host-owned state. Ephemeral makes the declarative uid
    # authoritative on every boot. The agent's real state is the bind-mounted
    # /var/lib/hermes (below), which is unaffected; nothing the container writes
    # to its own root needs to survive a restart — a containment plus.
    ephemeral = true;

    # One shared namespace for gateway + TUI. Egress policy is enforced
    # host-side (below), where the agent cannot reach or rewrite it.
    privateNetwork = true;
    inherit hostAddress localAddress;

    # Shared uid namespace (privateUsers = "no", the default): container uids
    # equal host uids. This is REQUIRED for `machinectl shell` to allocate a PTY
    # into the container — a private user namespace ("pick") makes machined fail
    # with "Failed to get shell PTY: Access denied", breaking the interactive
    # TUI below. With shared uids, the host and container hermes are pinned to
    # the same uid/gid (below), so bind-mounted state ownership is coherent
    # without any id-mapping.
    #
    # Containment note: a container escape therefore lands as host uid `hermes`
    # (not an unmapped high uid). The systemd-nspawn boundary still provides a
    # separate network/mount/pid namespace, capability drop, and the host-side
    # egress isolation below — the agent is unprivileged on the host either way.

    # Thread the flake inputs + the shared hermes uid/gid into the container's
    # nested evaluation. The uid/gid mirror the host's hermes user (defined
    # once, above) so the container's hermes resolves to the SAME numeric owner
    # as the bind-mounted state on the host. (Containers don't inherit host
    # specialArgs, so these must be passed explicitly.)
    specialArgs = {inherit inputs hermesUid hermesGid;};

    # Shared state + the secret, bound from the host. Shared uids make ownership
    # map 1:1, so plain bindMounts suffice (no id-mapping needed). The state dir
    # is read-WRITE (the agent persists sessions/skills/config there); the secret
    # is read-only. NB: bindMounts default isReadOnly = true, so the state mount
    # must set it false explicitly.
    bindMounts = {
      "/var/lib/hermes" = {
        hostPath = "/var/lib/hermes";
        isReadOnly = false;
      };
      "/var/lib/hermes-secrets/agent.env" = {
        hostPath = config.sops.templates."hermes-agent.env".path; # /run/...
        isReadOnly = true;
      };
      # Read-only: the agent uses the key, it does not manage it.
      ${agentKeyPath} = {
        hostPath = config.sops.secrets.hermes-ssh-key.path; # /run/...
        isReadOnly = true;
      };
    };

    config = {
      config,
      lib,
      pkgs,
      inputs,
      hermesUid,
      hermesGid,
      ...
    }: let
      hermesCfg = config.services.hermes-agent;
      copilotSrc = "${inputs.hermes-labs-plugins}/github-copilot";
      copilotEtc = "hermes/plugins/github-copilot";
      # MCP 1.30 adds issuer to the stored client (NixOS/nixpkgs#609134).
      mcpNixos = pkgs.mcp-nixos.override {
        python3Packages = pkgs.python3Packages.overrideScope (final: prev: {
          fastmcp = prev.fastmcp.overridePythonAttrs (old: {
            patches =
              (old.patches or [])
              ++ lib.optional (old.version == "3.4.7" && final.mcp.version == "1.30.0") ./fastmcp-issuer.patch
              # Drop once FastMCP's session tests no longer race ping replies against disconnect.
              ++ lib.optional (builtins.elem old.version ["3.4.7" "3.4.18"]) ./fastmcp-ping.patch;
          });
        });
      };
      # The CLI is self-contained; Hermes does not need Karakeep's web server and workers.
      karakeepCli = pkgs.runCommand "karakeep-cli-${pkgs.karakeep.version}" {nativeBuildInputs = [pkgs.makeWrapper];} ''
        install -Dm444 ${pkgs.karakeep}/lib/karakeep/apps/cli/dist/index.mjs "$out/lib/karakeep.mjs"
        makeWrapper ${lib.getExe pkgs.nodejs-slim} "$out/bin/karakeep" \
          --set XDG_CONFIG_HOME ${karakeepConfigHome} \
          --unset KARAKEEP_API_KEY \
          --set KARAKEEP_SERVER_ADDR ${karakeepUrl} \
          --add-flags "$out/lib/karakeep.mjs"
        mkdir -p "$out/share/hermes/skills/karakeep"
        "$out/bin/karakeep" skill > "$out/share/hermes/skills/karakeep/SKILL.md"
      '';
      karakeepMcp = pkgs.callPackage ./karakeep-mcp.nix {};
      # Only the MCP subprocess needs the CLI's mounted key in its environment.
      startKarakeepMcp = pkgs.writeShellScript "karakeep-mcp" ''
        set -eu
        unset KARAKEEP_CUSTOM_HEADERS
        KARAKEEP_API_KEY=$(${lib.getExe pkgs.jq} -er '.apiKey | strings | select(length > 0)' ${karakeepConfig})
        export KARAKEEP_API_KEY
        export KARAKEEP_API_ADDR=${karakeepUrl}
        exec ${lib.getExe pkgs.nodejs-slim} ${karakeepMcp}/index.js
      '';
    in {
      imports = [
        inputs.hermes-agent.nixosModules.default
        ./hermes-state-init.nix
        inputs.priv.nixosModules.hermesPriv

        # The container intentionally does not inherit anything from the host,
        # so explicitly include some very basic imports.
        ../../modules/shell-defaults
      ];

      # The neovim config pulls in undesired dependencies.
      roles.shellDefaults.editor = "vim";

      # Pin the container's hermes user/group to the SAME ids as the host's
      # (threaded in via specialArgs above). The hermes-agent module declares
      # this user with isSystemUser and no uid, so it would otherwise auto-
      # allocate a different number than the host — leaving the bind-mounted
      # state (owned by the host's hermes) unreadable to the agent. mkForce
      # because the module already defines the user/group.
      users.users.hermes.uid = lib.mkForce hermesUid;
      users.groups.hermes.gid = lib.mkForce hermesGid;

      # No nix daemon → no `nix build`/`nix-shell`/`nix run` self-install.
      # No python/pip/uv on PATH either. This is the package-install lockdown.
      nix.enable = false;

      networking = {
        # DNS goes to the host's systemd-resolved stub on the veth (hostAddress),
        # which resolves on the container's behalf. The container needs ZERO
        # direct LAN access for DNS — it only ever talks to the host, which then
        # queries upstream. The LAN resolvers stay blocked by the deny rules.
        useHostResolvConf = false;
        nameservers = [hostAddress];
        # Leaf system: it does not manage the host firewall.
        firewall.enable = lib.mkForce false;
      };
      environment.systemPackages = with pkgs; [
        github-cli
        forgejo-cli
        alejandra
        bat
        delta
        inputs.devenv.packages.${pkgs.stdenv.hostPlatform.system}.devenv # This is probably a dumb idea...
        eza
        fd
        file
        htop
        jq
        ncdu
        nix-tree # TUI to browse nix dependency graph/sizes
        nix-sweep # CLI to analyse nix store usage
        nvd
        ripgrep
        tmux
        vim
        yq
        git-who # `git who` command to show blame for file trees
        cachix
        tree
        btop
        dig
        iperf3
        mcpNixos
        shellcheck
        lua-language-server
        basedpyright
        pyright
        nixd
      ];

      programs = {
        git = {
          enable = true;
          config = {
            user = {
              name = "hermes-agent";
              email = agentEmail;
              signingKey = agentKeyPath;
            };

            gpg = {
              # ssh format: the same key already authenticates the Forgejo push,
              # and no gpg keyring exists in the container.
              format = "ssh";
              ssh.allowedSignersFile = toString allowedSigners;
            };

            commit = {
              gpgSign = true;
              verbose = true;
            };
            tag.gpgSign = true;

            credential = {
              "https://github.com".helper = ["" "!gh auth git-credential"];
              "https://gist.github.com".helper = ["" "!gh auth git-credential"];
            };
            github.user = "doot";

            log = {
              decorate = "full";
              tool = "nvimdiff3";
              log = true;
              conflictStyle = "zdiff3";
            };
            diff = {
              tool = "vimdiff";
              renames = "copies";
              mnemonicPrefix = true;
              algorithm = "histogram";
            };
            branch = {
              autoSetupRebase = "always";
              sort = "-committerdate";
            };
            rebase.autoStash = true;
            push.default = "simple";
            pull.rebase = true;
            safe.directory = "/var/lib/hermes/workspace/nixos-config";
          };
        };

        ssh.extraConfig = ''
          Host ${forgejoSshHost}
            Hostname nsf.jhauschildt.com
            User forgejo
            IdentityFile ${agentKeyPath}
            IdentitiesOnly yes
            AddKeysToAgent yes
        '';
      };

      # ── THE Hermes config — single source of truth, defined once, here ────
      services.hermes-agent = {
        enable = true;
        # The launcher wraps a uv2nix wheel. Remove the override when stock Hermes passes the OTLP check.
        package = inputs.hermes-agent.packages.${pkgs.stdenv.hostPlatform.system}.minimal.override ({uv2nix, ...}: let
          patchHermesWheel = _: prev:
            lib.optionalAttrs (prev ? hermes-agent) {
              hermes-agent = prev.hermes-agent.overrideAttrs (old: {
                patches = (old.patches or []) ++ [./hermes-otlp.patch];
                patchFlags = (old.patchFlags or ["-p1"]) ++ ["--fuzz=0"];
              });
            };
        in {
          uv2nix = lib.recursiveUpdate uv2nix {
            lib.workspace.loadWorkspace = args: let
              workspace = uv2nix.lib.workspace.loadWorkspace args;
            in
              workspace // {mkPyprojectOverlay = opts: lib.composeExtensions (workspace.mkPyprojectOverlay opts) patchHermesWheel;};
          };
        });
        extraDependencyGroups = ["matrix" "matrix-e2ee" "otlp"];

        # CLI on the container PATH + HERMES_HOME exported, so the machinectl
        # TUI wrapper and the gateway share one state dir.
        addToSystemPackages = true;

        # Rendering `settings` into configFile makes Nix the sole owner of
        # config.yaml: the module installs it verbatim instead of deep-merging,
        # so a key deleted here disappears on rebuild. The merge path is
        # additive-only and strands removed keys (and any runtime TUI writes)
        # on disk forever. Costs the module's implicit terminal.cwd default,
        # which is why it is set explicitly below.
        configFile =
          pkgs.writeText "hermes-config.yaml"
          (builtins.toJSON config.services.hermes-agent.settings);

        settings = {
          # Hand-bumped: managed installs refuse the config writes that would
          # otherwise advance this on update.
          _config_version = 61;

          stt.enabled = false;
          wake_word.enabled = false;
          voice = {
            # The engine selector has no off mode; auto can pick a paid live provider.
            voice_chat_mode = "chained";
            auto_tts = false;
            client_direct = false;
            streaming_stt = "off";
          };

          model = {
            provider = "copilot";
            default = "gpt-6.3-astra";
          };
          context = {
            engine = "lcm";
          };
          lcm.context_threshold = 0.70;
          toolsets = ["kanban"];
          # mcpServers lacks options for trust, resources and prompts.
          mcp_servers.grafana = {
            trust = "untrusted";
            tools = {
              resources = false;
              prompts = false;
            };
          };
          plugins = {
            enabled = [
              "github-copilot"
              "hermes-lcm"
              "security-guidance"
              "dashboard_auth/basic"
            ];
            disabled = [
              "dashboard_auth/nous"
              "dashboard_auth/self_hosted"
              "dashboard_auth/session_token"
              "dashboard_auth/drain"
            ];
            auto_apply = false;
            auto_update_check_hours = 0;
            hermes-memory-store.embeddings = "off";
          };
          memory = {
            memory_enabled = true;
            user_profile_enabled = true;
            provider = "holographic";
            user_char_limit = 2750;
          };
          desktop.font_family = "Fira Code";
          display = {
            skin = "slate";
            compact = true;
            prompt_suggestions = false;
            show_cost = true;
            timestamps = true;
            interface = "tui";
            vim_mode = true;
            show_reasoning = true;
            reasoning_full = true;
            sections.thinking = "expanded";
            memory_notifications = "verbose";
          };
          privacy.redact_pii = true;
          security.allow_lazy_installs = false;
          monitoring = {
            # Managed Hermes cannot persist a generated ID across restarts.
            install_id = "8c10aa3f-93ed-49df-b2b2-a6360267c9cc";
            gateway_health_export = {
              enabled = true;
              diagnostic_events_enabled = true;
              warning_error_events_enabled = true;
            };
            export.otlp = {
              enabled = true;
              # Hermes uses this URL verbatim for spans and derives the other two paths.
              endpoint = "https://otlp.${nmdFqdn}/v1/traces";
            };
          };
          telemetry.shared_metrics = {
            enabled = false;
            send = false;
            # Hermes asks again unless the opt-out matches the current offer version.
            offer_version = 2;
          };
          webapp = {
            enabled = true;
            host = "0.0.0.0";
            port = 9120;
            public_url = "https://hermes.${nmdFqdn}";
          };
          dashboard = {
            theme = "ember";
            # SSH opens the upstream connection from the host's veth address.
            trusted_proxies = [hostAddress];
            basic_auth.username = "admin";
            session_token_auth.enabled = false;
          };
          approvals = {
            timeout = 24 * 60 * 60;
            tools = {
              "manage_catalog(action=install)" = "deny";
              "manage_connections(action=install)" = "deny";
            };
          };
          agent = {
            audio_input_mode = "text";
            clarify_timeout = 0;
            disabled_toolsets = ["tts"];
            environment_hint = ''
              You are running inside a locked-down NixOS container: no nix daemon, no package managers, and network access restricted to the internet only (no local network).
              Prefer MCP tools over equivalent CLI commands in skills. Use Karakeep only to search and read bookmarks.
            '';
            reasoning_effort = "xhigh";
          };
          skills.external_dirs = ["${karakeepCli}/share/hermes/skills"];
          terminal = {
            cwd = "/var/lib/hermes/workspace";
            font_family = "FiraCode Nerd Font";
          };
        };

        mcpServers = {
          karakeep = lib.mkIf hasKarakeepConfig {
            command = toString startKarakeepMcp;
            tools.include = ["search-bookmarks" "get-bookmark" "get-bookmark-content"];
            sampling.enabled = false;
          };
          grafana = {
            command = lib.getExe pkgs.mcp-grafana;
            args = [
              "--transport=stdio"
              "--enabled-tools=search,datasource,dashboard,prometheus,loki,alerting"
              "--disable-write"
              "--usage-stats=disabled"
            ];
            env = {
              inherit (hermesCfg.environment) GRAFANA_URL;
              GRAFANA_SERVICE_ACCOUNT_TOKEN = "\${GRAFANA_TOKEN}";
            };
            tools.include = [
              "search_dashboards"
              "get_dashboard_summary"
              "list_datasources"
              "query_prometheus"
              "query_loki_logs"
              "alerting_rules_read"
            ];
            sampling.enabled = false;
          };
          nixos = {
            command = lib.getExe mcpNixos;
            args = ["--"];
          };
          # TODO: Re-enable after memory issues are sorted out. Each spawned process consumes 4-8 GB of memory, even before it does anything...
          # TODO: Once memory issues are sorted out, centralize these MCPs so that only one instance is needed and connect via http
          # devenv = {
          #   # type = "stdio";
          #   command = "devenv";
          #   args = ["--from" "github:doot/nixos-config" "mcp"];
          #   # env = {
          #   #   DEVENV_ROOT = "/var/lib/hermes/workspace/nixos-config";
          #   # };
          # };
        };

        # Non-secret env for the agent.
        environment = {
          # Points the obsidian skill at the vault clone (homelab/hermes-vault)
          # so it resolves without a hardcoded path.
          OBSIDIAN_VAULT_PATH = "/var/lib/hermes/workspace/hermes-vault";

          # ntfy comms channel. The bundled ntfy plugin auto-enables once
          # NTFY_TOPIC is set; the token (the only secret) comes from the sops
          # template. NTFY_TOPIC must match nmd's auth-access ACL
          # (systems/nix-media-docker/default.nix).
          #
          # NTFY_ALLOWED_USERS is required: the gateway is fail-closed and the
          # ntfy adapter keys inbound identity on the topic name, so without it
          # every inbound message is dropped (outbound still works).
          NTFY_SERVER_URL = "https://ntfy.${(import ../../common/network.nix).hosts.nix-media-docker.fqdn}";
          NTFY_TOPIC = "hermes-agent";
          NTFY_ALLOWED_USERS = "hermes-agent";
          NTFY_HOME_CHANNEL = "hermes-agent";

          # Observability endpoints (all on nmd, whole-host allowlisted). Grafana
          # needs GRAFANA_TOKEN (sops template); Prometheus + Loki are anon-read.
          GRAFANA_URL = "https://grafana.${nmdFqdn}";
          PROMETHEUS_URL = "https://prom.${nmdFqdn}";
          LOKI_URL = "http://${nmdFqdn}:3100";
        };

        # sops-nix–rendered env file, bind-mounted read-only from the host (see
        # bindMounts above). Decrypted to /run tmpfs (root 0400); values encrypted
        # in the priv overlay (nixos-config-priv/secrets/secrets.yaml).
        #
        # For ntfy, add NTFY_TOKEN to the "hermes-agent.env" sops template in the
        # priv overlay (via config.sops.placeholder); it must equal the tk_... in
        # nmd's NTFY_AUTH_TOKENS for user hermes.
        environmentFiles = ["/var/lib/hermes-secrets/agent.env"];

        # Cron scripts run without the login shell's PATH.
        extraPackages = [
          karakeepCli
          pkgs.curl
          pkgs.diffutils
          pkgs.gawk
          pkgs.github-cli
          pkgs.jq
        ];

        extraPythonPackages = with hermesCfg.package.python.pkgs; [
          # HRR needs NumPy built for Hermes' interpreter.
          numpy
          # LCM's fallback parser cannot read the JSON in config.yaml.
          pyyaml
        ];

        extraPlugins = [
          (pkgs.fetchFromGitHub {
            owner = "stephenschoettler";
            repo = "hermes-lcm";
            rev = "v0.20.0";
            hash = "sha256-yJ1Nn+su7YbKd+cgVOizXChzLbKHqTprSprF1p9/HYk=";
          })
        ];
      };

      # Hermes copies directory modes into its snapshots; link the files, not their directories.
      environment.etc = lib.genAttrs' (lib.filesystem.listFilesRecursive copilotSrc) (source: let
        relative = builtins.unsafeDiscardStringContext (lib.removePrefix "${copilotSrc}/" source);
      in
        lib.nameValuePair "${copilotEtc}/${relative}" {inherit source;});

      # Memory loading and migration checks require canonical plugin names.
      systemd.tmpfiles.rules = [
        "L+ ${hermesCfg.stateDir}/.hermes/plugins/github-copilot - ${hermesCfg.user} ${hermesCfg.group} - /etc/${copilotEtc}"
        "L+ ${hermesCfg.stateDir}/.hermes/plugins/holographic - ${hermesCfg.user} ${hermesCfg.group} - ${inputs.hermes-holographic}"
      ];

      # Defense-in-depth on top of the module baseline (which already sets
      # NoNewPrivileges, ProtectSystem=strict, PrivateTmp): drop all capabilities
      # and add kernel/proc protections. Egress filtering lives host-side.
      systemd.services.hermes-agent.serviceConfig = {
        # Drop all capabilities — agent runs unprivileged and NoNewPrivileges is already set.
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";

        # Kernel / host protections.
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectProc = "invisible";

        LockPersonality = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
      };

      system.stateVersion = "26.05";
    };
  };

  # Host DNS via systemd-resolved, which also serves the container. The agent
  # sends DNS to the stub on the veth host address (hostAddress); resolved
  # forwards to the host's own upstreams and returns the answer. This is host
  # INPUT — the container never forwards to / reaches a LAN resolver itself, so
  # it needs ZERO LAN access for name resolution. resolved's stub sets
  # IP_FREEBIND, so it binds hostAddress even though the veth only appears once
  # the container starts (no boot-ordering workaround needed). Upstreams are
  # learned automatically from dhcpcd. This host exists solely to run the agent
  # container, so making resolved the host resolver is intentional.
  services.resolved = {
    enable = true;
    settings.Resolve.DNSStubListenerExtra = [hostAddress];
  };

  # ── Host-side egress policy (the agent cannot reach or change this) ───────
  networking = {
    # NAT the container link out the uplink (enables ip_forward + masquerade).
    nat = {
      enable = true;
      inherit externalInterface;
      internalInterfaces = [vethHost];
    };

    nftables = {
      enable = true;
      flushRuleset = false;
      tables.hermes-confinement = firewallTable;
    };
    firewall = {
      backend = "nftables";
      # An accept in the confinement table still passes through the host firewall.
      interfaces.${vethHost} = {
        allowedTCPPorts = [53];
        allowedUDPPorts = [53];
      };
    };
  };

  assertions = [
    {
      assertion = config.networking.firewall.enable && config.networking.firewall.backend == "nftables";
      message = "Hermes confinement requires the host nftables firewall.";
    }
  ];

  # The legacy firewall can remove its guard before native rules are installed.
  system.preSwitchChecks.hermes-firewall-backend = ''
    case "''${2:-}" in
      boot|dry-activate) exit 0 ;;
    esac
    if [ -e /run/current-system/etc/systemd/system/firewall.service ]; then
      state=$(${pkgs.systemd}/bin/systemctl show --property=ActiveState --value container@hermes.service) || exit 1
      if [ "$state" != inactive ]; then
        echo "Stop container@hermes.service before switching firewall backends; alternatively use nixos-rebuild boot and reboot." >&2
        exit 1
      fi
    fi
  '';

  systemd.services.nftables = {
    before = ["container@hermes.service"];
    requiredBy = ["container@hermes.service"];
    # Stop the dependent container but retain all managed firewall/NAT tables.
    serviceConfig.ExecStop = lib.mkForce [];
  };

  environment.systemPackages = [
    # Interactive TUI for regular users via `machinectl shell` into the container.
    hermesTui
  ];

  # polkit MUST be enabled for a non-root user (in wheel) to open the shell
  # without an interactive auth prompt. The rule is scoped to the `hermes`
  # machine specifically (via action.lookup("machine")) so it does not grant
  # passwordless shell into any other machine registered with systemd-machined.
  security.polkit = {
    enable = true;
    extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.machine1.shell" &&
            action.lookup("machine") == "hermes" &&
            subject.isInGroup("wheel")) {
          return polkit.Result.YES;
        }
      });
    '';
  };
}
