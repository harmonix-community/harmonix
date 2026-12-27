{ hlib }:
{ modules, ... }:
{
  imports = map hlib.load [ modules.mango ];
}
