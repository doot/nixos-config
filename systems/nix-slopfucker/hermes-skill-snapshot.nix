old: {
  patches = (old.patches or []) ++ [./hermes-skill-snapshot.patch];
  patchFlags = (old.patchFlags or ["-p1"]) ++ ["--fuzz=0"];
}
