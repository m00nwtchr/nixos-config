{
  den,
  lib,
  ...
}: let
  overlay = final: prev: {
    kanidm-latest = let
      versions =
        builtins.filter
        (name: builtins.match "kanidm_[0-9]+_[0-9]+" name != null)
        (builtins.attrNames prev);

      versionOf = name:
        lib.replaceStrings ["kanidm_" "_"] ["" "."] name;

      sorted =
        builtins.sort
        (a: b: lib.versionOlder (versionOf b) (versionOf a))
        versions;
    in
      prev.${builtins.head sorted};
  };
in {
  flake.overlays.default = overlay;

  den.default.nixos.nixpkgs.overlays = [overlay];
}
