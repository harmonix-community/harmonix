{ hlib }:
{
  imports = map hlib.load [
    ./directories.nix
    ./icons.nix
    ./portal.nix
    ./sounds.nix
  ];
}
