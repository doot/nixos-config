{pkgs}:
pkgs.writeShellApplication {
  name = "hermes-migrate-skills";
  runtimeInputs = [pkgs.coreutils pkgs.findutils];
  text = ''
    cd -P "$HERMES_HOME/skills"
    if [[ "$PWD" != "$HERMES_HOME/skills" || ! -O . || -g . ]]; then
      echo "Expected a local, agent-owned skills directory without setgid" >&2
      exit 1
    fi
    if [[ -d .setgid-migrated ]]; then
      exit 0
    fi

    # -xdev alone cannot exclude bind mounts on the same filesystem.
    while read -r _ _ _ _ target _; do
      if [[ "$target" == "$PWD" || "$target" == "$PWD/"* ]]; then
        echo "Unexpected mount in the Hermes skills directory" >&2
        exit 1
      fi
    done < /proc/self/mountinfo

    find -P . -xdev -type d -uid "$UID" -perm -2000 -execdir chmod --no-dereference g-s -- {} +
    mkdir .setgid-migrated
  '';
}
