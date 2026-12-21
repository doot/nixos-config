{hermes-agent}: let
  pkgs = hermes-agent.inputs.nixpkgs.legacyPackages.x86_64-linux;
  inherit (hermes-agent.packages.x86_64-linux.minimal) hermesNpmLib python;
  check = pkgs.runCommand "hermes-skill-snapshot" {src = hermesNpmLib.pythonSrc;} ''
    module=tools/skill_manager_batch.py
    install -Dm644 "$src/$module" "$module"
    patchPhase
    grep -q '^def _copy_skill_tree(' "$module"
    ${python}/bin/python3 -m py_compile "$module"
    cp "$module" "$out"
  '';
in
  check.overrideAttrs (import ../systems/nix-slopfucker/hermes-skill-snapshot.nix)
