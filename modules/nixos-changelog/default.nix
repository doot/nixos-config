{
  config,
  inputs,
  lib,
  pkgs,
  fqdn,
  hostname,
  domain,
  ...
}: let
  cfg = config.roles.nixos-changelog;
  inherit (import ../../common/ntfy.nix) messageSizeLimit;
  inherit (pkgs.stdenv.hostPlatform) system;
  neovimNightly = inputs.neovim-nightly-overlay.packages.${system}.default;
  useNeovimNightly = config.roles.neovim.enable && config.programs.neovim.package == neovimNightly;

  notify = lib.getExe (pkgs.writeShellApplication {
    name = "nixos-changelog-notify";
    runtimeInputs = [pkgs.nvd pkgs.curl pkgs.python3];
    runtimeEnv = {
      CHANGELOG_HOST = hostname;
      CHANGELOG_URL = "${cfg.ntfyUrl}/${cfg.ntfyTopic}";
      CHANGELOG = "${./changelog.py}";
      MESSAGE_LIMIT = toString messageSizeLimit;
      PROFILES = "/nix/var/nix/profiles";
      REPORT_DIR = "/var/lib/nixos-upgrade-report";
    };
    text = builtins.readFile ./notify.sh;
  });

  atomScript = pkgs.writeText "generate-atom.py" ''
    import html, json, os, re, urllib.request
    from datetime import datetime, timezone

    NTFY_URL = "${cfg.ntfyUrl}"
    TOPIC = "${cfg.ntfyTopic}"
    FEED_DIR = "${cfg.atomFeed.feedDir}"
    FEED_FILE = FEED_DIR + "/feed.atom"
    FEED_URL = "https://changelog.${fqdn}/feed.atom"


    def fetch_messages():
        url = f"{NTFY_URL}/{TOPIC}/json?poll=1&since=43200m"
        with urllib.request.urlopen(url, timeout=10) as resp:
            for line in resp.read().splitlines():
                if not line.strip():
                    continue
                msg = json.loads(line)
                if msg.get("event") != "message":
                    continue
                # Files expire before messages and publishers can supply arbitrary URLs.
                attachment = msg.get("attachment") or {}
                placeholder = f"You received a file: {attachment.get('name', 'attachment.txt')}"
                if msg.get("message") == placeholder or (attachment and not msg.get("message")):
                    msg["message"] = (
                        "Changelog omitted: ntfy stored the diff as a temporary file. "
                        "Check journalctl -u nixos-upgrade.service on the host at the time of this entry."
                    )
                yield msg


    def xml_escape(text):
        text = re.sub(r"[^\t\n\r\x20-\ud7ff\ue000-\ufffd\U00010000-\U0010ffff]", "\ufffd", text)
        return html.escape(text, quote=False)


    def colorize_line(line):
        if line.startswith("[U") or line.startswith("[A"):
            color = "#22c55e"
        elif line.startswith("[R"):
            color = "#ef4444"
        elif line.startswith("[D"):
            color = "#eab308"
        elif line.startswith("[C"):
            color = "#06b6d4"
        elif line.startswith("&lt;&lt;&lt;") or line.startswith("&gt;&gt;&gt;") or line.startswith("Closure size:"):
            color = "#9ca3af"
        elif line.startswith(("Version changes:", "Added packages:", "Removed packages:", "Nightly updates:", "Same-version count changes:")):
            return f'<span style="font-weight:bold">{line}</span>'
        else:
            return line
        return f'<span style="color:{color}">{line}</span>'


    def to_rfc3339(ts):
        return datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


    def render_content(message):
        escaped = html.escape(message, quote=False)
        body = "\n".join(colorize_line(line) for line in escaped.split("\n"))
        return xml_escape(f'<pre style="font-family:monospace;font-size:13px">{body}</pre>')


    messages = sorted(fetch_messages(), key=lambda m: m.get("time", 0), reverse=True)
    updated = to_rfc3339(messages[0]["time"]) if messages else to_rfc3339(0)

    entries = "\n".join(
        f"""  <entry>
        <id>{FEED_URL}#{xml_escape(m["id"])}</id>
        <title>{xml_escape(m.get("title", "NixOS update"))}</title>
        <published>{to_rfc3339(m.get("time", 0))}</published>
        <updated>{to_rfc3339(m.get("time", 0))}</updated>
        <content type="html">{render_content(m.get("message", ""))}</content>
      </entry>"""
        for m in messages
    )

    atom = f"""<?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <id>{FEED_URL}</id>
      <title>NixOS Changelog</title>
      <author><name>NixOS Changelog</name></author>
      <updated>{updated}</updated>
      <link rel="self" href="{FEED_URL}"/>
    {entries}
    </feed>"""

    tmp = FEED_FILE + ".tmp"
    with open(tmp, "w") as f:
        f.write(atom)
    os.rename(tmp, FEED_FILE)
    print(f"Written {len(messages)} entries to {FEED_FILE}")
  '';
in {
  options.roles.nixos-changelog = {
    enable =
      lib.mkEnableOption "NixOS upgrade changelog notifications via ntfy"
      // {
        default = true;
      };
    ntfyUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://ntfy.nmd.${domain}";
      description = "URL of the ntfy server";
    };
    ntfyTopic = lib.mkOption {
      type = lib.types.str;
      default = "nixos-changelog";
      description = "ntfy topic for changelog notifications";
    };
    atomFeed = {
      enable = lib.mkEnableOption "Atom feed generation from ntfy messages (enable on one host only)";
      feedDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/nixos-changelog";
        description = "Directory to write the Atom feed file";
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    (lib.mkIf config.system.autoUpgrade.enable {
      environment.etc."nixos-changelog/nightlies.json".text = builtins.toJSON (
        {wezterm = inputs.wezterm.packages.${system}.default.version;}
        // lib.optionalAttrs useNeovimNightly {neovim = neovimNightly.version;}
      );

      systemd.services.nixos-upgrade.serviceConfig = {
        ExecStartPre = ["-${notify} start"];
        ExecStopPost = ["-${pkgs.coreutils}/bin/timeout 45s ${notify} report"];
      };
    })

    (lib.mkIf cfg.atomFeed.enable {
      systemd = {
        tmpfiles.rules = [
          "d ${cfg.atomFeed.feedDir} 0755 root root -"
        ];

        services.nixos-changelog-atom = {
          description = "Generate Atom feed from ntfy changelog messages";
          after = ["network-online.target"];
          wants = ["network-online.target"];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.python3}/bin/python3 ${atomScript}";
          };
        };

        timers.nixos-changelog-atom = {
          description = "Atom feed generation timer";
          wantedBy = ["timers.target"];
          timerConfig = {
            OnBootSec = "5min";
            OnUnitActiveSec = "15min";
          };
        };
      };

      services.nginx.virtualHosts."changelog.${fqdn}" = {
        useACMEHost = fqdn;
        forceSSL = true;
        locations."/" = {
          root = cfg.atomFeed.feedDir;
          tryFiles = "/feed.atom =404";
        };
      };
    })
  ]);
}
