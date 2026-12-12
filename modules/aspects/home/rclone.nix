# Port of homes/x86_64-linux/m00n/rclone.nix — rclone with
# protondrive remote (sops-fed password). Disabled by default
# (source has enable = false).
{...}: {
  den.aspects.home.rclone = {
    homeManager = {pkgs, ...}: {
      home.sessionVariables.RCLONE_PASSWORD_COMMAND = "oo7-cli lookup --secret-only application=rclone";
      programs.rclone.enable = true;
    };
  };
}
