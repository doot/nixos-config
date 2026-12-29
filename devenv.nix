_: {
  imports = [./scripts/devenv.nix];

  languages.python.directory = "./scripts";

  git-hooks.hooks = {
    mypy = {
      files = "^(mypy\\.ini|scripts/pyproject\\.toml|(scripts|modules)/.*\\.pyi?)$";
      pass_filenames = false;
    };
    uv-check = {
      files = "^scripts/(uv\\.lock|pyproject\\.toml)$";
      args = ["--project" "scripts"];
    };
  };

  tasks."tools:test" = {
    after = ["devenv:python:uv"];
    before = ["devenv:enterTest"];
    exec = "python -B -m unittest discover -s scripts/tests -v";
  };
  # Base config is derived from the python profile of github:doot/devenv-base.
  # See: devenv.yaml and https://github.com/doot/devenv-base.

  enterTest = ''
    if [[ ''${FLAKE_CHECK_IN_SEPARATE_JOB:-} != true ]]; then
      nix flake check --override-input priv ./priv
    fi
  '';
}
