{
  inputs,
  lib,
  ...
}: {
  perSystem = {system, ...}: {
    checks =
      lib.mapAttrs'
      (name: host:
        lib.nameValuePair "nixos-${name}"
        host.config.system.build.toplevel)
      (lib.filterAttrs
        (_: host: host.pkgs.stdenv.hostPlatform.system == system)
        inputs.self.nixosConfigurations);
  };
}
