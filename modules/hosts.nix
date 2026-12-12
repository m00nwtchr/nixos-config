# defines all hosts + users + homes.
# then config their aspects in as many files you want
{den, ...}: {
  den.hosts.x86_64-linux.tide.users.m00n = {};
  den.hosts.x86_64-linux.kepler.users = {};
  den.hosts.x86_64-linux.ganymede.users = {};
  den.homes.x86_64-linux.m00n = {};

  den.hosts.x86_64-linux.kepler.microvm.guests = [
    den.hosts.x86_64-linux.paseo-vm
    den.hosts.x86_64-linux.nix-builder-vm
  ];
  den.hosts.x86_64-linux.paseo-vm = {
    intoAttr = [];
    users = {};
  };
  den.hosts.x86_64-linux.nix-builder-vm = {
    intoAttr = [];
    users = {};
  };

  # den.hosts.x86_64-linux.tide.microvm.guests = [
  #   den.hosts.x86_64-linux.opencode-vm
  # ];
  # den.hosts.x86_64-linux.opencode-vm = {
  #   intoAttr = []; # dont produce Guest nixosConfiguration at flake output
  # };

  # be sure to add nix-darwin input for this:
  # den.hosts.aarch64-darwin.apple.users.alice = { };

  # other hosts can also have user tux.
  # den.hosts.x86_64-linux.south = {
  #   wsl = { }; # add nixos-wsl input for this.
  #   users.tux = { };
  #   users.orca = { };
  # };
}
