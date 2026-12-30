python: ''
  ${python} - <<'PY' || echo 'Could not seed Hermes composer preferences' >&2
  from hermes_cli.ui_preferences import write_preferences

  write_preferences({"hermes.desktop.composerAutopredict.v1": "false"}, seed=True)
  PY
''
