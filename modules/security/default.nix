{ hlib }:
{
  imports = map hlib.load [
    ./pam
    ./wrappers
  ];
}
