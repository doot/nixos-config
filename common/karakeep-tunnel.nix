{lib}: rec {
  user = "karakeep-inference-tunnel";
  addr = "127.0.0.1";
  port = 1021;
  endpoint = "${addr}:${toString port}";
  ed25519Key = lib.types.strMatching "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-P][A-Za-z0-9+/]{42}";
}
