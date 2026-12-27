{ hlib }:
{ modules, ... }:
{
  imports = map hlib.load [ modules.xorg ];
}
