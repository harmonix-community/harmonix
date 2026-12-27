{ hlib }:
{
  imports = map hlib.load [
    ./fontconfig.nix
  ];
}
