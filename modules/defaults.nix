{
  lib,
  den,
  __findFile ? __findFile,
  ...
}: {
  den.default = {
    nixos = {
      system.stateVersion = lib.mkDefault "26.11";
    };
    homeManager = {
      home.stateVersion = lib.mkDefault "26.11";
    };
  };

  # enable hm by default
  den.schema.user.classes = lib.mkDefault ["homeManager"];

  den.default.includes = [
    <den/hostname>
    <den/define-user>
    den.batteries.inputs'
    den.batteries.self'

    <system>
    <system/sops>
    # <system/vpn>
    <system/nix-cache>

    <hardware/facter>
    <home-manager>

    <home/dotfiles>
  ];
}
