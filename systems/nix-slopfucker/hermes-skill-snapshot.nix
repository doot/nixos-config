old: {
  postPatch =
    (old.postPatch or "")
    + ''
      test ! -e tools/skill_snapshot.py
      install -m644 ${./skill_snapshot.py} tools/skill_snapshot.py
      substituteInPlace tools/skill_manager_batch.py \
        --replace-fail 'import shutil' $'import shutil\nfrom tools import skill_snapshot' \
        --replace-fail 'shutil.copytree(' 'skill_snapshot.copytree(' \
        --replace-fail 'shutil.rmtree(' 'skill_snapshot.rmtree('
    '';
}
