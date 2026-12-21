{
  stdenvNoCC,
  karakeep,
  nodejs,
  pnpm_11,
  pnpmConfigHook,
}:
# Nixpkgs pins the whole workspace but omits the MCP bundle from its package.
stdenvNoCC.mkDerivation {
  pname = "karakeep-mcp";
  inherit (karakeep) version src patches pnpmDeps;
  nativeBuildInputs = [nodejs pnpm_11 pnpmConfigHook];
  pnpmWorkspaces = ["@karakeep/mcp..."];
  buildPhase = ''
    runHook preBuild
    pnpm --dir apps/mcp run build
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    mkdir -p "$out"
    cp -r apps/mcp/dist/. apps/mcp/package.json "$out/"
    runHook postInstall
  '';
}
