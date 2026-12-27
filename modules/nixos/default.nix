{ hlib }:
{
  imports = map hlib.load [
    ./ids.nix
    ./meta.nix
    ./autostart.nix
    ./mime.nix
    ./terminal-exec.nix
    ./packages.nix
    ./ca.nix
  ];
}
