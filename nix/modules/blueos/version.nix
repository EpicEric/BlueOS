{
  config,
  lib,
  ...
}:
let
  cfg = config.services.blueos;

  gitDescribe = cfg.gitDescribe;

  # The container a generation runs, when there is one. Recording it in the
  # generation is what makes rollback cover the image as well as the OS:
  # reverting the system profile reverts this file, and the unit that starts the
  # container reads it back, so the two cannot disagree.
  release = {
    inherit (cfg) version revision channel;
  }
  // lib.optionalAttrs (cfg.container.containerImage != null) {
    container = cfg.container.containerImage;
  };
in
{
  config = lib.mkIf cfg.enable {
    system.nixos.label = lib.mkForce "blueos-${gitDescribe}-${config.system.nixos.version}";

    system.configurationRevision = lib.mkDefault cfg.revision;

    environment.etc."blueos/release.json".text = builtins.toJSON release;

    environment.variables.GIT_DESCRIBE_TAGS = lib.mkDefault gitDescribe;
  };
}
